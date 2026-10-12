"""Canvas reference resolution — port of Assets/CanvasReferenceResolver.swift.

Turns a link/asset reference as written in a Canvas body into a planned,
course-directory-relative archive path plus (for files) the Canvas file id.

Path scheme (course-relative, POSIX, deterministic):
    files/<folder path>/<name>        files/by-id/<id>
    pages/<slug>.html                 assignments/<id>[-<slug>].html
    announcements/<id>[-<slug>].html  discussions/<id>[-<slug>].html
    modules/items/<id>.html           assets/<url-hash>[.ext]   (remote assets)
"""

from __future__ import annotations

import posixpath
import re
import unicodedata
from dataclasses import dataclass
from enum import Enum
from typing import Optional
from urllib.parse import unquote, urlsplit

from . import asset_hosts, content_hasher


class Kind(str, Enum):
    IMAGE = "image"
    FILE = "file"
    STYLESHEET = "stylesheet"
    SCRIPT = "script"
    MEDIA = "media"
    CANVAS_OBJECT_REFERENCE = "canvasObjectReference"
    INTERNAL_DOCUMENT_LINK = "internalDocumentLink"


class ImageStrategy(str, Enum):
    LOCALIZE_CANVAS_AND_KNOWN_CDNS = "localizeCanvasAndKnownCDNs"
    LOCALIZE_ALL = "localizeAll"
    KEEP_REMOTE = "keepRemote"


@dataclass(frozen=True)
class DiscoveredAssetRef:
    kind: Kind
    original_url: str
    canvas_file_id: Optional[int]
    planned_relative_path: str


@dataclass(frozen=True)
class FileNameHint:
    display_name: str
    folder_path: Optional[str] = None


@dataclass(frozen=True)
class Resolution:
    is_internal: bool
    ref: Optional[DiscoveredAssetRef] = None
    rewritten_target: Optional[str] = None


# ---------------------------------------------------------------------------
# PathSanitizer (the Swift file has a second, shorter-limit sanitizer)
# ---------------------------------------------------------------------------
_DANGEROUS = set("‪‫‬‭‮​‌‍‎‏﻿")
_RESERVED_BASE = {"CON", "PRN", "AUX", "NUL"} | {f"COM{n}" for n in range(1, 10)} | {
    f"LPT{n}" for n in range(1, 10)
}
_ILLEGAL = set('<>:"/\\|?*')
_BAD_PERCENT = re.compile(r"%(?![0-9A-Fa-f]{2})")


def _removing_percent_encoding(s: str) -> str:
    """Strict, like Foundation: any malformed escape or invalid UTF-8 leaves the
    string untouched."""
    if _BAD_PERCENT.search(s):
        return s
    try:
        return unquote(s, errors="strict")
    except UnicodeDecodeError:
        return s


def _path_extension(s: str) -> str:
    dot = s.rfind(".")
    if dot <= 0 or dot == len(s) - 1:
        return ""
    return s[dot + 1 :]


def sanitize_component(raw: str, max_length: int = 120) -> str:
    if not raw:
        return "untitled"
    s = unicodedata.normalize("NFC", raw)
    s = "".join(ch for ch in s if ch not in _DANGEROUS)
    s = _removing_percent_encoding(s)
    s = "".join(ch for ch in s if ord(ch) >= 0x20 and ch not in _ILLEGAL)
    s = s.strip(" _")
    while s and s[-1] in ". _":
        s = s[:-1]
    if not s:
        return "untitled"
    base = s.split(".")[0].upper() if s.split(".")[0] else s.upper()
    if base in _RESERVED_BASE:
        s = "_" + s
    if len(s) > max_length:
        ext = _path_extension(s)
        if not ext or len(ext) > 10:
            s = s[:max_length]
        else:
            stem = s[: len(s) - len(ext) - 1]
            s = stem[: max_length - len(ext) - 1] + "." + ext
    return s or "untitled"


