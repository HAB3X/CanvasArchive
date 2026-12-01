"""Build the CanvasArchive app for Windows or Linux with PyInstaller.

    pip install -e ".[app]" pyinstaller pillow
    python packaging/build.py            # Windows -> dist/CanvasArchive.exe (one file, no console)
                                         # Linux   -> dist/CanvasArchive/ (a folder; linux/make-appimage.sh wraps it)

The KaTeX/MathJax payload is copied from the Swift project's Resources/vendor
(or $CANVASARCHIVE_VENDOR) so offline maths works in the built app; a build
without it fails rather than shipping an app that can't show maths.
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
ICON_PNG = ROOT.parent / "Resources" / "AppIcon" / "AppIcon-1024.png"
BUILD_ICONS = ROOT / "build" / "icons"


def find_vendor() -> Path:
    env = os.environ.get("CANVASARCHIVE_VENDOR")
    candidates = [Path(env)] if env else []
    candidates.append(ROOT.parent / "Sources" / "CanvasArchiveCore" / "Resources" / "vendor")
    found = next((c for c in candidates if (c / "katex").is_dir()), None)
    if found is None:
        raise SystemExit("error: no KaTeX/MathJax payload found (looked in: "
                         + ", ".join(map(str, candidates)) + ")")
    return found


def make_icons() -> dict[str, Path]:
    """app.ico (Windows) and app.png (Linux) from the Mac app's icon."""
    from PIL import Image
    BUILD_ICONS.mkdir(parents=True, exist_ok=True)
    image = Image.open(ICON_PNG).convert("RGBA")
    ico, png = BUILD_ICONS / "app.ico", BUILD_ICONS / "app.png"
    image.save(ico, sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
    image.resize((256, 256), Image.LANCZOS).save(png)
    return {"ico": ico, "png": png}


def main() -> int:
    vendor = find_vendor()
    target = PKG / "vendor"
    if target.exists():
        shutil.rmtree(target)
    shutil.copytree(vendor, target, ignore=shutil.ignore_patterns("fetch-vendor.sh"))
    shutil.copy2(ROOT / "docs" / "GUIDE.md", PKG / "static" / "GUIDE.md")
    icons = make_icons()
    # The release version (CI sets it from the tag) for the app's update check.
    version = os.environ.get("CANVASARCHIVE_VERSION", "dev")
    (PKG / "_release.py").write_text(f'VERSION = "{version}"\n', encoding="utf-8")

    sep = ";" if os.name == "nt" else ":"
    windows = sys.platform == "win32"
    cmd = [sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--name", "CanvasArchive",
           "--windowed",
           "--onefile" if windows else "--onedir",
           "--icon", str(icons["ico"] if windows else icons["png"]),
           "--collect-submodules", "keyring.backends",
           *(["--collect-submodules", "pystray"] if windows else []),
           "--add-data", f"{PKG / 'static'}{sep}canvasarchive/static",
           "--add-data", f"{PKG / 'vendor'}{sep}canvasarchive/vendor",
           "--paths", str(ROOT), str(HERE / "launcher.py")]
    return subprocess.call(cmd, cwd=ROOT)


if __name__ == "__main__":
    raise SystemExit(main())
