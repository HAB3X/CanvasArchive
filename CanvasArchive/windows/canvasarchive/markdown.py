"""Canvas pages as plain Markdown text, for reading in any editor or notes app.

A small converter for the HTML Canvas pages are made of: headings, paragraphs,
line breaks, bold and italics, links, images, lists, quotes, code and simple
tables. Anything else keeps its text. Scripts and styles are dropped.
"""

from __future__ import annotations

import re
from html.parser import HTMLParser

_SKIP = {"script", "style", "head", "title", "noscript", "nav"}
_BLOCK = {"p", "div", "section", "article", "header", "footer", "figure", "figcaption", "details", "summary"}


class _Converter(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.out: list[str] = []
        self.skip = 0
        self.lists: list[list] = []      # [kind, counter]
        self.link: list[str] = []
        self.pre = 0
        self.row: list[str] | None = None
        self.cell: list[str] | None = None
        self.table_rows = 0

    def _write(self, text: str) -> None:
        (self.cell if self.cell is not None else self.out).append(text)

    def _block(self) -> None:
        self._write("\n\n")

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag in _SKIP:
            self.skip += 1
        elif self.skip:
            return
        elif tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
            self._block(); self._write("#" * int(tag[1]) + " ")
        elif tag in _BLOCK:
            self._block()
        elif tag == "br":
            self._write("  \n")
        elif tag in ("strong", "b"):
            self._write("**")
        elif tag in ("em", "i"):
            self._write("*")
        elif tag == "a":
            self.link.append(a.get("href") or "")
            self._write("[")
        elif tag == "img":
            self._write(f"![{a.get('alt') or ''}]({a.get('src') or ''})")
        elif tag in ("ul", "ol"):
            self.lists.append([tag, 0]); self._write("\n")
        elif tag == "li":
            depth = max(0, len(self.lists) - 1)
            kind = self.lists[-1] if self.lists else ["ul", 0]
            kind[1] += 1
            self._write("\n" + "  " * depth + ("- " if kind[0] == "ul" else f"{kind[1]}. "))
        elif tag == "blockquote":
            self._block(); self._write("> ")
        elif tag == "pre":
            self.pre += 1; self._block(); self._write("```\n")
        elif tag == "code" and not self.pre:
            self._write("`")
        elif tag == "hr":
            self._block(); self._write("---"); self._block()
        elif tag == "table":
            self._block(); self.table_rows = 0
        elif tag == "tr":
            self.row = []
        elif tag in ("td", "th"):
            self.cell = []

    def handle_endtag(self, tag):
        if tag in _SKIP:
            self.skip = max(0, self.skip - 1)
        elif self.skip:
            return
        elif tag in ("h1", "h2", "h3", "h4", "h5", "h6") or tag in _BLOCK or tag == "blockquote":
            self._block()
        elif tag in ("strong", "b"):
            self._write("**")
        elif tag in ("em", "i"):
            self._write("*")
        elif tag == "a":
            href = self.link.pop() if self.link else ""
            self._write(f"]({href})" if href else "]")
        elif tag in ("ul", "ol"):
            if self.lists:
                self.lists.pop()
            self._write("\n")
        elif tag == "pre":
            self.pre = max(0, self.pre - 1); self._write("\n```"); self._block()
        elif tag == "code" and not self.pre:
            self._write("`")
        elif tag in ("td", "th") and self.cell is not None and self.row is not None:
            self.row.append(" ".join("".join(self.cell).split()).replace("|", "\\|"))
            self.cell = None
        elif tag == "tr" and self.row is not None:
            self.out.append("| " + " | ".join(self.row) + " |\n")
            if self.table_rows == 0:
                self.out.append("|" + "---|" * len(self.row) + "\n")
            self.table_rows += 1
            self.row = None
        elif tag == "table":
            self._block()

    def handle_data(self, data):
        if self.skip:
            return
        self._write(data if self.pre else re.sub(r"\s+", " ", data))


def from_html(html: str, title: str = "") -> str:
    c = _Converter()
    c.feed(html)
    c.close()
    text = "".join(c.out)
    text = re.sub(r"[ \t]+\n", "\n", text)
    text = re.sub(r"\n{3,}", "\n\n", text).strip()
    return (f"# {title}\n\n{text}\n" if title else text + "\n")
