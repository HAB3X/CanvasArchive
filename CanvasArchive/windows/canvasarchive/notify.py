"""A system notification after a scheduled sync: what's new, or why it stopped.

Windows shows a toast (through PowerShell, which every Windows 10/11 has),
Linux uses notify-send, the Mac osascript. A notification that can't be shown
is skipped: it never stops a sync. The title and text reach PowerShell as
environment variables, never as part of the script.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from typing import Optional

_TOAST = (
    "[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] > $null;"
    "$t = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent("
    "[Windows.UI.Notifications.ToastTemplateType]::ToastText02);"
    "$x = $t.GetElementsByTagName('text');"
    "$x.Item(0).AppendChild($t.CreateTextNode($env:CANVASARCHIVE_TITLE)) > $null;"
    "$x.Item(1).AppendChild($t.CreateTextNode($env:CANVASARCHIVE_BODY)) > $null;"
    "[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier("
    "'{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WindowsPowerShell\\v1.0\\powershell.exe')"
    ".Show([Windows.UI.Notifications.ToastNotification]::new($t))"
)
_MAC = "on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run"


def command(title: str, body: str, platform: str = sys.platform,
            which=shutil.which) -> Optional[tuple[list[str], dict[str, str]]]:
    """The command (and extra environment) that shows the notification here, or None."""
    if platform == "win32":
        return (["powershell", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", _TOAST],
                {"CANVASARCHIVE_TITLE": title, "CANVASARCHIVE_BODY": body})
    if platform == "darwin":
        return ["osascript", "-e", _MAC, title, body], {}
    if which("notify-send"):
        return ["notify-send", "--app-name=CanvasArchive", title, body], {}
    return None


def send(title: str, body: str) -> None:
    found = command(title, body)
    if found is None:
        return
    argv, extra = found
    try:
        subprocess.run(argv, env={**os.environ, **extra}, capture_output=True, timeout=30,
                       creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, subprocess.SubprocessError):
        pass


def summary(new: int, updated: int, failed: int) -> Optional[str]:
    """'3 new items, 2 updated', or None when nothing changed."""
    parts = []
    if new:
        parts.append(f"{new} new item{'' if new == 1 else 's'}")
    if updated:
        parts.append(f"{updated} updated")
    if failed:
        parts.append(f"{failed} couldn't be saved")
    return ", ".join(parts) or None
