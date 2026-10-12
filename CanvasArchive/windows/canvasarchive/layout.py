"""On-disk archive scheme — port of Storage/ArchiveLayout.swift.

    <root>/
      archive.sqlite  search.sqlite  index.html
      vendor/  assets/
      courses/<COURSECODE>-<canvasID>/
        course.html
        syllabus/ pages/ assignments/ announcements/ discussions/
        files/<canvas folder path>/<file>
        media/  media/shortcuts/
"""

from __future__ import annotations

import hashlib
import os
import shutil
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

from .fsutil import long_path
from .sanitize import sanitize_component

SECTIONS = ("syllabus", "pages", "assignments", "announcements", "discussions", "quizzes")


class VendorPayloadMissing(Exception):
    pass


@dataclass(frozen=True)
class ArchiveLayout:
    root: Path

    def __post_init__(self) -> None:
        root = Path(self.root).resolve()
        if os.name == "nt":
            # \\?\ prefix: a deeply nested archive passes Windows' 260-char MAX_PATH
            root = Path(long_path(root))
        object.__setattr__(self, "root", root)

    # top-level
    @property
    def metadata_store(self) -> Path:
        return self.root / "archive.sqlite"

    @property
    def search_index(self) -> Path:
        return self.root / "search.sqlite"

    @property
    def vendor_dir(self) -> Path:
        return self.root / "vendor"

    @property
    def courses_root(self) -> Path:
        return self.root / "courses"

    @property
    def shared_assets_dir(self) -> Path:
        return self.root / "assets"

    @property
    def index_html(self) -> Path:
        return self.root / "index.html"

    # per course
    def course_dir(self, course_code: str, canvas_id: int) -> Path:
        code = sanitize_component(course_code)
        # the `-<id>` suffix is unconditional: it is the uniqueness guarantee
        return self.courses_root / sanitize_component(f"{code}-{canvas_id}")

    @staticmethod
    def files_dir(course_dir: Path) -> Path:
        return course_dir / "files"

    @staticmethod
    def pages_dir(course_dir: Path) -> Path:
        return course_dir / "pages"

    @staticmethod
    def media_dir(course_dir: Path) -> Path:
        return course_dir / "media"

    @classmethod
    def media_shortcuts_dir(cls, course_dir: Path) -> Path:
        return cls.media_dir(course_dir) / "shortcuts"

    @staticmethod
    def html_dir(course_dir: Path, section: str) -> Path:
        if section not in SECTIONS:
            raise ValueError(f"unknown section {section!r}")
        return course_dir / section

    @staticmethod
    def course_html(course_dir: Path) -> Path:
        return course_dir / "course.html"

    @classmethod
    def html_file(cls, course_dir: Path, section: str, slug_or_id: str) -> Path:
        name = sanitize_component(slug_or_id)
        if not name.lower().endswith(".html"):
            name += ".html"
        return cls.html_dir(course_dir, section) / name

    # relative paths
    def relative_path(self, path: Path) -> str:
        """Archive-root-relative POSIX path; raises if `path` is outside the root."""
        p = Path(path).resolve()
        try:
            rel = p.relative_to(self.root)
        except ValueError:
            raise ValueError(f"{p} is not contained in archive root {self.root}") from None
        return "" if str(rel) == "." else PurePosixPath(*rel.parts).as_posix()

    def depth_from_root(self, path: Path) -> int:
        rel = self.relative_path(path)
        return 0 if not rel else max(0, len(rel.split("/")) - 1)

    def root_prefix(self, path: Path) -> str:
        return "../" * self.depth_from_root(path)

    # skeleton
    def ensure_directories(self) -> None:
        for d in (self.root, self.courses_root, self.shared_assets_dir, self.vendor_dir):
            d.mkdir(parents=True, exist_ok=True)

    def ensure_course_directories(self, course_code: str, canvas_id: int) -> Path:
        d = self.course_dir(course_code, canvas_id)
        for sub in (
            d, self.files_dir(d), self.pages_dir(d), self.media_dir(d),
            self.media_shortcuts_dir(d), *(self.html_dir(d, s) for s in SECTIONS),
        ):
            sub.mkdir(parents=True, exist_ok=True)
        return d

    def ensure_course_directories_at(self, d: Path) -> Path:
        for sub in (
            d, self.files_dir(d), self.pages_dir(d), self.media_dir(d),
            self.media_shortcuts_dir(d), *(self.html_dir(d, s) for s in SECTIONS),
        ):
            sub.mkdir(parents=True, exist_ok=True)
        return d

    # vendor payload
    def install_vendor_assets(self, source: Path) -> None:
        """Copy the bundled vendor/ payload once; a digest of VENDOR.md is the marker."""
        source = Path(source)
        if not source.is_dir():
            raise VendorPayloadMissing(str(source))
        manifest = source / "VENDOR.md"
        version = (
            hashlib.sha256(manifest.read_bytes()).hexdigest() if manifest.is_file() else "unversioned"
        )
        marker = self.vendor_dir / ".vendor-version"
        if marker.is_file() and marker.read_text(encoding="utf-8") == version:
            return
        self.vendor_dir.mkdir(parents=True, exist_ok=True)
        for entry in source.iterdir():
            if entry.name.startswith("."):
                continue
            dest = self.vendor_dir / entry.name
            if dest.is_dir():
                shutil.rmtree(dest)
            elif dest.exists():
                dest.unlink()
            if entry.is_dir():
                shutil.copytree(entry, dest)
            else:
                shutil.copy2(entry, dest)
        marker.write_text(version, encoding="utf-8")
