"""PDF copies of slides and Word files, so they open on any computer without
Office. Made by LibreOffice when it is installed (free, libreoffice.org);
without it nothing happens. The copy sits beside the original as
`<name>.<ext>.pdf` ("Week 1.pptx.pdf"), so it never replaces a PDF the
teacher uploaded, and is remade when the original changes.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable, Optional

OFFICE_EXTENSIONS = {".ppt", ".pptx", ".pps", ".ppsx", ".doc", ".docx", ".odt", ".odp", ".rtf"}
TIMEOUT = 180


def find_soffice(which: Callable[[str], Optional[str]] = shutil.which,
                 exists: Callable[[str], bool] = os.path.exists, platform: str = sys.platform) -> Optional[str]:
    for name in ("soffice", "libreoffice"):
        found = which(name)
        if found:
            return found
    if platform == "win32":
        places = [os.path.join(os.environ.get(v, d), "LibreOffice", "program", "soffice.exe")
                  for v, d in (("ProgramFiles", r"C:\Program Files"), ("ProgramFiles(x86)", r"C:\Program Files (x86)"))]
    elif platform == "darwin":
        places = ["/Applications/LibreOffice.app/Contents/MacOS/soffice"]
    else:
        places = ["/usr/bin/soffice", "/usr/lib/libreoffice/program/soffice", "/opt/libreoffice/program/soffice"]
    return next((p for p in places if exists(p)), None)


def pdf_copy_path(original: Path) -> Path:
    return original.with_name(original.name + ".pdf")


def needs_copy(original: Path) -> bool:
    copy = pdf_copy_path(original)
    return not copy.exists() or copy.stat().st_mtime < original.stat().st_mtime


def office_files(courses_root: Path) -> list[Path]:
    """Slides and Word files in every course's files folder."""
    if not courses_root.is_dir():
        return []
    return sorted(p for p in courses_root.glob("*/files/**/*")
                  if p.is_file() and p.suffix.lower() in OFFICE_EXTENSIONS and not p.name.startswith("."))


def make_copies(courses_root: Path, soffice: str, run=subprocess.run,
                log: Callable[[str], None] = lambda line: None) -> int:
    """Make the missing or stale PDF copies; returns how many were made. A file
    LibreOffice can't convert is logged and skipped."""
    made = 0
    for original in office_files(courses_root):
        if not needs_copy(original):
            continue
        with tempfile.TemporaryDirectory() as out:
            try:
                run([soffice, "--headless", "--norestore", "--convert-to", "pdf", "--outdir", out, str(original)],
                    capture_output=True, timeout=TIMEOUT, check=False,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            except (OSError, subprocess.SubprocessError) as e:
                log(f"PDF copy of {original.name} not made: {type(e).__name__}")
                continue
            produced = Path(out) / (original.stem + ".pdf")
            if not produced.is_file():
                log(f"PDF copy of {original.name} not made")
                continue
            shutil.move(str(produced), pdf_copy_path(original))
            made += 1
    return made
