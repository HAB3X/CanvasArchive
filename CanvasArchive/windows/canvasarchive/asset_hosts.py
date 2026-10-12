"""Hosts that serve Canvas binary assets — port of Assets/CanvasAssetHosts.swift."""

from __future__ import annotations

import posixpath
from urllib.parse import urlparse


def is_downloadable_asset_host(host: str | None) -> bool:
    h = (host or "").lower()
    if not h:
        return False
    if h.endswith(".amazonaws.com") and ("instructure" in h or "canvas" in h):
        return True
    if h.endswith(".cloudfront.net"):
        return True
    if h == "canvas-user-content.com" or h.endswith(".canvas-user-content.com"):
        return True
    if h == "inscloudgate.net" or h.endswith(".inscloudgate.net"):
        return True
    if h.endswith(".inscloud.net") or h.startswith("inst-fs-"):
        return True
    if h == "instructuremedia.com" or h.endswith(".instructuremedia.com"):
        return True
    return False


_EXT_BY_MIME = {
    "application/pdf": "pdf",
    "application/msword": "doc",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
    "application/vnd.ms-excel": "xls",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
    "application/vnd.ms-powerpoint": "ppt",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
    "application/vnd.oasis.opendocument.text": "odt",
    "application/vnd.oasis.opendocument.spreadsheet": "ods",
    "application/vnd.oasis.opendocument.presentation": "odp",
    "application/zip": "zip",
    "application/x-zip-compressed": "zip",
    "application/rtf": "rtf",
    "text/rtf": "rtf",
    "text/plain": "txt",
    "text/csv": "csv",
    "text/html": "html",
    "image/png": "png",
    "image/jpeg": "jpg",
    "image/gif": "gif",
    "image/webp": "webp",
    "image/svg+xml": "svg",
    "image/bmp": "bmp",
    "image/tiff": "tif",
    "video/mp4": "mp4",
    "video/quicktime": "mov",
    "video/webm": "webm",
    "audio/mpeg": "mp3",
    "audio/mp4": "m4a",
    "audio/x-m4a": "m4a",
    "audio/wav": "wav",
    "audio/x-wav": "wav",
}


def file_extension(content_type: str | None, url: str | None) -> str | None:
    """Declared content type first, then the URL path; None if nothing usable."""
    if content_type:
        raw = content_type.split(";")[0].strip().lower()
        if raw in _EXT_BY_MIME:
            return _EXT_BY_MIME[raw]
    if url:
        ext = posixpath.splitext(urlparse(url).path)[1].lstrip(".").lower()
        if ext and len(ext) <= 5 and ext.isalnum():
            return ext
    return None
