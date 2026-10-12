"""Byte-preserving HTML scanner — port of Assets/HTMLParsing.swift.

Deliberately NOT a DOM. The rewriter finds attributes that point at a resource
and splices only those attribute-value substrings; every other byte (whitespace,
attribute order, quote style, case) is preserved so unchanged content hashes the
same on the next sync.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Callable, Optional

Transform = Callable[[str, str, str], Optional[str]]   # (tag, attr, decoded value) -> new value

URL_ATTRIBUTES: dict[str, set[str]] = {
    "a": {"href"},
    "area": {"href"},
    "link": {"href"},
    "img": {"src", "data-src", "data-url", "longdesc"},
    "script": {"src"},
    "iframe": {"src"},
    "embed": {"src"},
    "source": {"src", "srcset"},
    "video": {"src", "poster"},
    "audio": {"src"},
    "object": {"data"},
    "track": {"src"},
    "input": {"src"},
}
UNIVERSAL_URL_ATTRIBUTES = {"data-api-endpoint", "data-download-url"}
RAW_TEXT_ELEMENTS = {"script", "style"}

_NAMED_ENTITIES = {
    "amp": "&", "lt": "<", "gt": ">", "quot": '"', "apos": "'",
    "nbsp": " ", "copy": "©", "reg": "®", "hellip": "…",
    "mdash": "—", "ndash": "–", "lsquo": "‘", "rsquo": "’",
    "ldquo": "“", "rdquo": "”", "times": "×", "divide": "÷",
    "deg": "°",
}


# --------------------------------------------------------------------------
# entities
# --------------------------------------------------------------------------
def decode_entities(s: str) -> str:
    """Decode the entities an attribute value can realistically carry; unknown
    entities are left verbatim."""
    if "&" not in s:
        return s
    out: list[str] = []
    i, n = 0, len(s)
    while i < n:
        if s[i] != "&":
            out.append(s[i])
            i += 1
            continue
        semi = s.find(";", i)
        if semi == -1 or semi - i > 12:
            out.append("&")
            i += 1
            continue
        body = s[i + 1 : semi]
        if body.startswith("#"):
            num = body[1:]
            try:
                value = int(num[1:], 16) if num[:1] in ("x", "X") else int(num, 10)
                out.append(chr(value))
                i = semi + 1
                continue
            except (ValueError, OverflowError):
                pass
        elif body in _NAMED_ENTITIES:
            out.append(_NAMED_ENTITIES[body])
            i = semi + 1
            continue
        out.append("&")
        i += 1
    return "".join(out)


def encode_attribute(s: str, quote: str = '"') -> str:
    out = s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    if quote == '"':
        out = out.replace('"', "&quot;")
    elif quote == "'":
        out = out.replace("'", "&#39;")
    return out


def encode_text(s: str) -> str:
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


# --------------------------------------------------------------------------
# tag tokenising
# --------------------------------------------------------------------------
def quote_aware_tag_end(s: str, start: int) -> Optional[int]:
    """Index of the `>` that ends the tag whose name begins at `start`,
    skipping any `>` inside a quoted value."""
    quote: Optional[str] = None
    for j in range(start, len(s)):
        ch = s[j]
        if quote is not None:
            if ch == quote:
                quote = None
        elif ch in ('"', "'"):
            quote = ch
        elif ch == ">":
            return j
    return None


@dataclass
class _Attr:
    name: str
    value_range: Optional[tuple[int, int]]   # within the tag source, quotes excluded
    quote: Optional[str]


class ParsedTag:
    def __init__(self, source: str) -> None:
        self.source = source
        idx = 1  # skip '<'
        self.is_end_tag = idx < len(source) and source[idx] == "/"
        if self.is_end_tag:
            idx += 1
        name_end = idx
        while name_end < len(source) and not (
            source[name_end].isspace() or source[name_end] in ">/"
        ):
            name_end += 1
        self.name = source[idx:name_end].lower()
        idx = name_end

        attrs: list[_Attr] = []
        saw_slash = False
        n = len(source)
        while idx < n:
            while idx < n and source[idx].isspace():
                idx += 1
            if idx >= n or source[idx] == ">":
                break
            if source[idx] == "/":
                saw_slash = True
                idx += 1
                continue
            an_end = idx
            while an_end < n and not (source[an_end].isspace() or source[an_end] in "=>/"):
                an_end += 1
            attr_name = source[idx:an_end].lower()
            idx = an_end
            while idx < n and source[idx].isspace():
                idx += 1
            if idx >= n or source[idx] != "=":
                if attr_name:
                    attrs.append(_Attr(attr_name, None, None))
                continue
            idx += 1  # '='
            while idx < n and source[idx].isspace():
                idx += 1
            if idx >= n:
                attrs.append(_Attr(attr_name, None, None))
                break
            q = source[idx]
            if q in ('"', "'"):
                v_start = idx + 1
                v_end = v_start
                while v_end < n and source[v_end] != q:
                    v_end += 1
                attrs.append(_Attr(attr_name, (v_start, v_end), q))
                idx = v_end + 1 if v_end < n else v_end
            else:
                v_start = idx
                v_end = v_start
                while v_end < n and not (source[v_end].isspace() or source[v_end] == ">"):
                    v_end += 1
                attrs.append(_Attr(attr_name, (v_start, v_end), None))
                idx = v_end
        self.attrs = attrs
        self.is_self_closing = saw_slash

    def attribute_map(self) -> dict[str, str]:
        m: dict[str, str] = {}
        for a in self.attrs:
            if a.value_range is None:
                m.setdefault(a.name, "")
            else:
                s, e = a.value_range
                m[a.name] = decode_entities(self.source[s:e])
        return m

    def _rewritable(self, attr: str) -> bool:
        if attr == "style":
            return True
        if attr in UNIVERSAL_URL_ATTRIBUTES:
            return True
        return attr in URL_ATTRIBUTES.get(self.name, ())

    def rebuilt(self, transform: Transform) -> str:
        if self.is_end_tag:
            return self.source
        edits: list[tuple[int, int, str, Optional[str]]] = []  # start, end, text, orig quote
        for a in self.attrs:
            if a.value_range is None or not self._rewritable(a.name):
                continue
            s, e = a.value_range
            decoded = decode_entities(self.source[s:e])
            if a.name == "style":
                new = _rewrite_style_urls(decoded, self.name, transform)
                if new is not None and new != decoded:
                    edits.append((s, e, encode_attribute(new, a.quote or '"'), a.quote))
            elif a.name == "srcset":
                new = _rewrite_srcset(decoded, self.name, transform)
                if new is not None and new != decoded:
                    edits.append((s, e, encode_attribute(new, a.quote or '"'), a.quote))
            else:
                repl = transform(self.name, a.name, decoded)
                if repl is not None:
                    edits.append((s, e, encode_attribute(repl, a.quote or '"'), a.quote))
        if not edits:
            return self.source
        edits.sort(key=lambda t: t[0])
        out: list[str] = []
        cursor = 0
        for s, e, text, orig_quote in edits:
            if cursor < s:
                out.append(self.source[cursor:s])
            if orig_quote is None and any(c in ' \t\n\r"\'`<>=' for c in text):
                out.append('"' + text + '"')   # promote an unquoted value that now needs quotes
            else:
                out.append(text)
            cursor = e
        out.append(self.source[cursor:])
        return "".join(out)


_URL_OPEN = re.compile(r"url\(", re.IGNORECASE)


def _rewrite_style_urls(style: str, tag: str, transform: Transform) -> Optional[str]:
    if not _URL_OPEN.search(style):
        return None
    result: list[str] = []
    changed = False
    i = 0
    while i < len(style):
        m = _URL_OPEN.search(style, i)
        if m is None:
            result.append(style[i:])
            break
        result.append(style[i : m.end()])
        close = style.find(")", m.end())
        if close == -1:
            result.append(style[m.end() :])
            break
        inner = style[m.end() : close]
        lead = trail = ""
        trimmed = inner.strip(" \t")
        if len(trimmed) >= 2 and trimmed[0] == '"' and trimmed[-1] == '"':
            lead = trail = '"'
            inner = trimmed[1:-1]
        elif len(trimmed) >= 2 and trimmed[0] == "'" and trimmed[-1] == "'":
            lead = trail = "'"
            inner = trimmed[1:-1]
        else:
            inner = trimmed
        repl = transform(tag, "style", inner)
        if repl is not None:
            result.append(lead + repl + trail)
            changed = True
        else:
            result.append(lead + inner + trail)
        i = close
    return "".join(result) if changed else None


def _rewrite_srcset(srcset: str, tag: str, transform: Transform) -> Optional[str]:
    changed = False
    parts_out: list[str] = []
    for part in srcset.split(","):
        stripped = part.lstrip()
        leading = part[: len(part) - len(stripped)]
        m = re.search(r"\s", stripped)
        if m is None:
            if not stripped:
                parts_out.append(part)
                continue
            r = transform(tag, "srcset", stripped)
            if r is not None:
                changed = True
                parts_out.append(leading + r)
            else:
                parts_out.append(part)
            continue
        url, descriptor = stripped[: m.start()], stripped[m.start() :]
        r = transform(tag, "srcset", url)
        if r is not None:
            changed = True
            parts_out.append(leading + r + descriptor)
        else:
            parts_out.append(part)
    return ",".join(parts_out) if changed else None


# --------------------------------------------------------------------------
# scanning
# --------------------------------------------------------------------------
def _skip_special(html: str, i: int) -> Optional[int]:
    """If a comment/CDATA/doctype/PI starts at `i`, return the index past it."""
    n = len(html)
    if html.startswith("<!--", i):
        j = html.find("-->", i)
        return n if j == -1 else j + 3
    if html.startswith("<![CDATA[", i):
        j = html.find("]]>", i)
        return n if j == -1 else j + 3
    if html.startswith("<!", i) or html.startswith("<?", i):
        j = html.find(">", i)
        return n if j == -1 else j + 1
    return None


def _raw_text_end(html: str, name: str, start: int) -> int:
    m = re.compile(re.escape("</" + name), re.IGNORECASE).search(html, start)
    return len(html) if m is None else m.start()


def rewrite_attributes(html: str, transform: Transform) -> str:
    out: list[str] = []
    i, n = 0, len(html)
    while i < n:
        c = html[i]
        if c != "<":
            # copy a whole run of text at once
            j = html.find("<", i)
            j = n if j == -1 else j
            out.append(html[i:j])
            i = j
            continue
        skipped = _skip_special(html, i)
        if skipped is not None:
            out.append(html[i:skipped])
            i = skipped
            continue
        after = i + 1
        if after >= n or not (html[after].isalpha() or html[after] == "/"):
            out.append(c)
            i += 1
            continue
        gt = quote_aware_tag_end(html, after)
        if gt is None:
            out.append(html[i:])
            i = n
            continue
        parsed = ParsedTag(html[i : gt + 1])
        out.append(parsed.rebuilt(transform))
        i = gt + 1
        if not parsed.is_end_tag and not parsed.is_self_closing and parsed.name in RAW_TEXT_ELEMENTS:
            j = _raw_text_end(html, parsed.name, i)
            out.append(html[i:j])
            i = j
    return "".join(out)


@dataclass
class Tag:
    name: str
    is_end_tag: bool
    is_self_closing: bool
    attributes: dict[str, str] = field(default_factory=dict)
    start: int = 0
    end: int = 0   # exclusive

    def attr(self, key: str) -> Optional[str]:
        return self.attributes.get(key.lower())


def scan_tags(html: str) -> list[Tag]:
    tags: list[Tag] = []
    i, n = 0, len(html)
    while i < n:
        if html[i] != "<":
            j = html.find("<", i)
            i = n if j == -1 else j
            continue
        skipped = _skip_special(html, i)
        if skipped is not None:
            i = skipped
            continue
        after = i + 1
        if after >= n or not (html[after].isalpha() or html[after] == "/"):
            i += 1
            continue
        gt = quote_aware_tag_end(html, after)
        if gt is None:
            break
        parsed = ParsedTag(html[i : gt + 1])
        tags.append(Tag(parsed.name, parsed.is_end_tag, parsed.is_self_closing,
                        parsed.attribute_map(), i, gt + 1))
        i = gt + 1
        if not parsed.is_end_tag and not parsed.is_self_closing and parsed.name in RAW_TEXT_ELEMENTS:
            i = _raw_text_end(html, parsed.name, i)
    return tags


def element_range(html: str, open_tag: Tag) -> tuple[int, int]:
    """Span of the whole element opened by `open_tag` (nesting aware). Falls
    back to the start tag's own span when no close is found."""
    if open_tag.is_end_tag or open_tag.is_self_closing:
        return open_tag.start, open_tag.end
    name = open_tag.name
    open_prefix, close_prefix = "<" + name, "</" + name
    depth = 1
    cursor = open_tag.end
    n = len(html)
    while cursor < n:
        lt = html.find("<", cursor)
        if lt == -1:
            break
        if html.startswith("<!--", lt):
            j = html.find("-->", lt)
            cursor = n if j == -1 else j + 3
            continue
        low = html[lt : lt + len(close_prefix) + 1].lower()
        if low.startswith(close_prefix):
            gt = quote_aware_tag_end(html, lt + 1)
            if gt is not None:
                depth -= 1
                cursor = gt + 1
                if depth == 0:
                    return open_tag.start, cursor
                continue
        if low.startswith(open_prefix):
            gt = quote_aware_tag_end(html, lt + 1)
            if gt is not None:
                after_name = lt + len(open_prefix)
                if after_name <= gt and (
                    after_name == n or html[after_name] in " />\t\n\r" or after_name == gt
                ):
                    depth += 1
                cursor = gt + 1
                continue
        cursor = lt + 1
    return open_tag.start, open_tag.end


