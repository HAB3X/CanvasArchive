"""The words inside downloaded documents, for search.

Lecture slides and readings hold most of a course, so search covers PDF, Word
(.docx) and PowerPoint (.pptx) files, not just Canvas pages. Word and
PowerPoint files are zip archives of XML, read here directly; PDFs need
`pypdf`. Scanned PDFs (pictures of pages, no text layer) give no text here;
the Mac app reads those with Apple's text recognition.

Extraction is cached by the file's SHA-256 (SearchIndex.cached_text), so a
sync only reads files that are new or changed.
"""

from __future__ import annotations

import logging
import re
import zipfile
from html import unescape
from pathlib import Path

log = logging.getLogger("canvasarchive")

# Enough for search to find a phrase anywhere in a long reading, without one
# file swamping the index or the offline search page.
MAX_CHARS = 200_000
EXTENSIONS = (".pdf", ".docx", ".pptx")

_WORD_TEXT = re.compile(r"<w:t(?:\s[^>]*)?>([^<]*)</w:t>")
_SLIDE_TEXT = re.compile(r"<a:t>([^<]*)</a:t>")
_SLIDE_NUMBER = re.compile(r"slide(\d+)\.xml$")


def can_read(path: Path) -> bool:
    return path.suffix.lower() in EXTENSIONS


def extract(path: Path) -> str:
    """The document's words, or "" when there are none to find (a scanned PDF,
    a damaged file). A damaged file is logged, never raised: search is a bonus."""
    try:
        suffix = path.suffix.lower()
        if suffix == ".docx":
            text = _docx(path)
        elif suffix == ".pptx":
            text = _pptx(path)
        elif suffix == ".pdf":
            text = _pdf(path)
        else:
            return ""
    except Exception as e:   # noqa: BLE001  any damaged or unusual file: no text, logged
        log.info("no searchable text from %s (%s)", path.name, type(e).__name__)
        return ""
    return _tidy(text)[:MAX_CHARS]


def _docx(path: Path) -> str:
    with zipfile.ZipFile(path) as z:
        xml = z.read("word/document.xml").decode("utf-8", "replace")
    paragraphs = ("".join(_WORD_TEXT.findall(p)) for p in xml.split("</w:p>"))
    return "\n".join(unescape(p) for p in paragraphs if p)


def _pptx(path: Path) -> str:
    with zipfile.ZipFile(path) as z:
        slides = sorted((n for n in z.namelist() if n.startswith("ppt/slides/slide") and n.endswith(".xml")),
                        key=lambda n: int(_SLIDE_NUMBER.search(n).group(1)))
        return "\n\n".join(" ".join(unescape(t) for t in _SLIDE_TEXT.findall(z.read(n).decode("utf-8", "replace")))
                           for n in slides)


def _pdf(path: Path) -> str:
    from pypdf import PdfReader   # imported here: only PDFs need it
    reader = PdfReader(str(path))
    parts, size = [], 0
    for page in reader.pages:
        text = page.extract_text() or ""
        parts.append(text)
        size += len(text)
        if size >= MAX_CHARS:
            break
    return "\n".join(parts)


def _tidy(text: str) -> str:
    text = re.sub(r"[ \t ]+", " ", text)
    return re.sub(r"\n\s*\n+", "\n\n", text).strip()
