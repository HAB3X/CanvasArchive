"""Embed detection + placeholder cards.

Ports Assets/YouTubeAndMediaDetector.swift and Assets/ExternalToolCards.swift.
Finds the embeds the attribute rewriter cannot handle (the whole element must be
swapped) and classifies each so the pipeline can apply the media policy.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from enum import Enum
from typing import Optional, Union
from urllib.parse import parse_qsl, urlsplit

from . import html_scan as hs
from .references import sanitize_component


# ---------------------------------------------------------------------------
# vendors
# ---------------------------------------------------------------------------
class ExternalVendor(str, Enum):
    GRADESCOPE = "gradescope"
    EDX = "edx"
    PANOPTO = "panopto"
    PERUSALL = "perusall"
    ZOOM = "zoom"
    VIMEO = "vimeo"
    ECHO360 = "echo360"
    YOUTUBE = "youtube"
    GENERIC = "generic"

    @property
    def display_name(self) -> str:
        return {
            "gradescope": "Gradescope", "edx": "Ed", "panopto": "Panopto",
            "perusall": "Perusall", "zoom": "Zoom", "vimeo": "Vimeo",
            "echo360": "Echo360", "youtube": "YouTube", "generic": "External Tool",
        }[self.value]

    @property
    def badge(self) -> str:
        return "LTI" if self is ExternalVendor.GENERIC else self.display_name.upper()

    @property
    def placeholder_vendor_raw(self) -> str:
        return {
            "gradescope": "gradescope", "edx": "edstem", "panopto": "panopto",
            "perusall": "perusall", "zoom": "zoom", "vimeo": "genericLTI",
            "echo360": "genericLTI", "youtube": "youtube", "generic": "genericLTI",
        }[self.value]

    @staticmethod
    def classify(host: Optional[str], launch_url: str) -> "ExternalVendor":
        hay = ((host or "") + " " + launch_url).lower()
        if "gradescope" in hay:
            return ExternalVendor.GRADESCOPE
        if "perusall" in hay:
            return ExternalVendor.PERUSALL
        if "panopto" in hay:
            return ExternalVendor.PANOPTO
        if "zoom.us" in hay or "zoom.com" in hay:
            return ExternalVendor.ZOOM
        if "vimeo.com" in hay:
            return ExternalVendor.VIMEO
        if "echo360" in hay:
            return ExternalVendor.ECHO360
        if "youtube.com" in hay or "youtu.be" in hay:
            return ExternalVendor.YOUTUBE
        if "edstem.org" in hay or "edstem.com" in hay or "edx.org" in hay or ".edx." in hay:
            return ExternalVendor.EDX
        return ExternalVendor.GENERIC


# ---------------------------------------------------------------------------
# classifications
# ---------------------------------------------------------------------------
@dataclass(frozen=True)
class YouTube:
    video_id: str
    start_seconds: Optional[int] = None


@dataclass(frozen=True)
class CanvasMedia:
    media_id: Optional[str]


@dataclass(frozen=True)
class ExternalLTI:
    vendor: ExternalVendor


@dataclass(frozen=True)
class DrmOrUnknown:
    reason: str


Classification = Union[YouTube, CanvasMedia, ExternalLTI, DrmOrUnknown]


@dataclass
class Match:
    classification: Classification
    url: str
    start: int
    end: int
    tag_name: str
    title: Optional[str] = None
    download_permitted: bool = False
    canvas_file_id: Optional[int] = None
    studio_media_id: Optional[str] = None
    studio_launch_url: Optional[str] = None


def _host(url: str) -> Optional[str]:
    try:
        h = urlsplit(url).hostname
    except ValueError:
        return None
    return h.lower() if h else None


def _first_match(pattern: str, s: str) -> Optional[str]:
    m = re.search(pattern, s, re.IGNORECASE)
    return m.group(1) if m else None


def parse_timecode(t: str) -> Optional[int]:
    if t.isascii() and t.lstrip("-").isdigit():
        return int(t)
    total, num, matched = 0, "", False
    for ch in t:
        if ch.isdigit():
            num += ch
            continue
        if not num:
            return total if matched else None
        v = int(num)
        if ch in "hH":
            total += v * 3600
        elif ch in "mM":
            total += v * 60
        elif ch in "sS":
            total += v
        else:
            return total if matched else None
        matched = True
        num = ""
    if num:
        total += int(num)
        matched = True
    return total if matched else None


def parse_arc_media(query: list[tuple[str, str]]) -> tuple[Optional[str], bool, Optional[int]]:
    """(media id verbatim, download permitted, attachment id from a `-<digits>` tail)."""
    d = dict(query)
    media_id = d.get("custom_arc_media_id")
    permitted = d.get("custom_arc_display_download", "").lower() == "true"
    attachment = None
    if media_id:
        tail = media_id.split("-")[-1]
        if tail.isascii() and tail.isdigit():
            attachment = int(tail)
    return media_id, permitted, attachment


class MediaDetector:
    def __init__(self, canvas_host: Optional[str]) -> None:
        self.canvas_host = canvas_host.lower() if canvas_host else None

    def _is_canvas_host(self, host: str) -> bool:
        c = self.canvas_host
        if not c:
            return False
        return host == c or (c.endswith("instructure.com") and host.endswith(".instructure.com"))

    # -- public ------------------------------------------------------------
    def matches(self, html: str) -> list[Match]:
        out: list[Match] = []
        for tag in hs.scan_tags(html):
            if tag.is_end_tag:
                continue
            m: Optional[Match] = None
            if tag.name in ("iframe", "embed"):
                m = self._classify_framed(tag, html)
            elif tag.name in ("video", "audio"):
                m = self._classify_media_element(tag, html)
            elif tag.name == "object":
                src = tag.attr("data")
                if src:
                    m = self._classify_by_url(src, tag, html)
            elif tag.name == "a":
                href = tag.attr("href")
                cls = self.youtube_classification(href) if href else None
                if cls:
                    s, e = hs.element_range(html, tag)
                    m = Match(cls, self.canonical_youtube_url(cls), s, e, "a", tag.attr("title"))
            if m:
                out.append(m)
        return out

    # -- framed ------------------------------------------------------------
    @staticmethod
    def _is_page_chrome(src: str) -> bool:
        """Frames Canvas itself injects that are not content: blank frames, the
        SSO post-message forwarder, and document-preview (canvadoc) sessions."""
        low = src.strip().lower()
        if low in ("", "about:blank") or low.startswith(("about:", "javascript:", "data:")):
            return True
        host = _host(src) or ""
        if host == "sso.canvaslms.com" or host.endswith(".sso.canvaslms.com"):
            return True
        return "canvadoc_session" in low or "/api/v1/canvadoc" in low

    def _classify_framed(self, tag: hs.Tag, html: str) -> Optional[Match]:
        src = tag.attr("src")
        if src is not None and self._is_page_chrome(src) and not tag.attr("data-media-id"):
            return None
        mid = tag.attr("data-media-id")
        if not src:
            if mid:
                s, e = hs.element_range(html, tag)
                return Match(CanvasMedia(mid), "", s, e, tag.name, tag.attr("title"))
            return None
        if mid:
            s, e = hs.element_range(html, tag)
            return Match(CanvasMedia(mid), src, s, e, tag.name, tag.attr("title"))
        return self._classify_by_url(src, tag, html)

    def _classify_by_url(self, src: str, tag: hs.Tag, html: str) -> Optional[Match]:
        s, e = hs.element_range(html, tag)
        title = tag.attr("title")
        host = _host(src)
        lower = src.lower()

        yt = self.youtube_classification(src)
        if yt:
            return Match(yt, self.canonical_youtube_url(yt), s, e, tag.name, title)

        decoded = hs.decode_entities(src)
        lti_hint = "lti-embed" in (tag.attr("class") or "").lower()
        if "instructuremedia" in lower or "instructuremedia" in decoded.lower() or lti_hint:
            m = self._arc_media_match(decoded, src, tag, html)
            if m:
                return m

        strong = ("/media_objects/" in lower or "/media_attachments" in lower
                  or "instructuremedia.com" in lower)
        # A bare "media" in a Canvas-host URL is weak evidence: an Echo360 LTI launch
        # (`…/external_tools/retrieve?url=…echo360…?mediaId=…`) contains it too.
        weak = (host is not None and self._is_canvas_host(host) and "media" in lower
                and ExternalVendor.classify(host, src) is ExternalVendor.GENERIC)
        if strong or weak:
            attachment = _first_match(r"media_attachments(?:_iframe)?/([0-9]+)", src)
            mid = (_first_match(r"media_objects(?:_iframe)?/([A-Za-z0-9_\-]+)", src)
                   or attachment or tag.attr("data-media-id"))
            # A video recorded into a page is a Canvas file: its id is how it downloads.
            return Match(CanvasMedia(mid), src, s, e, tag.name, title,
                         canvas_file_id=int(attachment) if attachment else None)

        if (lower.startswith("blob:") or ".m3u8" in lower or ".mpd" in lower
                or "widevine" in lower or "/drm/" in lower):
            return Match(DrmOrUnknown("adaptive or protected stream"), src, s, e, tag.name, title)

        vendor = ExternalVendor.classify(host, src)
        return Match(ExternalLTI(vendor), src, s, e, tag.name, title)

    def _arc_media_match(self, decoded: str, original: str, tag: hs.Tag, html: str) -> Optional[Match]:
        try:
            parts = urlsplit(decoded)
        except ValueError:
            return None
        host = (parts.hostname or "").lower()
        if host.endswith("instructuremedia.com"):
            launch = decoded
        elif "external_tools/retrieve" in parts.path.lower():
            launch = dict(parse_qsl(parts.query, keep_blank_values=True)).get("url")
            if not launch or not (urlsplit(launch).hostname or "").lower().endswith("instructuremedia.com"):
                return None
        else:
            return None
        try:
            items = parse_qsl(urlsplit(launch).query, keep_blank_values=True)
        except ValueError:
            return None
        media_id, permitted, attachment = parse_arc_media(items)
        if not media_id:
            return None
        s, e = hs.element_range(html, tag)
        return Match(CanvasMedia(media_id), original, s, e, tag.name, tag.attr("title"),
                     download_permitted=permitted, canvas_file_id=attachment,
                     studio_media_id=media_id, studio_launch_url=launch)

    # -- <video>/<audio> ---------------------------------------------------
    def _classify_media_element(self, tag: hs.Tag, html: str) -> Optional[Match]:
        s, e = hs.element_range(html, tag)
        sources: list[str] = []
        if tag.attr("src"):
            sources.append(tag.attr("src"))
        for child in hs.scan_tags(html[s:e]):
            if child.name == "source" and child.attr("src"):
                sources.append(child.attr("src"))
        for src in sources:
            lower = src.lower()
            if lower.startswith("blob:") or ".m3u8" in lower or ".mpd" in lower:
                return Match(DrmOrUnknown(f"adaptive stream in <{tag.name}>"), src, s, e,
                             tag.name, tag.attr("title"))
            vendor = ExternalVendor.classify(_host(src), src)
            if vendor is not ExternalVendor.GENERIC:
                return Match(ExternalLTI(vendor), src, s, e, tag.name, tag.attr("title"))
        return None

    # -- YouTube -----------------------------------------------------------
    @staticmethod
    def youtube_classification(raw: str) -> Optional[YouTube]:
        try:
            parts = urlsplit(raw)
        except ValueError:
            return None
        host = (parts.hostname or "").lower()
        is_yt = ("youtube.com" in host or "youtube-nocookie.com" in host
                 or host == "youtu.be" or host.endswith(".youtu.be"))
        if not is_yt:
            return None
        path = parts.path
        query = dict(parse_qsl(parts.query, keep_blank_values=True))
        vid: Optional[str] = None
        if host == "youtu.be" or host.endswith(".youtu.be"):
            segs = [x for x in path.split("/") if x]
            vid = segs[0] if segs else None
        elif path.startswith(("/embed/", "/shorts/", "/live/")):
            segs = [x for x in path.split("/") if x]
            vid = segs[1] if len(segs) > 1 else None
        elif path == "/watch":
            vid = query.get("v")
        if not vid or not (6 <= len(vid) <= 64) or not re.fullmatch(r"[\w-]+", vid):
            return None
        start: Optional[int] = None
        if "start" in query:
            start = int(query["start"]) if query["start"].isascii() and query["start"].isdigit() else None
        elif "t" in query:
            start = parse_timecode(query["t"])
        return YouTube(vid, start)

    @staticmethod
    def canonical_youtube_url(cls: Classification) -> str:
        if not isinstance(cls, YouTube):
            return ""
        url = f"https://www.youtube.com/watch?v={cls.video_id}"
        if cls.start_seconds and cls.start_seconds > 0:
            url += f"&t={cls.start_seconds}"
        return url


# ---------------------------------------------------------------------------
# placeholder cards
# ---------------------------------------------------------------------------
@dataclass
class ExternalToolCard:
    html_fragment: str
    webloc_contents: str
    url_contents: str
    planned_shortcut_relative_path: Optional[str]
    outcome: tuple  # ("placeholderCard", vendor_raw, relative_path)


class ExternalToolCardBuilder:
    def __init__(self, shortcut_extension: str = "webloc") -> None:
        self.shortcut_extension = shortcut_extension.lstrip(".")

    def card(self, title: str, vendor: ExternalVendor, launch_url: str,
             include_shortcut: bool = True, protected_content: bool = False) -> ExternalToolCard:
        clean = launch_url.replace("\r", "").replace("\n", "")
        title = title.strip() or f"{vendor.display_name} content"
        planned = None
        if include_shortcut:
            stem = sanitize_component(title or vendor.value, 80)
            planned = f"media/shortcuts/{stem}.{self.shortcut_extension}"
        return ExternalToolCard(
            self._fragment(title, vendor, clean, protected_content),
            self._webloc(clean),
            f"[InternetShortcut]\r\nURL={clean}\r\n",
            planned,
            ("placeholderCard", vendor.placeholder_vendor_raw, planned),
        )

    @staticmethod
    def _webloc(url: str) -> str:
        return (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
            '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            '<plist version="1.0">\n<dict>\n\t<key>URL</key>\n'
            f"\t<string>{hs.encode_text(url)}</string>\n</dict>\n</plist>\n"
        )

    @staticmethod
    def _fragment(title: str, vendor: ExternalVendor, url: str, protected: bool) -> str:
        t = hs.encode_text(title)
        badge = hs.encode_text(vendor.badge)
        href = hs.encode_attribute(url)
        name = hs.encode_text(vendor.display_name)
        note = (
            f"{name} streams this from the vendor with its own access control, so the archive "
            "keeps a link to it rather than a saved copy. Open it in a browser while you still "
            "have access."
            if protected else
            f"This {name} activity runs on the vendor's servers and is not part of the offline archive."
        )
        return (
            f'<div class="canvas-archive-card" data-vendor="{vendor.value}" '
            'style="border:1px solid #c8ccd4;border-radius:8px;padding:16px 18px;margin:16px 0;'
            "background:#f7f8fa;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;\">\n"
            '  <div style="display:flex;align-items:center;gap:8px;margin-bottom:6px;">\n'
            '    <span style="font-size:11px;font-weight:700;letter-spacing:.05em;padding:2px 6px;'
            f'border-radius:4px;background:#2b3a55;color:#fff;">{badge}</span>\n'
            f'    <strong style="font-size:15px;color:#1b1f27;">{t}</strong>\n  </div>\n'
            f'  <p style="margin:6px 0 12px;font-size:13px;line-height:1.45;color:#4a5160;">{note}</p>\n'
            f'  <a href="{href}" target="_blank" rel="noopener noreferrer" '
            'style="display:inline-block;font-size:13px;font-weight:600;text-decoration:none;'
            'padding:7px 14px;border-radius:6px;background:#2b3a55;color:#fff;">'
            "Open in browser \u2197</a>\n</div>"
        )
