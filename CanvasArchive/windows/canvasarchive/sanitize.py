"""Deterministic filename hardening — port of Storage/FilenameSanitizer.swift.

Output must match the Swift implementation byte for byte so an archive written
on macOS resolves to the same layout on Windows or Linux.
"""

from __future__ import annotations

import hashlib
import unicodedata

MAX_COMPONENT_BYTES = 255
EMPTY_REPLACEMENT = "untitled"

_RESERVED = set('/\\:?*|"<>')
_DEVICE_NAMES = {"CON", "PRN", "AUX", "NUL"} | {f"COM{n}" for n in range(1, 10)} | {
    f"LPT{n}" for n in range(1, 10)
}
# Unicode White_Space property (what Swift's `properties.isWhitespace` tests).
_WHITESPACE = {
    0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680,
    *range(0x2000, 0x200B), 0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
}


def _graphemes(s: str):
    """Approximate extended grapheme clusters (stdlib has no segmenter).

    A cluster is a base character plus any following combining marks, variation
    selectors, emoji skin-tone modifiers, and ZWJ-joined characters.
    """
    cluster = ""
    join_next = False
    for ch in s:
        cp = ord(ch)
        attaches = (
            unicodedata.category(ch) in ("Mn", "Me", "Mc")
            or cp == 0x200D
            or 0x1F3FB <= cp <= 0x1F3FF
            or cp == 0xFE0F
        )
        if cluster and (attaches or join_next):
            cluster += ch
            join_next = cp == 0x200D
        else:
            if cluster:
                yield cluster
            cluster = ch
            join_next = False
    if cluster:
        yield cluster


def _utf8_len(s: str) -> int:
    return len(s.encode("utf-8"))


def short_hash(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()[:8]


def split_extension(name: str) -> tuple[str, str]:
    dot = name.rfind(".")
    if dot <= 0:
        return name, ""
    body = name[dot + 1 :]
    if 1 <= len(body) <= 20 and " " not in body:
        return name[:dot], name[dot:]
    return name, ""


def clamp(s: str, limit: int) -> str:
    if _utf8_len(s) <= limit:
        return s
    out, used = [], 0
    for g in _graphemes(s):
        size = _utf8_len(g)
        if used + size > limit:
            break
        out.append(g)
        used += size
    return "".join(out)


def _truncate(name: str, limit: int, original: str) -> str:
    h = "-" + short_hash(original)
    stem, ext = split_extension(name)
    stem_budget = limit - _utf8_len(ext) - _utf8_len(h)
    if stem_budget >= 1:
        trimmed = clamp(stem, stem_budget)
        while trimmed and trimmed[-1] in " .":
            trimmed = trimmed[:-1]
        return trimmed + h + ext
    whole = max(1, limit - _utf8_len(h))
    return clamp(name, whole) + h


def sanitize_component(raw: str) -> str:
    normalized = unicodedata.normalize("NFC", raw)

    scrubbed: list[str] = []
    for ch in normalized:
        cp = ord(ch)
        if cp in _WHITESPACE:
            scrubbed.append(" ")
        elif cp < 0x20 or cp == 0x7F:
            continue
        elif ch in _RESERVED:
            scrubbed.append("_")
        else:
            scrubbed.append(ch)

    result = " ".join(p for p in "".join(scrubbed).split(" ") if p)

    result = result.lstrip(".")
    while result and result[-1] in ". ":
        result = result[:-1]

    if not result:
        result = EMPTY_REPLACEMENT

    stem, ext = split_extension(result)
    if stem.upper() in _DEVICE_NAMES:
        result = stem + "_" + ext

    if _utf8_len(result) > MAX_COMPONENT_BYTES:
        result = _truncate(result, MAX_COMPONENT_BYTES, raw)
    return result


def sanitize_path(raw: str) -> str:
    parts = [p for p in raw.replace("\\", "/").split("/") if p and p not in (".", "..")]
    return "/".join(c for c in (sanitize_component(p) for p in parts) if c)


def unique_name(desired: str, taken: set[str]) -> str:
    base = sanitize_component(desired)
    taken_lower = {t.lower() for t in taken}
    if base.lower() not in taken_lower:
        return base
    stem, ext = split_extension(base)
    counter = 2
    while True:
        suffix = f" ({counter})"
        candidate_stem = stem
        candidate = candidate_stem + suffix + ext
        if _utf8_len(candidate) > MAX_COMPONENT_BYTES:
            budget = MAX_COMPONENT_BYTES - _utf8_len(ext) - _utf8_len(suffix)
            candidate_stem = clamp(stem, max(1, budget))
            candidate = candidate_stem + suffix + ext
        if candidate.lower() not in taken_lower:
            return candidate
        counter += 1
        if counter > 100_000:
            return candidate_stem + "-" + short_hash(f"{desired}#{counter}") + ext
