"""The tray icon (Windows notification area, Linux system tray): sync progress
at a glance, Sync now, Open CanvasArchive and Quit. The Mac app has the same
in its menu bar.

Windows uses pystray; Linux uses Qt's own tray icon, since the app window
already runs on Qt there. Without a tray (some Linux desktops have none, and
CI has no screen) the app simply runs without one.
"""

from __future__ import annotations

import logging
import sys
import threading
from pathlib import Path
from typing import Callable, Optional

log = logging.getLogger("canvasarchive")

ICON = Path(__file__).resolve().parent / "static" / "tray.png"


def status_text(job: dict, paused: int = 0) -> str:
    """The first, greyed-out line of the tray menu."""
    if job.get("review"):
        return "Waiting for you to check the sync"
    if job.get("running"):
        total, done = job.get("total") or 0, job.get("done") or 0
        pct = f" {round(100 * done / total)}%" if total else ""
        left = f" · {job['left']}" if job.get("left") else ""
        return f"Syncing…{pct}{left}"
    if paused:
        return f"Paused: {paused} course{'' if paused == 1 else 's'} to resume"
    return "CanvasArchive"


class TrayActions:
    """What the menu does, kept apart from either toolkit so it can be tested."""

    def __init__(self, app, show_window: Callable[[], None], quit_app: Callable[[], None]) -> None:
        self.app, self.show_window, self.quit_app = app, show_window, quit_app

    def status(self) -> str:
        return status_text(self.app.job.snapshot(), len(self.app.settings.paused_courses or []))

    def can_sync(self) -> bool:
        return not self.app.job.snapshot()["running"]

    def sync_now(self) -> None:
        self.app.start_sync(None)


def start(actions: TrayActions) -> Optional[object]:
    """Show the tray icon; returns a handle to keep, or None when there is no tray."""
    try:
        if sys.platform == "win32":
            return _start_pystray(actions)
        if sys.platform.startswith("linux"):
            return _QtTray.create(actions)
    except Exception as e:   # noqa: BLE001  a missing tray must never stop the app
        log.warning("no tray icon (%s)", e)
    return None


def _start_pystray(actions: TrayActions):
    import pystray
    from PIL import Image

    menu = pystray.Menu(
        pystray.MenuItem(lambda item: actions.status(), None, enabled=False),
        pystray.Menu.SEPARATOR,
        pystray.MenuItem("Sync now", lambda icon, item: actions.sync_now(),
                         enabled=lambda item: actions.can_sync()),
        pystray.MenuItem("Open CanvasArchive", lambda icon, item: actions.show_window(), default=True),
        pystray.MenuItem("Quit", lambda icon, item: (icon.stop(), actions.quit_app())),
    )
    icon = pystray.Icon("CanvasArchive", Image.open(ICON), "CanvasArchive", menu)
    threading.Thread(target=icon.run, daemon=True).start()
    return icon


class _QtTray:
    """Built on Qt's GUI thread: `create` is called before the window starts, and
    the icon appears once Qt's event loop runs (a queued signal)."""

    @staticmethod
    def create(actions: TrayActions):
        from qtpy.QtCore import QObject, QTimer, Signal

        class Starter(QObject):
            go = Signal()

        starter = Starter()
        holder: dict = {}

        def build() -> None:
            from qtpy.QtGui import QIcon
            from qtpy.QtWidgets import QMenu, QSystemTrayIcon
            if not QSystemTrayIcon.isSystemTrayAvailable():
                log.info("this desktop has no system tray")
                return
            menu = QMenu()
            status = menu.addAction(actions.status())
            status.setEnabled(False)
            menu.addSeparator()
            sync = menu.addAction("Sync now")
            sync.triggered.connect(actions.sync_now)
            menu.addAction("Open CanvasArchive").triggered.connect(actions.show_window)
            menu.addAction("Quit").triggered.connect(actions.quit_app)

            def refresh() -> None:
                status.setText(actions.status())
                sync.setEnabled(actions.can_sync())
            menu.aboutToShow.connect(refresh)
            icon = QSystemTrayIcon(QIcon(str(ICON)))
            icon.setToolTip("CanvasArchive")
            icon.setContextMenu(menu)
            icon.activated.connect(lambda reason: actions.show_window()
                                   if reason == QSystemTrayIcon.ActivationReason.Trigger else None)
            timer = QTimer()
            timer.timeout.connect(lambda: icon.setToolTip(actions.status()))
            timer.start(2000)
            icon.show()
            holder.update(icon=icon, menu=menu, timer=timer)   # keep them alive

        def safely_build() -> None:
            # An exception escaping a Qt slot ends the whole app (PyQt), so a
            # tray that can't be made is only logged.
            try:
                build()
            except Exception as e:   # noqa: BLE001
                log.warning("no tray icon (%s)", e)

        starter.go.connect(safely_build)
        holder["starter"] = starter
        holder["emit"] = starter.go.emit
        return holder
