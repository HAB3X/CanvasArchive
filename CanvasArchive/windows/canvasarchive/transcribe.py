"""Captions for lectures that have none, made on this computer by whisper.cpp
(free, github.com/ggml-org/whisper.cpp) when it is installed with one of its
speech models; nothing is uploaded. ffmpeg turns the lecture's sound into the
16 kHz WAV whisper.cpp reads. The result is `<video stem>.<lang>.vtt`, like
captions Canvas provides, so the page plays it and its words are searchable.
The Mac app does the same with Apple's speech model (LectureTranscriber.swift).
"""

from __future__ import annotations

import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Optional

WHISPER_NAMES = ("whisper-cli", "whisper-cpp", "whisper")
TIMEOUT = 4 * 3600   # a long lecture on a slow computer


def find_whisper(which: Optional[Callable[[str], Optional[str]]] = None) -> Optional[str]:
    return next((p for p in map(which or shutil.which, WHISPER_NAMES) if p), None)


def tried_marker(video: Path) -> Path:
    return video.with_name(f".{video.name}.transcribed")


@dataclass
class Transcriber:
    whisper: str
    model: str
    ffmpeg: str
    language: str = "en"
    run: Callable = subprocess.run

    @classmethod
    def from_settings(cls, whisper: str, model: str, language: str = "en") -> Optional["Transcriber"]:
        """None unless all three pieces are there: whisper.cpp, a model file, ffmpeg."""
        whisper = whisper or find_whisper() or ""
        ffmpeg = shutil.which("ffmpeg") or ""
        if not (whisper and model and Path(model).is_file() and ffmpeg):
            return None
        return cls(whisper, model, ffmpeg, language or "en")

    def caption(self, video: Path) -> Optional[Path]:
        """Make `<stem>.<lang>.vtt` for a video with no captions, once. Returns it, or None."""
        if any(video.parent.glob(f"{glob_safe(video.stem)}.*.vtt")) or tried_marker(video).exists():
            return None
        made = None
        with tempfile.TemporaryDirectory() as tmp:
            wav, out = Path(tmp) / "audio.wav", Path(tmp) / "captions"
            try:
                self.run([self.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", str(video),
                          "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(wav)],
                         capture_output=True, timeout=TIMEOUT, check=True)
                self.run([self.whisper, "-m", self.model, "-f", str(wav), "-l", self.language,
                          "-ovtt", "-of", str(out)], capture_output=True, timeout=TIMEOUT, check=True)
            except (OSError, subprocess.SubprocessError):
                pass
            produced = out.with_suffix(".vtt")
            if produced.is_file() and "-->" in produced.read_text(encoding="utf-8", errors="replace"):
                made = video.with_name(f"{video.stem}.{self.language}.vtt")
                shutil.copyfile(produced, made)
        tried_marker(video).write_bytes(b"")
        return made


def glob_safe(name: str) -> str:
    return "".join(f"[{c}]" if c in "[]*?" else c for c in name)
