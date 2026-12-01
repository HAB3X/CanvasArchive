"""The CanvasArchive app window on Windows and Linux.

Opening the app shows the local web UI (web.py) in a window of its own, so it
behaves like any other app: closing the window quits it. The same toolkit
(pywebview: Edge WebView2 on Windows, Qt WebEngine on Linux) opens the Canvas
sign-in window and the folder picker.

Without a usable toolkit (no WebView2 runtime, missing Linux libraries) the UI
opens in the web browser instead, with a Quit button; the reason is logged.
"""

from __future__ import annotations

import logging
import subprocess
import sys
import threading
import webbrowser
from typing import Iterable, Optional

from . import tray
from .config import config_dir
from .signin import SignInWatcher
from .web import App, SignInReport, make_server

log = logging.getLogger("canvasarchive")

POLL_SECONDS = 1.0
CLOSED_EARLY = "The sign-in window was closed before you finished signing in."


def cookie_triples(cookies: Iterable) -> list[tuple[str, str, str]]:
    """pywebview gives one `http.cookies.SimpleCookie` per cookie."""
    out = []
    for jar in cookies or ():
        for name, morsel in jar.items():
            out.append((name, morsel.value, morsel["domain"]))
    return out


class WindowBridge:
    """web.Windows, backed by pywebview."""

    def __init__(self, webview) -> None:
        self._webview = webview
        self.main_window = None
        self._lock = threading.Lock()
        self._signing_in = False

    def open_sign_in(self, watcher: SignInWatcher, report: SignInReport) -> None:
        with self._lock:
            if self._signing_in:
                return
            self._signing_in = True
        window = self._webview.create_window("Sign in to Canvas", watcher.login_url,
                                             width=960, height=780)
        closed = threading.Event()
        window.events.closed += closed.set
        threading.Thread(target=self._watch, args=(window, watcher, closed, report), daemon=True).start()

    def _watch(self, window, watcher: SignInWatcher, closed: threading.Event, report: SignInReport) -> None:
        try:
            while not closed.wait(POLL_SECONDS):
                try:
                    secret = watcher.check(window.get_current_url(), cookie_triples(window.get_cookies()))
                except Exception as e:   # noqa: BLE001  network trouble: keep the window, say why
                    log.warning("checking the sign-in failed: %s", type(e).__name__)
                    report("waiting", "Couldn't reach Canvas to check your sign-in yet. Still trying…", None)
                    continue
                if secret:
                    report("done", "", secret)
                    window.destroy()
                    return
            report("failed", CLOSED_EARLY, None)
        finally:
            with self._lock:
                self._signing_in = False

    def choose_folder(self, start: str) -> Optional[str]:
        chosen = self.main_window.create_file_dialog(self._webview.FileDialog.FOLDER, directory=start)
        return chosen[0] if chosen else None


def _setup_logging() -> None:
    path = config_dir() / "canvasarchive.log"
    path.parent.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(filename=path, level=logging.INFO, encoding="utf-8",
                        format="%(asctime)s %(levelname)s %(message)s")


def _linux_window_problem() -> Optional[str]:
    """Why Qt can't open a window here, or None. Qt aborts the process when a
    system library is missing, so ask a child process first."""
    me = [sys.executable] if getattr(sys, "frozen", False) else [
        sys.executable, "-c", "from canvasarchive.cli import main; raise SystemExit(main())"]
    try:
        done = subprocess.run(me + ["window-check"], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as e:
        return str(e)
    if done.returncode == 0:
        return None
    return (done.stderr.strip().splitlines() or [f"exit status {done.returncode}"])[-1]


def run() -> int:
    _setup_logging()
    try:
        import webview
    except ImportError as e:
        log.warning("no window toolkit (%s); opening in the web browser", e)
        return _run_in_browser()
    if sys.platform.startswith("linux"):
        problem = _linux_window_problem()
        if problem:
            log.warning("the Qt window can't start (%s); opening in the web browser", problem)
            return _run_in_browser()

    # "Save as zip", grades.csv and the like are downloads; pywebview blocks
    # them unless asked (they then go to the Downloads folder).
    webview.settings["ALLOW_DOWNLOADS"] = True
    bridge = WindowBridge(webview)
    app = App(windows=bridge)
    server = make_server(app, 0)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_address[1]}/"
    log.info("serving %s in the app window", url)
    bridge.main_window = webview.create_window("CanvasArchive", url, width=1120, height=820,
                                               min_size=(760, 560))
    tray_icon = tray.start(tray.TrayActions(app, show_window=lambda: _bring_back(bridge.main_window),
                                            quit_app=bridge.main_window.destroy))

    def on_ready() -> None:
        if isinstance(tray_icon, dict):      # the Qt tray is built once Qt's loop runs
            tray_icon["emit"]()
    try:
        # Qt WebEngine is what the Linux build bundles; Windows uses WebView2.
        webview.start(on_ready, gui="qt" if sys.platform.startswith("linux") else None, private_mode=True)
    except Exception as e:   # noqa: BLE001  the toolkit can't start here; the browser can
        log.warning("the app window could not open (%s); opening in the web browser", e)
        server.shutdown()
        server.server_close()
        return _run_in_browser()
    if hasattr(tray_icon, "stop"):
        tray_icon.stop()
    server.shutdown()
    server.server_close()
    return 0


def _bring_back(window) -> None:
    """Show the app window again from the tray, minimised or hidden."""
    for step in ("show", "restore"):
        try:
            getattr(window, step)()
        except Exception as e:   # noqa: BLE001  the window may be closing
            log.info("window %s from the tray failed: %s", step, type(e).__name__)


def _run_in_browser() -> int:
    stopped = threading.Event()
    app = App(on_quit=stopped.set)
    server = make_server(app, 0)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_address[1]}/"
    log.info("serving %s in the web browser", url)
    webbrowser.open(url)
    try:
        stopped.wait()
    except KeyboardInterrupt:
        pass
    server.shutdown()
    server.server_close()
    return 0
