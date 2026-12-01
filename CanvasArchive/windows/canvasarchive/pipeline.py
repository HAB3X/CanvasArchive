"""Asset pipeline — port of Assets/AssetPipeline.swift.

`localize` runs four passes over one HTML body:
  1. attribute repoint (every resource attribute -> planned archive path)
  2. media policy (YouTube / Studio / external tools -> <video>, embed, or card)
  3. math (KaTeX wired in, equation images folded)
  4. charset (guarantee a UTF-8 declaration)
`fetch_assets` then downloads what localisation discovered, concurrently.
"""

from __future__ import annotations

import httpx

import hashlib
import logging
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Optional, Union
from urllib.parse import quote, urlsplit

from . import html_scan as hs
from . import math_inject, studio_sources
from .content_hasher import hash_html
from .studio_client import StudioClient, StudioError, webvtt

log = logging.getLogger("canvasarchive")
from .client import CanvasClient, CanvasError, Download
from .layout import ArchiveLayout
from .media import (
    CanvasMedia, DrmOrUnknown, ExternalLTI, ExternalToolCardBuilder, ExternalVendor, MediaDetector,
    YouTube,
)
from .references import (
    CanvasReferenceResolver, DiscoveredAssetRef, FileNameHint, ImageStrategy, Kind,
    sanitize_component,
)
from .video import DisabledVideoLocalizer, VideoLocalizer


@dataclass
class MediaPreferences:
    youtube: str = "embedLinkOnly"            # | "downloadAndLocalize"
    external_tools: str = "placeholderCard"   # | "placeholderOnly"
    max_video_height: int = 720
    images: ImageStrategy = ImageStrategy.LOCALIZE_ALL
    canvas_studio: str = "downloadWhenPermitted"   # | "embedOnly"
    lecture_audio: bool = False    # also keep Studio's audio-only copy (`<video stem>.m4a`)
    max_file_bytes: int = 0        # course files bigger than this aren't downloaded (0: no limit)


@dataclass(frozen=True)
class MediaOutcome:
    kind: str                       # keptRemoteEmbed | localizedVideo | placeholderCard | failed
    detail: Optional[str] = None
    relative_path: Optional[str] = None


@dataclass
class LocalizationResult:
    html: str
    asset_refs: list[DiscoveredAssetRef] = field(default_factory=list)
    media_outcomes: list[MediaOutcome] = field(default_factory=list)


@dataclass(frozen=True)
class CourseContext:
    course_dir: Path
    depth_within_course: int
    depth_from_archive_root: int


def course_context(root: Path, html_dir: Path) -> CourseContext:
    """`<root>/courses/<courseDir>/<section>/…`: the course dir is two segments
    below the archive root; measure the `../` depth the rewriter needs."""
    root = Path(root).resolve()
    d = Path(html_dir).resolve()
    try:
        rel_parts = d.relative_to(root).parts
    except ValueError:
        return CourseContext(d, 0, 1)
    if not rel_parts:
        return CourseContext(d, 0, 1)
    depth_from_root = len(rel_parts)
    course_dir = root.joinpath(*rel_parts[:2])
    depth_within = max(0, len(rel_parts) - 2)
    return CourseContext(course_dir, depth_within, depth_from_root)


_TEXT_EXTENSIONS = {"vtt", "srt", "sub", "ass", "txt", "csv", "tsv", "md", "json", "xml"}


def normalized_text_data(data: bytes, ext: str, content_type: Optional[str]) -> bytes:
    """Re-encode caption/plain-text assets to UTF-8 and drop a BOM; binaries and
    already-clean UTF-8 pass through."""
    ct = (content_type or "").lower()
    looks_text = (ext.lower() in _TEXT_EXTENSIONS or ct.startswith("text/")
                  or "vtt" in ct or "subrip" in ct)
    if not looks_text or not data:
        return data
    d = data[3:] if data.startswith(b"\xef\xbb\xbf") else data
    try:
        d.decode("utf-8")
        return d
    except UnicodeDecodeError:
        pass
    for enc in ("cp1252", "latin-1"):
        try:
            return d.decode(enc).encode("utf-8")
        except UnicodeDecodeError:
            continue
    return d


