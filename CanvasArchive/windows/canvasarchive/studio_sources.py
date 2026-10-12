"""Studio / media-object rendition parsing — port of Assets/StudioMediaSources.swift."""

from __future__ import annotations

import json
from dataclasses import dataclass
from urllib.parse import urlparse


@dataclass(frozen=True)
class StudioMediaSource:
    url: str
    height: int
    content_type: str | None = None


def _source(obj, forced_type: str | None = None) -> StudioMediaSource | None:
    if not isinstance(obj, dict):
        return None
    raw = obj.get("url")
    if not isinstance(raw, str) or not raw:
        return None
    if urlparse(raw).scheme.lower() not in ("http", "https"):
        return None
    ctype = forced_type or obj.get("content_type") or obj.get("content-type")
    if isinstance(ctype, str) and not ctype.lower().startswith("video/"):
        return None
    h = obj.get("height", 0)
    if isinstance(h, str):
        h = int(h) if h.strip().lstrip("-").isdigit() else 0
    elif not isinstance(h, int) or isinstance(h, bool):
        h = 0
    return StudioMediaSource(raw, h, ctype if isinstance(ctype, str) else None)


def _extract(data) -> list[StudioMediaSource]:
    if isinstance(data, list):
        return [s for s in (_source(x) for x in data) if s]
    if not isinstance(data, dict):
        return []
    sources = data.get("media_sources")
    if isinstance(sources, list):
        parsed = [s for s in (_source(x) for x in sources) if s]
        if parsed:
            return parsed
    if "media_object" in data:
        parsed = _extract(data["media_object"])
        if parsed:
            return parsed
    ctype = data.get("content-type") or data.get("content_type")
    if isinstance(ctype, str) and ctype.lower().startswith("video/"):
        s = _source(data, forced_type=ctype)
        if s:
            return [s]
    return []


def parse(data: bytes | str) -> list[StudioMediaSource]:
    try:
        return _extract(json.loads(data))
    except (ValueError, TypeError):
        return []


@dataclass(frozen=True)
class StudioTrack:
    locale: str
    kind: str
    url: str | None = None
    content: str | None = None


def _find_tracks(data) -> list:
    if isinstance(data, dict):
        for key in ("media_tracks", "tracks", "captions"):
            if isinstance(data.get(key), list):
                return data[key]
        if isinstance(data.get("media_object"), dict):
            return _find_tracks(data["media_object"])
    return []


def parse_tracks(data: bytes | str) -> list[StudioTrack]:
    """Caption / subtitle tracks described next to a video's renditions."""
    try:
        obj = json.loads(data)
    except (ValueError, TypeError):
        return []
    out: list[StudioTrack] = []
    for t in _find_tracks(obj):
        if not isinstance(t, dict):
            continue
        content = t.get("content") if isinstance(t.get("content"), str) and t.get("content") else None
        url = t.get("url") if isinstance(t.get("url"), str) and t.get("url") else None
        if not (content or url):
            continue
        locale = str(t.get("locale") or t.get("language") or "und")
        out.append(StudioTrack(locale, str(t.get("kind") or "subtitles"), url, content))
    return out


def choose(sources: list[StudioMediaSource], max_height: int) -> StudioMediaSource | None:
    """Best rendition at or under the cap, else the smallest available."""
    if not sources:
        return None
    under = [s for s in sources if 0 < s.height <= max_height]
    if under:
        return max(under, key=lambda s: s.height)
    return min(sources, key=lambda s: s.height)
