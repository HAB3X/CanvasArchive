"""Stable content fingerprints for incremental sync — port of Sync/ContentHasher.swift.

Canvas bumps `updated_at` on events that never change what a student reads, so
the diff is taken over a canonical form of the *source* fields: session noise is
stripped from URLs, absolute scheme+host prefixes are dropped, RCE data-api-*
attributes are removed, and whitespace is normalised.
"""

from __future__ import annotations

import hashlib
import json
import re
from typing import Any, Iterable

_FIELD_SEPARATOR = "\x1f"

_VOLATILE_QUERY = [
    r"([?&])verifier=[^&\"'\s>]*",
    r"([?&])wrap=1\b",
    r"([?&])access_token=[^&\"'\s>]*",
    r"([?&])instfs_[^=]*=[^&\"'\s>]*",
    r"([?&])download_frd=[01]\b",
    r"([?&])fd_cookie_set=[^&\"'\s>]*",
    r"([?&])no_cache=[^&\"'\s>]*",
]
_VOLATILE_RES = [re.compile(p, re.IGNORECASE) for p in _VOLATILE_QUERY]
_ABS_HOST = re.compile(r"https?://[^/\s\"'()<>]+/", re.IGNORECASE)
_DATA_API = re.compile(
    r"\s+data-api-(returntype|endpoint)\s*=\s*(\"[^\"]*\"|'[^']*')", re.IGNORECASE
)


def _sha256_hex(s: str) -> str:
    return hashlib.sha256(s.encode("utf-8")).hexdigest()


def _strip_url_noise(s: str) -> str:
    s = _ABS_HOST.sub("/", s)
    for rx in _VOLATILE_RES:
        s = rx.sub("", s)
    return s


def canonicalize_html(html: str) -> str:
    s = _strip_url_noise(html)
    s = re.sub(r"\?(&|;)", "?", s)
    s = re.sub(r"\?([\"'\s>])", r"\1", s)
    s = _DATA_API.sub("", s)
    s = s.replace("\r\n", "\n").replace("\r", "\n")
    s = re.sub(r"[ \t]+\n", "\n", s)
    s = re.sub(r"\n{3,}", "\n\n", s)
    s = re.sub(r"[ \t]{2,}", " ", s)
    return s.strip()


def _normalize_scalar(value: str) -> str:
    s = _strip_url_noise(value)
    s = s.replace("\r\n", "\n").replace("\r", "\n")
    s = re.sub(r"[ \t]{2,}", " ", s)
    return s.strip()


def hash_html(html: str) -> str:
    return _sha256_hex(canonicalize_html(html))


def signature(fields: Iterable[str | None]) -> str:
    """Signature over ordered raw fields; None hashes as the empty string."""
    h = hashlib.sha256()
    for f in fields:
        h.update(_normalize_scalar(f or "").encode("utf-8"))
        h.update(_FIELD_SEPARATOR.encode("utf-8"))
    return h.hexdigest()


def _jquote(s: str) -> str:
    out = ['"']
    for ch in s:
        out.append({'"': '\\"', "\\": "\\\\", "\n": "\\n", "\t": "\\t", "\r": "\\r"}.get(ch, ch))
    out.append('"')
    return "".join(out)


def _canonical(obj: Any) -> str:
    if isinstance(obj, dict):
        inner = ",".join(f"{_jquote(k)}:{_canonical(obj[k])}" for k in sorted(obj))
        return "{" + inner + "}"
    if isinstance(obj, list):
        return "[" + ",".join(_canonical(x) for x in obj) + "]"
    if obj is None:
        return "null"
    if isinstance(obj, bool):  # before int: bool is an int subclass
        return "true" if obj else "false"
    if isinstance(obj, int):
        return str(obj)
    if isinstance(obj, float):
        return str(int(obj)) if obj == int(obj) else repr(obj)
    if isinstance(obj, str):
        return _jquote(_normalize_scalar(obj))
    return _jquote(_normalize_scalar(str(obj)))


def hash_json_value(obj: Any) -> str:
    return _sha256_hex(_canonical(obj))


def hash_json(data: bytes | str) -> str:
    """Malformed JSON hashes as the empty canonical form (self-consistent)."""
    try:
        return hash_json_value(json.loads(data))
    except (ValueError, TypeError):
        return _sha256_hex("")