def glob_escape(name: str) -> str:
    """`name` with glob metacharacters bracketed, for Path.glob."""
    return "".join(f"[{c}]" if c in "*?[" else c for c in name)


def keep_embed(element: str, fallback_url: str, label: str) -> str:
    """Keep a remote embed but make it archive-friendly: lazy-load an iframe and
    add a visible fallback link after it."""
    s = element
    if s.startswith("<"):
        gt = hs.quote_aware_tag_end(s, 1)
        if gt is not None:
            start_tag = s[: gt + 1].lower()
            if "<iframe" in start_tag and "loading=" not in start_tag:
                at = gt - 1 if s[gt - 1] == "/" else gt
                s = s[:at] + ' loading="lazy"' + s[at:]
    href = hs.encode_attribute(fallback_url)
    text = hs.encode_text(label)
    return (s + '\n<p class="canvas-archive-embed-fallback" style="font-size:13px;margin:6px 0;">'
            f'<a href="{href}" target="_blank" rel="noopener noreferrer">{text} ↗</a></p>')


def _is_downloadable_video_vendor(v: ExternalVendor) -> bool:
    return v in (ExternalVendor.PANOPTO, ExternalVendor.ZOOM, ExternalVendor.VIMEO)


class AssetPipeline:
    def __init__(self, client: CanvasClient, layout: ArchiveLayout,
                 video_localizer: Optional[VideoLocalizer] = None,
                 max_concurrent_downloads: int = 6,
                 studio: Optional[StudioClient] = None) -> None:
        self.client = client
        self.studio = studio or StudioClient(client.get_json, client.plain_http(), client.get_page)
        self.layout = layout
        self.video = video_localizer or DisabledVideoLocalizer()
        self.max_concurrent = max(1, max_concurrent_downloads)
        self.transcriber = None   # transcribe.Transcriber when the student turned it on

    # ------------------------------------------------------------------ localize
    def localize(self, raw_html: str, base_course_id: int, html_dir: Path,
                 media: Optional[MediaPreferences] = None,
                 file_index: Optional[dict[int, FileNameHint]] = None) -> LocalizationResult:
        media = media or MediaPreferences()
        html = hs.repair_double_encoded_utf8(raw_html)
        ctx = course_context(self.layout.root, html_dir)
        host = self.client.canvas_host
        resolver = CanvasReferenceResolver(host, base_course_id, remote_asset_policy=media.images,
                                           file_index=file_index or {})
        prefix = "../" * ctx.depth_within_course
        refs: list[DiscoveredAssetRef] = []
        seen: set[DiscoveredAssetRef] = set()

        def add(ref: DiscoveredAssetRef) -> None:
            if ref not in seen:
                seen.add(ref)
                refs.append(ref)

        def transform(tag: str, attr: str, value: str) -> Optional[str]:
            res = resolver.resolve(value, tag, attr)
            if res is None:
                return None
            if res.ref:
                add(res.ref)
            if not res.rewritten_target:
                return None
            # The path on disk is literal; the link must be a valid URL, or a
            # name containing '#', '%' or '?' (e.g. "Lecture #3.pdf") breaks.
            return prefix + quote(res.rewritten_target, safe="/")

        repointed = hs.rewrite_attributes(html, transform)
        after_media, outcomes = self._apply_media_policy(repointed, host, ctx.course_dir, prefix, media,
                                                          base_course_id)
        math = math_inject.inject(after_media, ctx.depth_from_archive_root)
        for r in math.asset_refs:
            add(r)
        return LocalizationResult(hs.ensuring_utf8_charset(math.html), refs, outcomes)

    # ------------------------------------------------------------- media policy
    def _apply_media_policy(self, html: str, host: Optional[str], course_dir: Path,
                            prefix: str, media: MediaPreferences, course_id: int):
        matches = MediaDetector(host).matches(html)
        if not matches:
            return html, []
        cards = ExternalToolCardBuilder("webloc")
        edits: list[tuple[int, int, str]] = []
        outcomes: list[MediaOutcome] = []

        def overlaps(s: int, e: int) -> bool:
            return any(s < ee and es < e for es, ee, _ in edits)

        for m in matches:
            if overlaps(m.start, m.end):
                continue
            original = html[m.start:m.end]
            cls = m.classification

            if isinstance(cls, YouTube):
                if media.youtube == "downloadAndLocalize":
                    rel = f"media/video/{sanitize_component(cls.video_id, 64)}.mp4"
                    try:
                        self.video.localize(m.url, course_dir / rel, media.max_video_height)
                        edits.append((m.start, m.end, self._video_tag(prefix + rel)))
                        outcomes.append(MediaOutcome("localizedVideo", relative_path=rel))
                    except Exception as e:   # fall back to the lazy embed
                        edits.append((m.start, m.end,
                                      keep_embed(original, m.url, "Watch on YouTube")))
                        outcomes.append(MediaOutcome("failed", f"video localization failed: {e}"))
                else:
                    edits.append((m.start, m.end, keep_embed(original, m.url, "Watch on YouTube")))
                    outcomes.append(MediaOutcome("keptRemoteEmbed", m.url))

            elif isinstance(cls, CanvasMedia):
                enabled = media.canvas_studio == "downloadWhenPermitted"
                rel, tracks, why, audio = None, [], None, None
                if enabled and m.studio_launch_url and m.studio_media_id:
                    rel, tracks, why, audio = self._localize_studio(
                        course_id, m.studio_launch_url, m.studio_media_id, m.title, course_dir,
                        media.max_video_height, media.lecture_audio)
                elif enabled and m.canvas_file_id is not None:
                    rel, tracks = self._localize_canvas_upload(m.canvas_file_id, m.title, course_dir,
                                                               media.max_video_height)
                if rel:
                    edits.append((m.start, m.end, self._video_tag(
                        prefix + rel, [(prefix + t, loc, k) for t, loc, k in tracks],
                        prefix + audio if audio else None)))
                    outcomes.append(MediaOutcome("localizedVideo", relative_path=rel))
                else:
                    if not enabled:
                        why = "Canvas Studio download is turned off in Settings."
                    elif why:
                        pass   # Studio's own reason
                    elif m.canvas_file_id is None and not m.studio_media_id:
                        why = ("This embed doesn't expose a Canvas Studio media id, "
                               "so it can't be saved offline.")
                    else:
                        why = ("Canvas didn't return a downloadable copy of this Studio video "
                               "(the owner may have disabled saving).")
                    outcomes.append(self._splice_card(cards, m, ExternalVendor.GENERIC, True,
                                                      media, course_dir, edits, note=why))

            elif isinstance(cls, ExternalLTI):
                vendor = cls.vendor
                if (_is_downloadable_video_vendor(vendor) and media.youtube == "downloadAndLocalize"
                        and m.url.startswith("http")):
                    key = f"{vendor.value}-{hashlib.sha256(m.url.encode()).hexdigest()[:16]}"
                    rel = f"media/video/{sanitize_component(key, 64)}.mp4"
                    try:
                        self.video.localize(m.url, course_dir / rel, media.max_video_height)
                        edits.append((m.start, m.end, self._video_tag(prefix + rel)))
                        outcomes.append(MediaOutcome("localizedVideo", relative_path=rel))
                        continue
                    except Exception:
                        pass
                outcomes.append(self._splice_card(cards, m, vendor, False, media, course_dir, edits))

            elif isinstance(cls, DrmOrUnknown):
                vendor = ExternalVendor.classify(
                    (urlsplit(m.url).hostname or None) if m.url else None, m.url)
                outcomes.append(self._splice_card(cards, m, vendor, True, media, course_dir, edits))

        body = html
        for s, e, text in sorted(edits, key=lambda t: t[0], reverse=True):
            body = body[:s] + text + body[e:]
        return body, outcomes

    @staticmethod
    def _video_tag(ref: str, tracks: Optional[list] = None, audio: Optional[str] = None) -> str:
        """`tracks` is [(href, locale, kind)] of caption files saved beside the video;
        `audio`, an audio-only copy saved beside it."""
        inner = "".join(
            '<track kind="%s" srclang="%s" label="%s" src="%s">' % (
                hs.encode_attribute(kind), hs.encode_attribute(loc), hs.encode_attribute(loc),
                hs.encode_attribute(quote(href, safe="/")))
            for href, loc, kind in (tracks or []))
        listen = (f'<p class="audio-copy"><a href="{hs.encode_attribute(quote(audio, safe="/"))}">'
                  "Listen to the audio only</a></p>") if audio else ""
        return (f'<video controls preload="metadata" src="{hs.encode_attribute(ref)}">'
                f"{inner}</video>{listen}")

    def _splice_card(self, builder, m, vendor, protected, media, course_dir, edits, note=None):
        include = media.external_tools == "placeholderCard"
        card = builder.card(m.title or vendor.display_name, vendor, m.url,
                            include_shortcut=include, protected_content=protected)
        fragment = card.html_fragment
        if note:
            fragment += ('\n<p class="canvas-archive-note" style="font-size:12px;opacity:.7;'
                         f'margin:4px 0;">{hs.encode_text(note)}</p>')
        edits.append((m.start, m.end, fragment))
        if include and card.planned_shortcut_relative_path:
            dest = course_dir / card.planned_shortcut_relative_path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(card.webloc_contents, encoding="utf-8")
            dest.with_suffix(".url").write_text(card.url_contents, encoding="utf-8", newline="")
        return MediaOutcome("placeholderCard", card.outcome[1], card.planned_shortcut_relative_path)

    def _localize_studio(self, course_id: int, launch_url: str, media_id: str, title: Optional[str],
                         course_dir: Path, max_height: int, want_audio: bool = False
                         ) -> tuple[Optional[str], list[tuple[str, str, str]], Optional[str], Optional[str]]:
        """Save a Studio video as `media/video/<title>-<id hash>.mp4` (the Swift
        app's name, so either app reuses the other's copy) with its captions as
        `<video stem>.<lang>.vtt` and, when asked, Studio's audio-only copy as
        `<video stem>.m4a`. Returns (path, tracks, None, audio path or None) or
        (None, [], why, None)."""
        suffix = f"-{hash_html(media_id)[:10]}.mp4"
        video_dir = course_dir / "media" / "video"
        existing = next((p for p in sorted(video_dir.glob(f"*{suffix}"))
                         if not p.name.startswith(".") and p.stat().st_size > 0), None) \
            if video_dir.is_dir() else None
        rel = (f"media/video/{existing.name}" if existing else
               f"media/video/{sanitize_component(title or 'studio-video', 60)}{suffix}")
        marker = video_dir / f".{Path(rel).name}.captions"
        audio_file = (course_dir / rel).with_suffix(".m4a")
        need_audio = want_audio and not audio_file.exists()
        if existing is None or not marker.exists() or need_audio:
            try:
                video = self.studio.video(course_id, launch_url)
                if existing is None:
                    chosen = studio_sources.choose(video.sources, max_height)
                    if chosen is None:
                        return None, [], "Canvas Studio has no downloadable copy of this video.", None
                    self.studio.download(chosen.url, course_dir / rel)
                if not marker.exists():
                    self._save_studio_captions(video, rel, course_dir, marker)
                if need_audio and video.audio_url:
                    self.studio.download(video.audio_url, audio_file)
            except StudioError as e:
                if existing is None:
                    return None, [], str(e), None
            except (httpx.HTTPError, OSError) as e:
                if existing is None:
                    return None, [], f"Downloading this Canvas Studio video failed ({e}); the next sync will retry it.", None
        if self.transcriber is not None and (course_dir / rel).is_file():
            self.transcriber.caption(course_dir / rel)
        name = Path(rel).stem
        tracks = [(f"media/video/{p.name}", p.name[len(name) + 1: -len(".vtt")], "captions")
                  for p in sorted(video_dir.glob(f"{glob_escape(name)}.*.vtt"))]
        audio = f"media/video/{audio_file.name}" if want_audio and audio_file.is_file() else None
        return rel, tracks, None, audio

    def _save_studio_captions(self, video, rel: str, course_dir: Path, marker: Path) -> None:
        """Each caption track as WebVTT beside the video, then the marker that says
        they're done; a failed track leaves no marker so the next sync retries."""
        if video.captions_error:
            return
        complete, seen = True, set()
        for c in video.captions:
            lang = sanitize_component(c.language, 16)
            if lang in seen:
                continue
            seen.add(lang)
            try:
                text = webvtt(self.studio.caption_text(c.url), c.format)
                (course_dir / f"{rel[: -len('.mp4')]}.{lang}.vtt").write_text(text, encoding="utf-8", newline="")
            except (StudioError, httpx.HTTPError, OSError):
                complete = False
        if complete:
            marker.write_bytes(b"")

    def _localize_canvas_upload(self, file_id: int, title: Optional[str], course_dir: Path,
                                max_height: int) -> tuple[Optional[str], list[tuple[str, str, str]]]:
        """A video uploaded straight to Canvas: `files/:id` names its download."""
        try:
            body = self.client._send(self.client._api_url(f"files/{file_id}")).content  # type: ignore[union-attr]
        except CanvasError:
            return None, []
        chosen = studio_sources.choose(studio_sources.parse(body), max_height)
        if chosen is None:
            return None, []
        rel = f"media/video/{sanitize_component(title or str(file_id), 60)}.mp4"
        try:
            self.client.download(chosen.url, course_dir / rel)
        except (CanvasError, OSError):
            return None, []
        return rel, self._save_upload_captions(file_id, rel, course_dir)

    def _save_upload_captions(self, file_id: int, rel: str, course_dir: Path) -> list[tuple[str, str, str]]:
        """The caption tracks of a video recorded into a Canvas page (Media
        Tracks API), as `<video stem>.<locale>.vtt`. Captions are a bonus: a
        refusal leaves the video without them and is logged."""
        try:
            listing = self.client.get_json(f"media_attachments/{file_id}/media_tracks", {"include[]": "content"})
        except CanvasError as e:
            log.info("no captions for Canvas video %s (%s)", file_id, type(e).__name__)
            return []
        tracks, seen = [], set()
        for t in listing if isinstance(listing, list) else []:
            content, locale = (t.get("content"), t.get("locale")) if isinstance(t, dict) else (None, None)
            if not isinstance(content, str) or not content.strip() or not isinstance(locale, str):
                continue
            lang = sanitize_component(locale, 16)
            if lang in seen:
                continue
            seen.add(lang)
            vtt = f"{rel[: -len('.mp4')]}.{lang}.vtt"
            fmt = "vtt" if content.lstrip("\ufeff").startswith("WEBVTT") else "srt"
            (course_dir / vtt).write_text(webvtt(content, fmt), encoding="utf-8", newline="")
            tracks.append((vtt, lang, "captions"))
        return tracks

    # ------------------------------------------------------------- fetch assets
    def fetch_assets(self, refs: list[DiscoveredAssetRef], course_dir: Path,
                     on_result: Optional[Callable[[str, Union[Download, Exception]], None]] = None
                     ) -> dict[str, Union[Download, Exception]]:
        """Download discovered refs concurrently. Never raises: every original
        URL maps to a Download or the Exception that stopped it."""
        jobs: dict[str, tuple[DiscoveredAssetRef, list[str]]] = {}
        for ref in refs:
            if ref.kind == Kind.INTERNAL_DOCUMENT_LINK:
                continue   # another record's own sync step writes that file
            fetchable = (ref.canvas_file_id is not None
                         or self._is_http_on_canvas_host(ref.original_url)
                         or (ref.original_url.startswith("http") and bool(ref.planned_relative_path)))
            if not fetchable:
                continue
            key = f"file:{ref.canvas_file_id}" if ref.canvas_file_id is not None \
                else f"url:{ref.original_url}"
            if key in jobs:
                jobs[key][1].append(ref.original_url)
            else:
                jobs[key] = (ref, [ref.original_url])
        results: dict[str, Union[Download, Exception]] = {}
        if not jobs:
            return results

        def run(item):
            ref, originals = item
            try:
                out: Union[Download, Exception] = self._download_one(ref, course_dir)
            except Exception as e:     # noqa: BLE001 - reported per-asset, never raised
                out = e
            return originals, out

        with ThreadPoolExecutor(max_workers=self.max_concurrent) as pool:
            for originals, out in pool.map(run, jobs.values()):
                for o in originals:
                    results[o] = out
                    if on_result:
                        on_result(o, out)
        return results

    def _download_one(self, ref: DiscoveredAssetRef, course_dir: Path) -> Download:
        dest = course_dir / ref.planned_relative_path
        dest.parent.mkdir(parents=True, exist_ok=True)
        if ref.canvas_file_id is not None:
            url = f"{self.client.base_url}/files/{ref.canvas_file_id}/download?download_frd=1"
            if self._is_http_on_canvas_host(ref.original_url):
                url = ref.original_url      # carries Canvas' own verifier token
            d = self.client.download(url, dest)
            self._normalize_text_file(dest)
            return d
        url = self._absolute_canvas_url(ref.original_url) or (
            ref.original_url if ref.original_url.startswith("http") else None)
        if not url:
            raise CanvasError(f"not fetchable: {ref.original_url}")
        # Streamed to disk (a remote <video> can be gigabytes); the token is only
        # attached when the host is Canvas, by the client.
        d = self.client.download(url, dest)
        if self._normalize_text_file(dest):
            data = dest.read_bytes()
            return Download(dest, len(data), hashlib.sha256(data).hexdigest(), d.etag)
        return d

    @staticmethod
    def _normalize_text_file(path: Path) -> bool:
        """Re-encode a caption/plain-text file to UTF-8 in place; True if changed."""
        if path.suffix.lstrip(".").lower() not in _TEXT_EXTENSIONS:
            return False
        try:
            raw = path.read_bytes()
        except OSError:
            return False
        fixed = normalized_text_data(raw, path.suffix.lstrip("."), None)
        if fixed != raw:
            path.write_bytes(fixed)
            return True
        return False

    # --------------------------------------------------------------- url helpers
    def _same_host(self, host: str) -> bool:
        c, h = self.client.canvas_host, host.lower()
        return h == c or (c.endswith("instructure.com") and h.endswith(".instructure.com"))

    def _is_http_on_canvas_host(self, raw: str) -> bool:
        if not raw.startswith("http"):
            return False
        host = urlsplit(raw).hostname
        return bool(host) and self._same_host(host)

    def _absolute_canvas_url(self, raw: str) -> Optional[str]:
        if raw.startswith("http"):
            host = urlsplit(raw).hostname
            return raw if host and self._same_host(host) else None
        if raw.startswith("/"):
            return self.client.base_url + raw
        return None
