"""Offline LaTeX rendering — port of Assets/MathAssetInjector.swift.

Server-rendered `equation_image` PNGs 404 offline, so they are folded into
delimited `<span class="math-tex">` and KaTeX is wired in from vendor/katex.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field

from . import html_scan as hs
from .references import DiscoveredAssetRef, Kind

VENDOR_DIR = "vendor/katex"

_IMG_RE = re.compile(
    r"<img\b[^>]*\bclass\s*=\s*(\"[^\"]*equation_image[^\"]*\"|'[^']*equation_image[^']*')[^>]*>",
    re.IGNORECASE,
)


@dataclass
class InjectResult:
    html: str
    asset_refs: list[DiscoveredAssetRef] = field(default_factory=list)
    did_inject: bool = False


def _attr(name: str, tag: str):
    m = re.search(rf"\b{re.escape(name)}\s*=\s*(\"([^\"]*)\"|'([^']*)')", tag, re.IGNORECASE)
    if not m:
        return None
    return m.group(2) if m.group(2) is not None else m.group(3)


def latex_from_equation_image(tag: str):
    v = _attr("data-equation-content", tag)
    if v is not None:
        return hs.decode_entities(v)
    v = _attr("title", tag)
    if v is not None:
        return hs.decode_entities(v)
    v = _attr("alt", tag)
    if v is not None:
        d = hs.decode_entities(v)
        for p in ("LaTeX:", "latex:"):
            if d.startswith(p):
                d = d[len(p):]
        return d.strip(" \t")
    return None


def rewrite_equation_images(html: str) -> tuple[str, bool]:
    if "equation_image" not in html:
        return html, False
    changed = False

    def sub(m: re.Match) -> str:
        nonlocal changed
        latex = latex_from_equation_image(m.group(0))
        if latex:
            changed = True
            return '<span class="math-tex">\\(' + hs.encode_text(latex) + "\\)</span>"
        return m.group(0)

    return _IMG_RE.sub(sub, html), changed


def _strip_opaque(html: str) -> str:
    for tag in ("script", "style", "code", "pre"):
        html = re.sub(rf"<{tag}\b[^>]*>.*?</{tag}\s*>", " ", html, flags=re.IGNORECASE | re.DOTALL)
    return html


def contains_delimited_math(html: str) -> bool:
    s = _strip_opaque(html)
    return bool(
        re.search(r"\\\(.*?\\\)", s, re.DOTALL)
        or re.search(r"\\\[.*?\\\]", s, re.DOTALL)
        or re.search(r"\$\$.+?\$\$", s, re.DOTALL)
    )


def contains_math_markup(html: str) -> bool:
    return any(n in html for n in (
        'class="math_equation"', "class='math_equation'", "equation_image",
        "data-equation-content", "MathJax", "math-tex"))


def head_block(vendor_prefix: str) -> str:
    base = f"{vendor_prefix}{VENDOR_DIR}"
    return (
        f'<link rel="stylesheet" href="{base}/katex.min.css">\n'
        f'<script defer src="{base}/katex.min.js"></script>\n'
        f'<script defer src="{base}/contrib/auto-render.min.js"></script>\n'
        "<script>\n"
        'document.addEventListener("DOMContentLoaded", function () {\n'
        '  if (typeof renderMathInElement !== "function") { return; }\n'
        "  renderMathInElement(document.body, {\n"
        "    delimiters: [\n"
        '      { left: "$$", right: "$$", display: true },\n'
        '      { left: "\\\\[", right: "\\\\]", display: true },\n'
        '      { left: "\\\\(", right: "\\\\)", display: false }\n'
        "    ],\n"
        '    ignoredTags: ["script", "noscript", "style", "textarea", "pre", "code"],\n'
        "    throwOnError: false\n"
        "  });\n"
        "});\n"
        "</script>"
    )


def insert_into_head(html: str, block: str) -> str:
    m = re.search(r"</head>", html, re.IGNORECASE)
    if m:
        return html[: m.start()] + block + "\n" + html[m.start():]
    m = re.search(r"<head", html, re.IGNORECASE)
    if m:
        gt = html.find(">", m.start())
        if gt != -1:
            return html[: gt + 1] + "\n" + block + "\n" + html[gt + 1:]
    m = re.search(r"<html", html, re.IGNORECASE)
    if m:
        gt = html.find(">", m.start())
        if gt != -1:
            return html[: gt + 1] + "\n<head>\n" + block + "\n</head>\n" + html[gt + 1:]
    m = re.search(r"<body", html, re.IGNORECASE)
    if m:
        return html[: m.start()] + "<head>\n" + block + "\n</head>\n" + html[m.start():]
    return "<head>\n" + block + "\n</head>\n" + html


def inject(html: str, depth_from_archive_root: int) -> InjectResult:
    without_images, rewrote = rewrite_equation_images(html)
    if "katex.min.css" in without_images:
        return InjectResult(without_images)
    if not (rewrote or contains_delimited_math(without_images) or contains_math_markup(without_images)):
        return InjectResult(without_images)
    prefix = "../" * depth_from_archive_root if depth_from_archive_root > 0 else ""
    injected = insert_into_head(without_images, head_block(prefix))
    d = VENDOR_DIR
    refs = [
        DiscoveredAssetRef(Kind.STYLESHEET, f"{d}/katex.min.css", None, f"{d}/katex.min.css"),
        DiscoveredAssetRef(Kind.SCRIPT, f"{d}/katex.min.js", None, f"{d}/katex.min.js"),
        DiscoveredAssetRef(Kind.SCRIPT, f"{d}/contrib/auto-render.min.js", None,
                           f"{d}/contrib/auto-render.min.js"),
    ]
    return InjectResult(injected, refs, True)
