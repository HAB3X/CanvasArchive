"""Canvas Studio video lookup — port of Networking/CanvasStudioClient.swift.

Canvas never exposes Studio media to an API token (`media_attachments/:id/info`
and friends are session-only routes, canvas-lms `lib/authentication_methods.rb`).
The route that works is the one a browser takes, verified live against
griffith-prod.instructuremedia.com (2026-10-28/29):

  1. Canvas  GET /api/v1/courses/:id/external_tools/sessionless_launch?url=<launch>
             -> { url }: a one-time page holding a signed LTI 1.1 form
  2. Canvas  GET <that url>                -> <form action=<studio>/lti/launch> + inputs
  3. Studio  POST /lti/launch              -> redirect to /lti-app/...?lti_params=<P>
  4. Studio  GET /api/lti/launch_params?lti_params=P -> { session: { user: {id}, token } }
  5. Studio  GET /api/media_management/media/:mediaId/lti_perspective -> { perspective_id }
  6. Studio  GET /api/media_management/perspectives/:pid
             -> { perspective: { media: { id, title, sources: [...] } } }
  7. Studio  GET /api/media_management/media/:media.id/caption_files
             -> { caption_files: [{ url, srclang, label, subtitle_format, status }] }

Steps 4-7 send `Authorization: Bearer user_id="...", token="..."` and
`X-Lti-Params: P`, as Studio's own player does. Rendition `download_url`s and
caption `url`s need no credential.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Optional
from urllib.parse import parse_qs, quote, urlsplit

import httpx

from . import resume
from . import html_scan as hs
from .studio_sources import StudioMediaSource


class StudioError(Exception):
    """Why a Studio video couldn't be saved, worded for the user."""


@dataclass(frozen=True)
class StudioCaption:
    language: str
    label: str
    format: str        # "srt" or "vtt"
    url: str


@dataclass
class StudioVideo:
    title: Optional[str]
    sources: list[StudioMediaSource]
    captions: list[StudioCaption] = field(default_factory=list)
    captions_error: Optional[str] = None   # set when Studio wouldn't list the captions
    audio_url: Optional[str] = None        # Studio's audio-only rendition, when it has one


def launch_media_id(launch_url: str) -> Optional[str]:
    """`custom_arc_media_id` of a Studio launch URL."""
    values = parse_qs(urlsplit(launch_url).query).get("custom_arc_media_id")
    return values[0] if values and values[0] else None


def perspective_sources(raw) -> list[StudioMediaSource]:
    """Downloadable video renditions in a perspective's `media.sources`."""
    out: list[StudioMediaSource] = []
    for o in raw if isinstance(raw, list) else []:
        if not isinstance(o, dict):
            continue
        url, ctype = o.get("download_url"), o.get("mime_type")
        if not isinstance(url, str) or urlsplit(url).scheme.lower() != "https":
            continue
        if isinstance(ctype, str) and not ctype.lower().startswith("video/"):
            continue
        meta = o.get("metadata") if isinstance(o.get("metadata"), dict) else {}
        height = meta.get("height", 0)
        out.append(StudioMediaSource(url, height if isinstance(height, int) and not isinstance(height, bool) else 0,
                                     ctype if isinstance(ctype, str) else None))
    return out


def perspective_audio(raw) -> Optional[str]:
    """Studio's audio-only rendition in a perspective's `media.sources`, if any."""
    for o in raw if isinstance(raw, list) else []:
        if isinstance(o, dict) and isinstance(o.get("mime_type"), str) \
                and o["mime_type"].lower().startswith("audio/") \
                and isinstance(o.get("download_url"), str) and urlsplit(o["download_url"]).scheme.lower() == "https":
            return o["download_url"]
    return None


