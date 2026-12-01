"""Zip files teachers upload, unpacked beside them so their contents can be
opened (and searched) without unzipping by hand.

`Pack.zip` becomes `Pack (unzipped)/`. Entries that would land outside that
folder (`../`, absolute paths) are skipped, and so is a zip that would unpack
to more than MAX_BYTES or MAX_FILES (a "zip bomb"). The folder remembers which
version of the zip it came from, so it is redone only when the zip changes.
"""

from __future__ import annotations

import logging
import shutil
import zipfile
from pathlib import Path, PurePosixPath

log = logging.getLogger("canvasarchive")

MAX_BYTES = 2_000_000_000
MAX_FILES = 10_000
_SOURCE_NOTE = ".canvasarchive-source"


def unzipped_folder(zip_path: Path) -> Path:
    return zip_path.with_name(f"{zip_path.stem} (unzipped)")


def unpack(zip_path: Path, version: str) -> Path | None:
    """Unpack `zip_path` beside itself unless this `version` (its SHA-256) is
    already unpacked. Returns the folder, or None when the zip was refused or
    unreadable (logged: the zip itself is still saved)."""
    folder = unzipped_folder(zip_path)
    note = folder / _SOURCE_NOTE
    if note.is_file() and note.read_text(encoding="utf-8").strip() == version:
        return folder
    try:
        with zipfile.ZipFile(zip_path) as z:
            entries = [i for i in z.infolist() if not i.is_dir()]
            if len(entries) > MAX_FILES or sum(i.file_size for i in entries) > MAX_BYTES:
                log.info("not unpacking %s: too large once unpacked", zip_path.name)
                return None
            if folder.exists():
                shutil.rmtree(folder)
            folder.mkdir(parents=True)
            for info in entries:
                target = _safe_target(folder, info.filename)
                if target is None:
                    log.info("skipped %r in %s: outside the folder", info.filename, zip_path.name)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                with z.open(info) as src, open(target, "wb") as dst:
                    shutil.copyfileobj(src, dst, 1 << 20)
    except (zipfile.BadZipFile, OSError, RuntimeError, NotImplementedError) as e:
        log.info("couldn't unpack %s (%s)", zip_path.name, type(e).__name__)
        return None
    note.write_text(version, encoding="utf-8")
    return folder


def _safe_target(folder: Path, name: str) -> Path | None:
    path = PurePosixPath(name.replace("\\", "/"))
    if path.is_absolute() or ".." in path.parts or not path.parts or ":" in path.parts[0]:
        return None
    return folder.joinpath(*path.parts)