# ---------------------------------------------------------------------------
# Path planner
# ---------------------------------------------------------------------------
class DefaultPathPlanner:
    def file(self, id: int, display_name: Optional[str], folder_path: Optional[str]) -> str:
        if not display_name:
            return f"files/by-id/{id}"
        folder = self.sanitized_folder(folder_path)
        leaf = sanitize_component(display_name)
        return f"files/{folder}/{leaf}" if folder else f"files/{leaf}"

    def file_common_cartridge(self, path: str) -> str:
        decoded = _removing_percent_encoding(path)
        parts = [sanitize_component(p) for p in decoded.split("/") if p]
        return "files/" + "/".join(parts)

    def page(self, slug: str) -> str:
        return f"pages/{sanitize_component(_removing_percent_encoding(slug))}.html"

    def assignment(self, id: int, slug: Optional[str] = None) -> str:
        return self._doc("assignments", id, slug)

    def announcement(self, id: int, slug: Optional[str] = None) -> str:
        return self._doc("announcements", id, slug)

    def discussion(self, id: int, slug: Optional[str] = None) -> str:
        return self._doc("discussions", id, slug)

    def quiz(self, id: int, slug: Optional[str] = None) -> str:
        return self._doc("quizzes", id, slug)

    def module_item(self, id: int) -> str:
        return f"modules/items/{id}.html"

    def remote_asset(self, url: str) -> str:
        digest = content_hasher.signature([url])[:20]
        ext = posixpath.splitext(urlsplit(url).path)[1].lstrip(".").lower()
        safe = f".{ext}" if ext and len(ext) <= 5 and ext.isalnum() else ""
        return f"assets/{digest}{safe}"

    @staticmethod
    def _doc(dirname: str, id: int, slug: Optional[str]) -> str:
        if slug:
            return f"{dirname}/{id}-{sanitize_component(_removing_percent_encoding(slug))}.html"
        return f"{dirname}/{id}.html"

    @staticmethod
    def sanitized_folder(full: Optional[str]) -> str:
        if not full:
            return ""
        comps = [c for c in full.replace("\\", "/").split("/") if c]
        if comps and comps[0].lower() == "course files":
            comps = comps[1:]
        return "/".join(sanitize_component(c) for c in comps)


# ---------------------------------------------------------------------------
# Resolver
# ---------------------------------------------------------------------------
_SKIP_PREFIXES = ("#", "mailto:", "tel:", "javascript:", "data:", "blob:", "about:", "sms:")


def _split_query(s: str) -> tuple[str, Optional[str]]:
    q = s.find("?")
    return (s, None) if q == -1 else (s[:q], s[q + 1 :])


def _int(s: str) -> Optional[int]:
    return int(s) if s.isascii() and s.isdigit() else None