def caption_files(listing, origin: str) -> list[StudioCaption]:
    """Finished caption tracks in a `caption_files` answer, with absolute URLs."""
    out: list[StudioCaption] = []
    files = listing.get("caption_files") if isinstance(listing, dict) else None
    for f in files if isinstance(files, list) else []:
        if not isinstance(f, dict) or f.get("status") in ("failed", "processing"):
            continue
        if str(f.get("is_empty", "0")) == "1" or not isinstance(f.get("url"), str):
            continue
        url = f["url"] if f["url"].startswith("http") else origin + f["url"]
        language = f.get("srclang") or "und"
        out.append(StudioCaption(language, f.get("label") or language,
                                 str(f.get("subtitle_format") or "srt").lower(), url))
    return out


def lti_form(html: str) -> Optional[tuple[str, list[tuple[str, str]]]]:
    """The action and fields of the first form on Canvas's launch page."""
    tags = hs.scan_tags(html)
    form = next((t for t in tags if t.name == "form" and not t.is_end_tag and t.attr("action")), None)
    if form is None:
        return None
    fields = [(hs.decode_entities(t.attr("name")), hs.decode_entities(t.attr("value") or ""))
              for t in tags if t.name == "input" and t.attr("name")]
    return (hs.decode_entities(form.attr("action")), fields) if fields else None


def form_encode(fields: list[tuple[str, str]]) -> str:
    """The OAuth signature covers the decoded values, so every reserved character is escaped."""
    return "&".join(f"{quote(k, safe='-._~')}={quote(v, safe='-._~')}" for k, v in fields)


def webvtt(text: str, fmt: str) -> str:
    """WebVTT for a caption file: SubRip differs only in the header and the
    decimal comma in cue times."""
    text = text.replace("\r\n", "\n").replace("\r", "\n").replace("﻿", "")
    if fmt == "vtt" or text.startswith("WEBVTT"):
        return text
    lines = [re.sub(r"(\d{2}:\d{2}:\d{2}),(\d{3})", r"\1.\2", ln) if "-->" in ln else ln
             for ln in text.split("\n")]
    return "WEBVTT\n\n" + "\n".join(lines)


