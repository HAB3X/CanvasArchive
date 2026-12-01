"""Run `canvasarchive sync` automatically.

  Windows -> Task Scheduler (schtasks)      macOS -> launchd user agent
  Linux   -> systemd user timer, else cron

`plan()` is pure — it returns what would be written and run — so it can be tested
on any OS; `apply()` performs it.
"""

from __future__ import annotations

import os
import shlex
import shutil
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Optional

TASK_NAME = "CanvasArchive"
LABEL = "app.canvasarchive.sync"


@dataclass
class Plan:
    platform: str
    files: dict[str, str] = field(default_factory=dict)          # path -> contents
    commands: list[list[str]] = field(default_factory=list)      # run in order
    description: str = ""


def sync_command(archive: Optional[str] = None, notify: bool = False) -> list[str]:
    """The command line a scheduler should run. An AppImage runs from a new
    temporary folder each time, so the job names the AppImage file itself."""
    if getattr(sys, "frozen", False):
        base = [os.environ.get("APPIMAGE") or sys.executable]
    else:
        base = [sys.executable, "-m", "canvasarchive"]
    cmd = base + ["sync"]
    if archive:
        cmd += ["--archive", archive]
    if notify:
        cmd.append("--notify")
    return cmd


def _hhmm(value: str) -> tuple[int, int]:
    h, m = (value.split(":") + [""])[:2]   # a browser's time field may add ":SS"
    hh, mm = int(h), int(m)
    if not (0 <= hh < 24 and 0 <= mm < 60):
        raise ValueError(f"not a time of day: {value!r}")
    return hh, mm


def plan_install(platform: str, at: str = "07:30", command: Optional[list[str]] = None,
                 home: Optional[Path] = None, has_systemd: bool = True) -> Plan:
    cmd = command or sync_command()
    hh, mm = _hhmm(at)
    home = home or Path.home()
    p = Plan(platform, description=f"daily at {hh:02d}:{mm:02d}")

    if platform == "win32":
        quoted = " ".join(f'"{c}"' if " " in c else c for c in cmd)
        p.commands.append(["schtasks", "/Create", "/SC", "DAILY", "/ST", f"{hh:02d}:{mm:02d}",
                           "/TN", TASK_NAME, "/TR", quoted, "/F"])
    elif platform == "darwin":
        plist = home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        args = "".join(f"    <string>{_xml(c)}</string>\n" for c in cmd)
        log = home / "Library" / "Logs" / "CanvasArchive.log"
        p.files[str(plist)] = (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
            '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict>\n'
            f"  <key>Label</key><string>{LABEL}</string>\n"
            f"  <key>ProgramArguments</key><array>\n{args}  </array>\n"
            f"  <key>StartCalendarInterval</key><dict><key>Hour</key><integer>{hh}</integer>"
            f"<key>Minute</key><integer>{mm}</integer></dict>\n"
            f"  <key>StandardOutPath</key><string>{_xml(str(log))}</string>\n"
            f"  <key>StandardErrorPath</key><string>{_xml(str(log))}</string>\n"
            "</dict></plist>\n")
        p.commands += [["launchctl", "unload", str(plist)], ["launchctl", "load", str(plist)]]
    elif has_systemd:
        d = home / ".config" / "systemd" / "user"
        p.files[str(d / "canvasarchive.service")] = (
            "[Unit]\nDescription=Update the CanvasArchive offline archive\n\n"
            f"[Service]\nType=oneshot\nExecStart={' '.join(shlex.quote(c) for c in cmd)}\n")
        p.files[str(d / "canvasarchive.timer")] = (
            "[Unit]\nDescription=Daily CanvasArchive sync\n\n"
            f"[Timer]\nOnCalendar=*-*-* {hh:02d}:{mm:02d}:00\nPersistent=true\n\n"
            "[Install]\nWantedBy=timers.target\n")
        p.commands += [["systemctl", "--user", "daemon-reload"],
                       ["systemctl", "--user", "enable", "--now", "canvasarchive.timer"]]
    else:   # cron
        line = f"{mm} {hh} * * * {' '.join(shlex.quote(c) for c in cmd)}  # {TASK_NAME}"
        p.commands.append(["__cron_add__", line])
    return p


def plan_remove(platform: str, home: Optional[Path] = None, has_systemd: bool = True) -> Plan:
    home = home or Path.home()
    p = Plan(platform, description="remove the schedule")
    if platform == "win32":
        p.commands.append(["schtasks", "/Delete", "/TN", TASK_NAME, "/F"])
    elif platform == "darwin":
        plist = home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        p.commands.append(["launchctl", "unload", str(plist)])
        p.files[str(plist)] = ""                  # empty content == delete
    elif has_systemd:
        d = home / ".config" / "systemd" / "user"
        p.commands.append(["systemctl", "--user", "disable", "--now", "canvasarchive.timer"])
        p.files[str(d / "canvasarchive.service")] = ""
        p.files[str(d / "canvasarchive.timer")] = ""
    else:
        p.commands.append(["__cron_remove__", TASK_NAME])
    return p


def _xml(s: str) -> str:
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def has_systemd() -> bool:
    return sys.platform.startswith("linux") and shutil.which("systemctl") is not None


def apply(plan: Plan, dry_run: bool = False) -> list[str]:
    """Perform a plan; returns human-readable log lines."""
    log: list[str] = []
    for path, content in plan.files.items():
        if not content:
            if not dry_run and os.path.exists(path):
                os.remove(path)
            log.append(f"remove {path}")
            continue
        log.append(f"write {path}")
        if not dry_run:
            Path(path).parent.mkdir(parents=True, exist_ok=True)
            Path(path).write_text(content, encoding="utf-8")
    for cmd in plan.commands:
        log.append("run " + " ".join(cmd))
        if dry_run:
            continue
        if cmd[0] == "__cron_add__":
            current = subprocess.run(["crontab", "-l"], capture_output=True, text=True).stdout
            kept = [l for l in current.splitlines() if TASK_NAME not in l]
            subprocess.run(["crontab", "-"], input="\n".join(kept + [cmd[1]]) + "\n", text=True)
        elif cmd[0] == "__cron_remove__":
            current = subprocess.run(["crontab", "-l"], capture_output=True, text=True).stdout
            kept = [l for l in current.splitlines() if TASK_NAME not in l]
            subprocess.run(["crontab", "-"], input="\n".join(kept) + "\n", text=True)
        else:
            subprocess.run(cmd, capture_output=True)       # unload/disable may legitimately fail
    return log
