"""`canvasarchive doctor` — find out why it is not working, in plain words."""

from __future__ import annotations

import os
import platform
import shutil
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Optional

from . import credentials
from .client import COOKIE_PREFIX, CanvasClient, CanvasError, NotFoundError, SignedOutError, UnauthorizedError
from .config import Settings
from .engine import find_vendor_dir
from .video import find_ytdlp


@dataclass
class Check:
    name: str
    status: str          # "ok" | "warn" | "fail"
    detail: str = ""
    fix: str = ""


def _windows_long_paths() -> Optional[bool]:
    if os.name != "nt":
        return None
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE,
                            r"SYSTEM\CurrentControlSet\Control\FileSystem") as k:
            return bool(winreg.QueryValueEx(k, "LongPathsEnabled")[0])
    except OSError:
        return None


def run_checks(settings: Settings,
               client_factory: Optional[Callable[[str, str], CanvasClient]] = None) -> list[Check]:
    out: list[Check] = []
    out.append(Check("Python", "ok", f"{platform.python_version()} on {platform.system()} "
                                      f"{platform.release()}"))

    # credential store
    try:
        import keyring
        backend = type(keyring.get_keyring()).__name__
        bad = backend in ("FailKeyring", "NullKeyring")
        out.append(Check("Credential store", "warn" if bad else "ok", backend,
                         "Set CANVAS_BASE_URL and CANVAS_TOKEN instead, or install a keyring "
                         "service (GNOME Keyring / KWallet)." if bad else ""))
    except Exception as e:   # noqa: BLE001
        out.append(Check("Credential store", "warn", str(e)))

    # credentials
    base = token = None
    try:
        base, token = credentials.load()
        out.append(Check("Canvas URL and token", "ok", base))
    except credentials.CredentialsUnavailable as e:
        out.append(Check("Canvas URL and token", "fail", str(e), "Run: canvasarchive login"))

    # reachability + token validity
    if base and token:
        try:
            client = (client_factory or (lambda b, t: CanvasClient(b, lambda: t)))(base, token)
            client.max_retries = 1          # a diagnosis must be quick, not patient
            client.limiter.config.max_backoff = 2
            with client as c:
                me = c.get_json("users/self")
            name = me.get("name") if isinstance(me, dict) else None
            out.append(Check("Canvas accepts your token", "ok", f"signed in as {name or 'you'}"))
        except (SignedOutError, UnauthorizedError):
            if token.startswith(COOKIE_PREFIX):
                out.append(Check("Canvas accepts your token", "fail",
                                 "Canvas rejected your browser sign-in (it has expired).",
                                 "Sign in to Canvas in your browser, copy canvas_session and "
                                 "_csrf_token again, then run: canvasarchive login --cookies"))
            else:
                out.append(Check("Canvas accepts your token", "fail",
                                 "Canvas rejected the token (expired or revoked).",
                                 "Make a new one under Account → Settings → New Access Token, "
                                 "then run: canvasarchive login"))
        except NotFoundError:
            out.append(Check("Canvas accepts your token", "fail",
                             "That address does not look like a Canvas site.",
                             "Check the URL (it should be your school's Canvas address)."))
        except (CanvasError, Exception) as e:   # noqa: BLE001
            out.append(Check("Canvas accepts your token", "fail", f"Could not reach Canvas: {e}",
                             "Check your internet connection / VPN and the URL."))

    # archive folder
    d = Path(settings.archive_dir).expanduser()
    try:
        probe = d if d.exists() else d.parent
        free = shutil.disk_usage(probe).free
        writable = os.access(probe, os.W_OK)
        gb = free / 1e9
        status = "ok" if writable and gb >= 2 else ("warn" if writable else "fail")
        out.append(Check("Archive folder", status, f"{d}  ({gb:.1f} GB free)",
                         "" if status == "ok" else
                         "Pick a folder you can write to with several GB free."))
    except OSError as e:
        out.append(Check("Archive folder", "fail", str(e)))

    # windows long paths
    lp = _windows_long_paths()
    if lp is not None:
        out.append(Check("Windows long paths", "ok" if lp else "warn",
                         "enabled" if lp else "disabled",
                         "" if lp else "Deeply nested course folders can exceed 260 characters. "
                                       "CanvasArchive works around this itself; enabling "
                                       "'LongPathsEnabled' in Windows also helps other programs."))

    # optional tools
    vendor = find_vendor_dir()
    out.append(Check("Maths rendering files", "ok" if vendor else "warn",
                     str(vendor) if vendor else "not found",
                     "" if vendor else "Equations will show as plain LaTeX. Reinstall from a "
                                       "full release."))
    yt = find_ytdlp()
    out.append(Check("yt-dlp (YouTube / lecture video)", "ok" if yt else "warn",
                     yt or "not installed",
                     "" if yt else "Only needed to download YouTube/Panopto videos: "
                                   "install yt-dlp and put it on your PATH."))
    return out


def format_checks(checks: list[Check]) -> str:
    icon = {"ok": "✔", "warn": "!", "fail": "✘"}
    lines = []
    for c in checks:
        lines.append(f"{icon[c.status]} {c.name}: {c.detail}")
        if c.fix and c.status != "ok":
            lines.append(f"    → {c.fix}")
    return "\n".join(lines)