class StudioClient:
    """Opens Studio through Canvas for one embed. `canvas_get_json` is the
    Canvas API call (step 1); `canvas_get_page` fetches a signed-in Canvas web
    page (the backup route); `http` carries no Canvas credential."""

    def __init__(self, canvas_get_json: Callable[..., object], http: httpx.Client,
                 canvas_get_page: Optional[Callable[[str, dict], str]] = None) -> None:
        self._canvas = canvas_get_json
        self._canvas_page = canvas_get_page
        self._http = http

    def video(self, course_id: int, launch_url: str) -> StudioVideo:
        origin, params, auth, landed = self._open_session(course_id, launch_url)
        media_id = landed.rstrip("/").rsplit("/", 1)[-1]
        persp = self._get(origin, f"api/media_management/media/{media_id}/lti_perspective",
                          "perspective lookup", params, auth, {"lti_params": params})
        pid = persp.get("perspective_id") if isinstance(persp, dict) else None
        if not pid:
            raise StudioError("Canvas Studio answered in an unexpected way (perspective lookup), "
                              "so the video couldn't be saved.")
        detail = self._get(origin, f"api/media_management/perspectives/{pid}", "perspective", params, auth)
        media = (detail.get("perspective") or {}).get("media") or {}
        sources = perspective_sources(media.get("sources"))
        if not sources:
            raise StudioError("Canvas Studio has no downloadable copy of this video "
                              "(the owner may have disabled saving).")
        video = StudioVideo(media.get("title"), sources, audio_url=perspective_audio(media.get("sources")))
        try:
            listing = self._get(origin, f"api/media_management/media/{media.get('id')}/caption_files",
                                "caption list", params, auth)
            video.captions = caption_files(listing, origin)
        except (StudioError, httpx.HTTPError) as e:
            video.captions_error = str(e)
        return video

    def caption_text(self, url: str) -> str:
        resp = self._http.get(url)
        if resp.status_code // 100 != 2:
            raise StudioError(f"captions: HTTP {resp.status_code}")
        return resp.text

    def download(self, url: str, dest: Path) -> None:
        """Stream a signed rendition URL to `dest` (no credential); a download
        that was cut off continues where it stopped (resume.py)."""
        try:
            resume.download(self._http, url, dest)
        except httpx.HTTPStatusError as e:
            raise StudioError(f"Downloading this Canvas Studio video failed (HTTP {e.response.status_code}); "
                              "the next sync will retry it.") from e

    # -- steps 1-4 ---------------------------------------------------------
    def _open_session(self, course_id: int, launch_url: str) -> tuple[str, str, str, str]:
        try:
            action, fields = self._one_time_launch_form(course_id, launch_url)
        except StudioError as refused:
            # Some schools refuse the one-time launch to a browser sign-in
            # (Canvas checks for an access token). The tool page a browser
            # opens when the student clicks the video carries the same form.
            if self._canvas_page is None:
                raise
            action, fields = self._tool_page_form(course_id, launch_url, refused)
        landed = self._http.post(action, content=form_encode(fields),
                                 headers={"Content-Type": "application/x-www-form-urlencoded"})
        params = parse_qs(landed.url.query.decode()).get("lti_params", [None])[0]
        if landed.status_code // 100 != 2 or not params:
            raise StudioError(f"Canvas Studio refused the request (launch, HTTP {landed.status_code}), "
                              "so the video couldn't be saved.")
        origin = f"https://{landed.url.host}"
        session = (self._get(origin, "api/lti/launch_params", "launch params", params, None,
                             {"lti_params": params}).get("session") or {})
        user, token = (session.get("user") or {}).get("id"), session.get("token")
        if user is None or not token:
            raise StudioError("Canvas Studio answered in an unexpected way (launch params session), "
                              "so the video couldn't be saved.")
        return origin, params, f'Bearer user_id="{user}", token="{token}"', landed.url.path

    def _one_time_launch_form(self, course_id: int, launch_url: str) -> tuple[str, list[tuple[str, str]]]:
        try:
            launch = self._canvas(f"courses/{course_id}/external_tools/sessionless_launch",
                                  {"url": launch_url})
        except Exception as e:   # the Canvas client's own typed errors
            raise StudioError(f"Canvas wouldn't open Canvas Studio for this course ({e}), "
                              "so the video couldn't be saved.") from e
        one_time = launch.get("url") if isinstance(launch, dict) else None
        if not one_time:
            raise StudioError("Canvas Studio answered in an unexpected way (sessionless launch), "
                              "so the video couldn't be saved.")
        page = self._http.get(one_time)
        form = lti_form(page.text) if page.status_code // 100 == 2 else None
        if form is None:
            raise StudioError(f"Canvas Studio answered in an unexpected way (launch form, HTTP "
                              f"{page.status_code}), so the video couldn't be saved.")
        return form

    def _tool_page_form(self, course_id: int, launch_url: str,
                        refused: StudioError) -> tuple[str, list[tuple[str, str]]]:
        try:
            html = self._canvas_page(f"courses/{course_id}/external_tools/retrieve",
                                     {"url": launch_url, "display": "borderless"})
        except Exception as e:   # the Canvas client's own typed errors
            raise StudioError(f"{refused} Opening the video's page in Canvas didn't work either ({e}).") from e
        form = lti_form(html)
        if form is None:
            raise StudioError(f"{refused} The video's page in Canvas had no Studio launch on it either.")
        return form

    def _get(self, origin: str, path: str, step: str, params: str, auth: Optional[str],
             query: Optional[dict] = None) -> dict:
        headers = {"Accept": "application/json", "X-Lti-Params": params}
        if auth:
            headers["Authorization"] = auth
        resp = self._http.get(f"{origin}/{path}", params=query, headers=headers)
        if resp.status_code // 100 != 2:
            raise StudioError(f"Canvas Studio refused the request ({step}, HTTP {resp.status_code}), "
                              "so the video couldn't be saved.")
        try:
            body = resp.json()
        except ValueError:
            body = None
        if not isinstance(body, dict):
            raise StudioError(f"Canvas Studio answered in an unexpected way ({step}), "
                              "so the video couldn't be saved.")
        return body
