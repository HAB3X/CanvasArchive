"""Build a single-file CanvasArchive executable with PyInstaller.

    pip install pyinstaller
    python packaging/build.py            # -> dist/CanvasArchive[.exe]

Runs the same on Windows, Linux and macOS. The KaTeX/MathJax payload is copied
from the Swift project's Resources/vendor (or $CANVASARCHIVE_VENDOR) into the
package first so offline maths works in the frozen app.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
PKG = ROOT / "canvasarchive"


def find_vendor() -> Path | None:
    env = os.environ.get("CANVASARCHIVE_VENDOR")
    candidates = [Path(env)] if env else []
    candidates.append(ROOT.parent / "Sources" / "CanvasArchiveCore" / "Resources" / "vendor")
    return next((c for c in candidates if (c / "katex").is_dir()), None)


def main() -> int:
    vendor = find_vendor()
    target = PKG / "vendor"
    if vendor:
        if target.exists():
            shutil.rmtree(target)
        shutil.copytree(vendor, target, ignore=shutil.ignore_patterns("fetch-vendor.sh"))
        print(f"vendored maths assets from {vendor}")
    else:
        print("warning: no vendor payload found; maths will not render offline", file=sys.stderr)

    sep = ";" if os.name == "nt" else ":"
    cmd = [sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--onefile",
           "--name", "CanvasArchive", "--hidden-import", "keyring.backends.Windows",
           "--hidden-import", "keyring.backends.macOS", "--hidden-import", "keyring.backends.SecretService",
           "--collect-submodules", "keyring.backends",
           "--add-data", f"{PKG / 'static'}{sep}canvasarchive/static"]
    if (PKG / "vendor").is_dir():
        cmd += ["--add-data", f"{PKG / 'vendor'}{sep}canvasarchive/vendor"]
    guide = ROOT / "docs" / "GUIDE.md"
    if guide.is_file():
        shutil.copy2(guide, PKG / "static" / "GUIDE.md")
        print("bundled the user guide")
    cmd += ["--paths", str(ROOT), str(HERE / "launcher.py")]
    return subprocess.call(cmd, cwd=ROOT)


if __name__ == "__main__":
    raise SystemExit(main())
