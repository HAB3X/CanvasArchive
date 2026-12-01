"""Filesystem helpers that differ between Windows and POSIX."""

from __future__ import annotations

import hashlib
import os
import time
from pathlib import Path


def long_path(path: str | os.PathLike[str], *, windows: bool | None = None) -> str:
    """Return a path usable beyond Windows' 260-character MAX_PATH.

    Windows needs the `\\\\?\\` prefix (UNC paths become `\\\\?\\UNC\\...`).
    Elsewhere the absolute path is returned unchanged. `windows` is overridable
    so the logic is testable on any OS.
    """
    is_windows = (os.name == "nt") if windows is None else windows
    p = str(path)
    if not is_windows:
        return os.path.abspath(p)
    p = os.path.abspath(p) if os.name == "nt" else p
    if p.startswith("\\\\?\\"):
        return p
    if p.startswith("\\\\"):
        return "\\\\?\\UNC\\" + p[2:]
    return "\\\\?\\" + p


def replace_with_retry(src: str | os.PathLike[str], dst: str | os.PathLike[str],
                       attempts: int = 6, delay: float = 0.1,
                       sleeper=time.sleep) -> None:
    """os.replace that tolerates a brief sharing violation.

    On Windows an antivirus scanner or the search indexer often holds a freshly
    written file open for a moment, so the rename fails with PermissionError.
    Retrying with a short back-off makes that invisible instead of a failure.
    """
    for i in range(attempts):
        try:
            os.replace(src, dst)
            return
        except PermissionError:
            if i == attempts - 1:
                raise
            sleeper(delay * (2 ** i))


def atomic_write_bytes(dest: Path, data: bytes) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(dest.name + ".part")
    tmp.write_bytes(data)
    replace_with_retry(tmp, dest)


def file_sha256(path: str | os.PathLike[str]) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()
