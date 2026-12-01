"""Large downloads that continue where they stopped.

A lecture video is hundreds of megabytes over home or campus Wi-Fi. When the
connection drops, the bytes already saved stay in `.<name>.part`, next to a
`.<name>.part.etag` holding the server's version tag (ETag). The next attempt,
even with a freshly signed URL, asks only for the rest (`Range`), and only if
the file is unchanged (`If-Range`); a changed file is sent whole and replaces
the partial. Without a version tag nothing is resumed, because there would be
no way to tell an unchanged file from a re-uploaded one.
"""

from __future__ import annotations

import re
from pathlib import Path

import httpx

from .fsutil import replace_with_retry

_CONTENT_RANGE_START = re.compile(r"bytes\s+(\d+)-")


def partial_path(dest: Path) -> Path:
    return dest.with_name("." + dest.name + ".part")


def _etag_path(dest: Path) -> Path:
    return dest.with_name("." + dest.name + ".part.etag")


def partial_size(dest: Path) -> int:
    part = partial_path(dest)
    return part.stat().st_size if part.is_file() else 0


def download(http: httpx.Client, url: str, dest: Path) -> int:
    """Stream `url` to `dest`, continuing a partial download when the server
    allows it. Returns the file's size. A failure leaves the partial for next time."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    part, tag_file = partial_path(dest), _etag_path(dest)
    have = partial_size(dest)
    known_tag = tag_file.read_text(encoding="utf-8").strip() if tag_file.is_file() else ""
    headers = {}
    if have and known_tag:
        headers = {"Range": f"bytes={have}-", "If-Range": known_tag}

    with http.stream("GET", url, headers=headers) as resp:
        if resp.status_code == 206 and _range_start(resp) == have:
            mode = "ab"
        elif resp.status_code // 100 == 2:
            mode = "wb"          # a whole file: new, changed since, or the server ignored Range
        else:
            raise httpx.HTTPStatusError(f"HTTP {resp.status_code}", request=resp.request, response=resp)
        tag = resp.headers.get("etag", "").strip()
        if mode == "wb":
            if tag:
                tag_file.write_text(tag, encoding="utf-8")
            else:
                tag_file.unlink(missing_ok=True)
        with part.open(mode) as fh:
            for piece in resp.iter_bytes():   # as it arrives, so a drop loses nothing written
                fh.write(piece)

    size = part.stat().st_size
    replace_with_retry(part, dest)
    tag_file.unlink(missing_ok=True)
    return size


def _range_start(resp: httpx.Response) -> int | None:
    m = _CONTENT_RANGE_START.match(resp.headers.get("content-range", ""))
    return int(m.group(1)) if m else None


def unresumable_partials(root: Path) -> list[Path]:
    """Leftover `.part` files that can't be continued (no version tag beside
    them), which a sync clears; resumable ones are kept for next time."""
    return sorted(p for p in root.rglob("*.part")
                  if not p.with_name(p.name + ".etag").is_file())
