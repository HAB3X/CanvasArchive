"""Video localisation via yt-dlp — port of Assets/VideoLocalizer.swift."""

from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import Optional, Protocol

from .client import Download


class VideoUnavailable(Exception):
    pass


class VideoLocalizer(Protocol):
    def localize(self, source_url: str, dest: Path, max_height: int) -> Download: ...


class DisabledVideoLocalizer:
    def localize(self, source_url: str, dest: Path, max_height: int) -> Download:
        raise VideoUnavailable("video localization disabled")


def find_ytdlp() -> Optional[str]:
    return shutil.which("yt-dlp") or shutil.which("yt-dlp.exe")


class YtDlpLocalizer:
    def __init__(self, helper_path: Optional[str] = None, timeout: float = 1800) -> None:
        self.helper_path = helper_path or find_ytdlp()
        self.timeout = timeout

    def localize(self, source_url: str, dest: Path, max_height: int) -> Download:
        helper = self.helper_path
        if not helper or not os.access(helper, os.X_OK):
            raise VideoUnavailable(f"yt-dlp not executable at {helper!r}")
        h = max(1, max_height)
        fmt = f"bv*[height<=?{h}]+ba/b[height<=?{h}]/b"
        with tempfile.TemporaryDirectory(prefix="cav-video-") as work:
            out_template = str(Path(work) / "out.%(ext)s")
            args = [helper, source_url, "-f", fmt, "--no-playlist", "--newline", "--no-part",
                    "--restrict-filenames", "--merge-output-format", "mp4", "-o", out_template]
            try:
                proc = subprocess.run(args, cwd=work, capture_output=True, timeout=self.timeout)
            except subprocess.TimeoutExpired as e:
                raise VideoUnavailable(f"yt-dlp timed out for {source_url}") from e
            if proc.returncode != 0:
                raise VideoUnavailable(f"yt-dlp exited {proc.returncode} for {source_url}")
            produced = [p for p in Path(work).iterdir() if p.name.startswith("out.")]
            if not produced:
                raise VideoUnavailable(f"yt-dlp produced no file for {source_url}")
            src = max(produced, key=lambda p: p.stat().st_size)
            if src.stat().st_size == 0:
                raise VideoUnavailable(f"yt-dlp produced an empty file for {source_url}")
            dest.parent.mkdir(parents=True, exist_ok=True)
            if dest.exists():
                dest.unlink()
            shutil.move(str(src), dest)
        digest = hashlib.sha256()
        with open(dest, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                digest.update(chunk)
        return Download(dest, dest.stat().st_size, digest.hexdigest(), None)
