"""Per-user configuration and the service wiring shared by the CLI and web UI."""

from __future__ import annotations

import json
import os
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Optional

from . import credentials
from .client import CanvasClient
from .engine import SyncEngine, find_vendor_dir
from .layout import ArchiveLayout
from .pipeline import AssetPipeline, MediaPreferences
from .references import ImageStrategy
from .search import SearchIndex
from .store import Store
from .video import DisabledVideoLocalizer, YtDlpLocalizer, find_ytdlp


def config_dir() -> Path:
    if os.name == "nt":
        base = Path(os.environ.get("APPDATA") or Path.home() / "AppData" / "Roaming")
    elif sys.platform == "darwin":
        base = Path.home() / "Library" / "Application Support"
    else:
        base = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return base / "CanvasArchive"


def default_archive_dir() -> Path:
    docs = Path.home() / "Documents"
    return (docs if docs.is_dir() else Path.home()) / "CanvasArchive"


@dataclass
class Settings:
    archive_dir: str = ""
    download_youtube: bool = False
    studio: str = "downloadWhenPermitted"
    images: str = "localizeAll"
    max_video_height: int = 720
    lecture_audio: bool = False   # also save each Studio lecture's audio-only copy
    max_file_mb: int = 0          # skip course files bigger than this (0: no limit)
    office_pdf_copies: bool = False  # PDF copies of slides and Word files (office_pdf.py; needs LibreOffice)
    markdown_copies: bool = False # also save pages as Markdown (markdown/ in each course)
    course_groups: dict = field(default_factory=dict)   # {course id: group name} the student chose
    ytdlp_path: str = ""
    # Captions for lectures without them (transcribe.py): whisper.cpp, its model file, the language.
    transcribe_lectures: bool = False
    whisper_path: str = ""
    whisper_model: str = ""
    whisper_language: str = "en"
    excluded_courses: list = field(default_factory=list)   # Canvas course ids left out of "sync all"
    # {course id: {"order": [module keys], "names": {module key: name}}}: the
    # student's own module order and names; a sync never changes them.
    module_arrangements: dict = field(default_factory=dict)
    sync_setups: dict = field(default_factory=dict)     # {name: SETUP_FIELDS values}, see web.App.setups
    paused_courses: list = field(default_factory=list)  # course ids a Pause stopped, for Resume
    course_viewed: dict = field(default_factory=dict)  # {course id: ISO time the student last opened it}
    daily_sync_at: str = ""    # "HH:MM" when the system syncs every day (schedule.py); "" for never
    setup_done: bool = False   # the guided setup was finished (address, sign-in, folder)
    # The 120-day access token the app made for itself (signin.request_long_sign_in):
    # its Canvas id, to remove it on Sign out, and when it runs out. Not secret.
    long_sign_in_id: Optional[int] = None
    long_sign_in_expires: str = ""

    def media(self) -> MediaPreferences:
        return MediaPreferences(
            youtube="downloadAndLocalize" if self.download_youtube else "embedLinkOnly",
            max_video_height=self.max_video_height, canvas_studio=self.studio,
            lecture_audio=self.lecture_audio, max_file_bytes=max(0, int(self.max_file_mb)) * 1_000_000,
            images=_image_strategy(self.images))


def _image_strategy(value: str) -> ImageStrategy:
    try:
        return ImageStrategy(value)
    except ValueError:
        return ImageStrategy.LOCALIZE_ALL


def settings_path() -> Path:
    return config_dir() / "config.json"


def load_settings(path: Optional[Path] = None) -> Settings:
    path = path or settings_path()
    s = Settings()
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        for k, v in data.items():
            if hasattr(s, k):
                setattr(s, k, v)
    except (OSError, ValueError):
        pass
    if not s.archive_dir:
        s.archive_dir = str(default_archive_dir())
    return s


def save_settings(s: Settings, path: Optional[Path] = None) -> None:
    path = path or settings_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(s.__dict__, indent=2), encoding="utf-8")


@dataclass
class Services:
    client: CanvasClient
    layout: ArchiveLayout
    store: Store
    index: SearchIndex
    engine: SyncEngine
    settings: Settings

    def close(self) -> None:
        self.client.close()
        self.index.close()
        self.store.close()


def open_archive(settings: Settings) -> tuple[ArchiveLayout, Store, SearchIndex]:
    layout = ArchiveLayout(Path(settings.archive_dir).expanduser())
    layout.ensure_directories()
    return layout, Store(layout.metadata_store), SearchIndex(layout.search_index)


def build_services(settings: Settings, progress: Optional[Callable] = None,
                   base_url: Optional[str] = None, token: Optional[str] = None) -> Services:
    """Wire the engine from stored credentials (or explicit ones, for tests)."""
    if base_url is None or token is None:
        base_url, token = credentials.load()
    layout, store, index = open_archive(settings)
    client = CanvasClient(base_url, lambda: token)
    helper = settings.ytdlp_path or find_ytdlp()
    video = YtDlpLocalizer(helper) if (settings.download_youtube and helper) else DisabledVideoLocalizer()
    pipeline = AssetPipeline(client, layout, video)
    if settings.transcribe_lectures:
        from .transcribe import Transcriber
        pipeline.transcriber = Transcriber.from_settings(settings.whisper_path, settings.whisper_model,
                                                         settings.whisper_language)
    engine = SyncEngine(client, pipeline, layout, store, index, settings.media(),
                        progress=progress, vendor_source=find_vendor_dir())
    return Services(client, layout, store, index, engine, settings)