class CanvasReferenceResolver:
    def __init__(
        self,
        canvas_host: Optional[str],
        base_course_id: int,
        planner: Optional[DefaultPathPlanner] = None,
        remote_asset_policy: ImageStrategy = ImageStrategy.LOCALIZE_ALL,
        file_index: Optional[dict[int, FileNameHint]] = None,
    ) -> None:
        self.canvas_host = canvas_host.lower() if canvas_host else None
        self.base_course_id = base_course_id
        self.planner = planner or DefaultPathPlanner()
        self.remote_asset_policy = remote_asset_policy
        self.file_index = file_index or {}

    # -- public -----------------------------------------------------------
    def resolve(self, raw_value: str, tag: str, attr: str) -> Optional[Resolution]:
        value = raw_value.strip()
        if not value:
            return None
        lower = value.lower()
        if any(lower.startswith(p) for p in _SKIP_PREFIXES):
            return None
        if value.startswith("$"):
            return self._resolve_token(value, tag, attr)

        parts = None
        if "://" in value or value.startswith("//"):
            try:
                parts = urlsplit(value)
            except ValueError:
                parts = None
        if parts is not None and parts.hostname:
            host = parts.hostname
            if not self._is_canvas_host(host):
                full = value if "://" in value else "https:" + value
                return self._remote_asset(full, host, tag, attr)
            path = parts.path
            query = parts.query or None
            return self._resolve_path(path, query, value, tag, attr)
        if value.startswith("//"):
            return Resolution(False)

        if value.startswith("/"):
            p, q = _split_query(value)
            return self._resolve_path(p, q, value, tag, attr)

        if "/files/" in value or value.startswith("files/"):
            p, q = _split_query("/" + value.lstrip("./"))
            return self._resolve_path(p, q, value, tag, attr)
        return None

    # -- helpers ----------------------------------------------------------
    def _planned_file(self, id: int) -> str:
        hint = self.file_index.get(id)
        return self.planner.file(id, hint.display_name if hint else None,
                                 hint.folder_path if hint else None)

    @staticmethod
    def _is_image_context(tag: str, attr: str) -> bool:
        return tag == "img" or tag == "source" or attr == "poster" or attr == "srcset"

    def _is_canvas_host(self, host: str) -> bool:
        h = host.lower()
        if not self.canvas_host:
            return False
        if h == self.canvas_host:
            return True
        return self.canvas_host.endswith("instructure.com") and h.endswith(".instructure.com")

    def _remote_asset(self, value: str, host: str, tag: str, attr: str) -> Resolution:
        image = self._is_image_context(tag, attr)
        media = tag in ("video", "audio")
        policy = self.remote_asset_policy
        if policy == ImageStrategy.KEEP_REMOTE:
            wanted = False
        elif policy == ImageStrategy.LOCALIZE_ALL:
            wanted = image or media
        else:
            wanted = (image or media) and asset_hosts.is_downloadable_asset_host(host)
        if not wanted:
            return Resolution(False)
        planned = self.planner.remote_asset(value)
        return Resolution(
            False,
            DiscoveredAssetRef(Kind.IMAGE if image else Kind.MEDIA, value, None, planned),
            planned,
        )

    @staticmethod
    def _object_reference(value: str) -> Resolution:
        return Resolution(True, DiscoveredAssetRef(Kind.CANVAS_OBJECT_REFERENCE, value, None, ""), None)

    def _resolve_token(self, value: str, tag: str, attr: str) -> Resolution:
        second = value.find("$", 1)
        if second == -1:
            return self._object_reference(value)
        token = value[: second + 1].upper()
        rest = value[second + 1 :]
        if rest.startswith("/"):
            rest = rest[1:]
        rest_path, rest_query = _split_query(rest)

        if token == "$IMS-CC-FILEBASE$":
            planned = self.planner.file_common_cartridge(rest_path)
            return Resolution(True, DiscoveredAssetRef(Kind.FILE, value, None, planned), planned)
        if token == "$WIKI_REFERENCE$":
            segs = [s for s in rest_path.split("/") if s]
            if len(segs) >= 2 and segs[0] == "pages":
                planned = self.planner.page(segs[1])
                return Resolution(
                    True, DiscoveredAssetRef(Kind.INTERNAL_DOCUMENT_LINK, value, None, planned), planned
                )
            return self._object_reference(value)
        if token == "$CANVAS_COURSE_REFERENCE$":
            # the token stands in for "/courses/<this course>"
            return self._resolve_path(f"/courses/{self.base_course_id}/" + rest_path,
                                      rest_query, value, tag, attr)
        if token == "$CANVAS_OBJECT_REFERENCE$":
            fid = self._trailing_id(("files", "attachments", "media_attachments_iframe"), rest_path)
            if fid is not None:
                planned = self._planned_file(fid)
                return Resolution(True, DiscoveredAssetRef(Kind.FILE, value, fid, planned), planned)
            return self._object_reference(value)
        return self._object_reference(value)

    @staticmethod
    def _trailing_id(markers: tuple[str, ...], path: str) -> Optional[int]:
        segs = [s for s in path.split("/") if s]
        for name in markers:
            if name in segs:
                idx = segs.index(name)
                if idx + 1 < len(segs):
                    v = _int(segs[idx + 1])
                    if v is not None:
                        return v
        if segs:
            return _int(segs[-1])
        return None

    def _file_resolution(self, id: int, original: str, tag: str, attr: str) -> Resolution:
        planned = self._planned_file(id)
        kind = Kind.IMAGE if self._is_image_context(tag, attr) else Kind.FILE
        return Resolution(True, DiscoveredAssetRef(kind, original, id, planned), planned)

    @staticmethod
    def _internal_doc(original: str, planned: str) -> Resolution:
        return Resolution(
            True, DiscoveredAssetRef(Kind.INTERNAL_DOCUMENT_LINK, original, None, planned), planned
        )

    def _resolve_path(self, path: str, query: Optional[str], original: str,
                      tag: str, attr: str) -> Resolution:
        segs = [s for s in path.split("/") if s]

        if "files" in segs:
            idx = segs.index("files")
            if idx + 1 < len(segs):
                fid = _int(segs[idx + 1])
                if fid is not None:
                    return self._file_resolution(fid, original, tag, attr)

        if "courses" in segs:
            c = segs.index("courses")
            if c + 2 < len(segs):
                thing = segs[c + 2]
                tail = segs[c + 3 :]
                if thing == "pages" and tail:
                    return self._internal_doc(original, self.planner.page(tail[0]))
                if thing == "assignments" and tail and _int(tail[0]) is not None:
                    return self._internal_doc(original, self.planner.assignment(_int(tail[0])))
                if thing == "discussion_topics" and tail and _int(tail[0]) is not None:
                    return self._internal_doc(original, self.planner.discussion(_int(tail[0])))
                if thing == "quizzes" and tail and _int(tail[0]) is not None:
                    return self._internal_doc(original, self.planner.quiz(_int(tail[0])))
                if thing == "announcements" and tail and _int(tail[0]) is not None:
                    return self._internal_doc(original, self.planner.announcement(_int(tail[0])))
                if thing == "modules" and len(tail) >= 2 and tail[0] == "items" \
                        and _int(tail[1]) is not None:
                    return self._internal_doc(original, self.planner.module_item(_int(tail[1])))
                if thing == "files" and tail and _int(tail[0]) is not None:
                    return self._file_resolution(_int(tail[0]), original, tag, attr)

        # internal host, but not a shape we localize
        return Resolution(True)
