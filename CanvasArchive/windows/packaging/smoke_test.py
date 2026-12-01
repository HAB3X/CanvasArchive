"""Start a built CanvasArchive app and check it really opened (CI, no person needed).

    python packaging/smoke_test.py <path to the built app>

Passes when the app logs that it is serving its page *in the app window* (not
the browser fallback) and that page's /api/state answers with the setup
fields. Reads the same log file a person would send for support.
"""

from __future__ import annotations

import json
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from canvasarchive.config import config_dir  # noqa: E402

TIMEOUT = 120


def stop(proc: subprocess.Popen) -> None:
    if sys.platform == "win32":   # the one-file exe runs the app in a child process
        subprocess.run(["taskkill", "/F", "/T", "/PID", str(proc.pid)], capture_output=True)
    else:
        proc.terminate()
    proc.wait(timeout=30)


def main() -> int:
    app = Path(sys.argv[1]).resolve()
    log = config_dir() / "canvasarchive.log"
    log.unlink(missing_ok=True)
    proc = subprocess.Popen([str(app), "app"])
    try:
        deadline = time.monotonic() + TIMEOUT
        line = None
        while time.monotonic() < deadline and line is None:
            if proc.poll() is not None:
                print(f"FAIL: the app exited with status {proc.returncode}")
                break
            text = log.read_text(encoding="utf-8") if log.exists() else ""
            line = re.search(r"serving (\S+) in the (app window|web browser)", text)
            time.sleep(1)
        print("--- canvasarchive.log ---\n" + (log.read_text(encoding="utf-8") if log.exists() else "(none)"))
        if line is None:
            print("FAIL: the app never said it was serving its page")
            return 1
        url, where = line.group(1), line.group(2)
        state = json.load(urllib.request.urlopen(url + "api/state", timeout=30))
        missing = {"setup_done", "window", "signin", "connected"} - state.keys()
        if missing:
            print(f"FAIL: /api/state lacks {sorted(missing)}")
            return 1
        if where != "app window" or not state["window"]:
            print("FAIL: the app fell back to the web browser instead of its own window")
            return 1
        print(f"PASS: the app window opened and its page answers at {url}")
        return 0
    finally:
        if proc.poll() is None:
            stop(proc)


if __name__ == "__main__":
    raise SystemExit(main())