# --------------------------------------------------------------------------
# charset / mojibake
# --------------------------------------------------------------------------
def ensuring_utf8_charset(html: str) -> str:
    """Guarantee a `<meta charset>` so file:// documents are not read as cp1252."""
    low_head = re.search(r"<head", html, re.IGNORECASE)
    if low_head:
        head_close = re.search(r"</head", html[low_head.start():], re.IGNORECASE)
        head_slice = html[low_head.start(): low_head.start() + head_close.start()] if head_close \
            else html[low_head.start():]
        if "charset" in head_slice.lower():
            return html
    elif "charset" in html[:2048].lower():
        return html

    meta = '<meta charset="utf-8">'
    m = re.search(r"<head", html, re.IGNORECASE)
    if m:
        gt = html.find(">", m.start())
        if gt != -1:
            return html[: gt + 1] + "\n" + meta + html[gt + 1 :]
    m = re.search(r"<html", html, re.IGNORECASE)
    if m:
        gt = html.find(">", m.start())
        if gt != -1:
            return html[: gt + 1] + "\n<head>" + meta + "</head>" + html[gt + 1 :]
    m = re.search(r"<body", html, re.IGNORECASE)
    if m:
        return html[: m.start()] + "<head>" + meta + "</head>\n" + html[m.start() :]
    return "<head>" + meta + "</head>\n" + html


