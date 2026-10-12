"""Filesystem helpers that differ between Windows and POSIX."""

from __future__ import annotations

import os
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


def atomic_write_bytes(dest: Path, data: bytes) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(dest.name + ".part")
    tmp.write_bytes(data)
    os.replace(tmp, dest)