_MOJIBAKE_TELLTALES = [
    "Ã©", "Ã¨", "Ã¢", "Ã«", "Ã¯", "Ã´", "Ã¶", "Ã¼", "Ã ", "Ã‰",
    "â€™", "â€œ", "â€\u009d", "â€“", "â€”", "â€¦",
    "â\u0080", "Â ", "Ã‚",
    "Ã", "â€",
]


def _telltale_count(s: str) -> int:
    return sum(s.count(needle) for needle in _MOJIBAKE_TELLTALES) if s else 0


def _reencode(s: str) -> Optional[bytes]:
    """Recover the original bytes of a string that was decoded as Latin-1 or as
    Windows-1252 (browser-style: the five bytes cp1252 leaves undefined, e.g.
    0x9D, surface as the matching C1 control character)."""
    out = bytearray()
    for ch in s:
        try:
            out += ch.encode("cp1252")
        except UnicodeEncodeError:
            if ord(ch) < 256:
                out.append(ord(ch))
            else:
                return None
    return bytes(out)


def repair_double_encoded_utf8(s: str) -> str:
    """Undo UTF-8 bytes that were decoded as Latin-1/Windows-1252 and re-stored.

    Divergence from the Swift version, deliberately: Swift only tried Latin-1,
    which fails on the `€` in the common cp1252 form (`â€œ`), so real-world
    Canvas mojibake was left unrepaired. Here Latin-1 is tried first, then
    cp1252. A pass is kept only if it strictly reduces the telltale count.
    """
    current = s
    for _ in range(2):
        before = _telltale_count(current)
        if before < 2:
            break
        raw = _reencode(current)
        if raw is None:
            return current
        try:
            decoded = raw.decode("utf-8")
        except UnicodeDecodeError:
            return current
        if _telltale_count(decoded) >= before:
            break
        current = decoded
    return current
