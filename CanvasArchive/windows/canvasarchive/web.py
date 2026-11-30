"""Local web UI — the cross-platform replacement for the SwiftUI app.

Serves on 127.0.0.1 only. Mutating requests need the per-launch token embedded
in the page (CSRF) and a loopback Host header (DNS-rebinding guard). The Canvas
token never leaves the OS credential store: the page can save one but cannot
read it back.
"""

from __future__ import annotations

import html as _html
import json
import mimetypes
import secrets
import threading
import traceback
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable, Optional
from urllib.parse import parse_qs, unquote, urlsplit

from . import credentials
from .client import CanvasClient
from .config import Services, Settings, build_services, load_settings, open_archive, save_settings
from .engine import Cancellation
from .exporter import StaticSiteExporter
from .textutil import redact

_STATIC = Path(__file__).resolve().parent / "static"
# The app page and its own assets; everything else under static/ belongs to the exported site.
_APP_ASSETS = {"style.css": "text/css; charset=utf-8", "app.js": "text/javascript; charset=utf-8"}


class JobState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.running = False
        self.done = 0
        self.total = 0
        self.message = ""
        self.log: list[str] = []
        self.cancel: Optional[Cancellation] = None

    def snapshot(self) -> dict:
        with self.lock:
            return {"running": self.running, "done": self.done, "total": self.total,
                    "message": self.message, "log": self.log[-60:]}


class App:
    """Everything the HTTP handler needs; separated so it can be tested directly."""

    def __init__(self, settings: Optional[Settings] = None,
                 services_factory: Optional[Callable[..., Services]] = None,
                 client_factory: Optional[Callable[[str, str], Any]] = None) -> None:
        self.settings = settings or load_settings()
        self.csrf = secrets.token_urlsafe(24)
        self.job = JobState()
        self._factory = services_factory or build_services
        self._client_factory = client_factory or (lambda b, t: CanvasClient(b, lambda: t))

    # --------------------------------------------------------------- state
    def _archive_exists(self) -> bool:
        """Looking must not create anything: the archive appears on first sync."""
        return (Path(self.settings.archive_dir).expanduser() / "archive.sqlite").is_file()

    def state(self) -> dict:
        try:
            base, _ = credentials.load()
            connected = True
        except credentials.CredentialsUnavailable:
            base, connected = "", False
        courses: list[dict] = []
        if self._archive_exists():
            layout, store, index = open_archive(self.settings)
            try:
                courses = store.courses()
                for c in courses:
                    c.pop("content_hash", None)
            finally:
                index.close()
                store.close()
        return {"archive_dir": str(Path(self.settings.archive_dir).expanduser()),
                "base_url": base, "connected": connected, "courses": courses,
                "settings": self.settings.__dict__, "job": self.job.snapshot()}

    # --------------------------------------------------------------- help
    def guide_page(self) -> str:
        from .mdlite import render
        here = Path(__file__).resolve().parent
        for cand in (here / "static" / "GUIDE.md", here.parent / "docs" / "GUIDE.md"):
            if cand.is_file():
                body = render(cand.read_text(encoding="utf-8"))
                break
        else:
            body = "<p>The guide is not included in this build.</p>"
        return ('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">'
                '<meta name="viewport" content="width=device-width, initial-scale=1">'
                '<meta name="color-scheme" content="light dark"><title>CanvasArchive guide</title>'
                '<link rel="stylesheet" href="/_static/style.css"></head><body>'
                '<main class="content"><p><a href="/">← Back</a></p>' + body + "</main></body></html>")

    # --------------------------------------------------------------- actions
    def login(self, url: str, token: str) -> dict:
        from urllib.parse import urlsplit as _u
        u = _u(url.strip())
        if u.scheme != "https" or not u.hostname:
            return {"error": "The Canvas URL must start with https://"}
        if not token.strip():
            return {"error": "Enter your access token."}
        try:
            credentials.save(f"https://{u.netloc}", token.strip())
        except credentials.CredentialsUnavailable as e:
            return {"error": str(e)}
        return {"ok": True}

    def logout(self) -> dict:
        credentials.delete()
        return {"ok": True}

    def list_courses(self) -> dict:
        """Courses Canvas offers this account, with whether 'sync all' includes them.
        Talks to Canvas only; creates nothing on disk."""
        try:
            base, token = credentials.load()
        except credentials.CredentialsUnavailable as e:
            return {"error": str(e)}
        try:
            with self._client_factory(base, token) as c:
                raw = list(c.paginate("courses", {"include[]": ["term"],
                                                  "state[]": ["available", "completed"]}))
        except Exception as e:   # noqa: BLE001
            return {"error": redact(str(e))}
        excluded = {int(x) for x in self.settings.excluded_courses}
        out = []
        for c in raw:
            try:
                cid = int(c.get("id"))
            except (TypeError, ValueError):
                continue
            out.append({"id": cid, "name": c.get("name") or c.get("course_code") or str(cid),
                        "code": c.get("course_code"), "term": (c.get("term") or {}).get("name"),
                        "included": cid not in excluded})
        return {"courses": out}

    def update_settings(self, data: dict) -> dict:
        if isinstance(data.get("excluded_courses"), list):
            ids = []
            for x in data["excluded_courses"]:
                try:
                    ids.append(int(x))
                except (TypeError, ValueError):
                    pass
            self.settings.excluded_courses = sorted(set(ids))
        return self._update_settings(data)

    def _update_settings(self, data: dict) -> dict:
        if "download_youtube" in data:
            self.settings.download_youtube = bool(data["download_youtube"])
        if data.get("studio") in ("downloadWhenPermitted", "embedOnly"):
            self.settings.studio = data["studio"]
        if data.get("images") in ("localizeAll", "localizeCanvasAndKnownCDNs", "keepRemote"):
            self.settings.images = data["images"]
        if "ytdlp_path" in data:
            self.settings.ytdlp_path = str(data["ytdlp_path"])[:1024]
        if "max_video_height" in data:
            try:
                self.settings.max_video_height = max(144, min(4320, int(data["max_video_height"])))
            except (TypeError, ValueError):
                pass
        save_settings(self.settings)
        return {"ok": True}

    def start_sync(self, course_ids: Optional[list[int]], wait: bool = False) -> dict:
        with self.job.lock:
            if self.job.running:
                return {"error": "A sync is already running."}
            self.job.running = True
            self.job.done = self.job.total = 0
            self.job.message = "Starting…"
            self.job.log = []
            self.job.cancel = Cancellation()
        t = threading.Thread(target=self._sync_thread, args=(course_ids,), daemon=True)
        t.start()
        if wait:
            t.join()
        return {"ok": True}

    def _log(self, line: str) -> None:
        with self.job.lock:
            self.job.log.append(f"{datetime.now().strftime('%H:%M:%S')}  {redact(line)}")

    def _progress(self, phase: str, course_id, done: int, total: int, detail: str) -> None:
        with self.job.lock:
            if total:
                self.job.done, self.job.total = done, total
            self.job.message = f"{phase}: {detail}" if detail else phase
        if detail:
            self._log(f"{phase} {detail}")

    def _sync_thread(self, course_ids: Optional[list[int]]) -> None:
        svc: Optional[Services] = None
        try:
            svc = self._factory(self.settings, progress=self._progress)
            ids = course_ids
            if not ids:
                skip = {int(x) for x in self.settings.excluded_courses}
                ids = [int(c["id"]) for c in svc.engine.discover_courses() if int(c["id"]) not in skip]
            self._log(f"planning {len(ids)} course(s)")
            plan = svc.engine.plan(ids)
            with self.job.lock:
                self.job.total = max(1, plan.total_items)
            summary = svc.engine.run(plan=plan, cancel=self.job.cancel)
            self._log(f"done: {summary.items_updated} updated, {summary.bytes_downloaded} bytes, "
                      f"{len(summary.failures)} failure(s)")
            for f in summary.failures[:25]:
                self._log(f"failed {f['kind']} {f['key']}: {f['message']}")
            StaticSiteExporter(svc.store, svc.layout, "Canvas Archive", svc.client.base_url).export()
            with self.job.lock:
                self.job.message = ("Cancelled." if summary.cancelled else
                                    f"Finished — {summary.items_updated} updated, "
                                    f"{len(summary.failures)} failure(s).")
        except Exception as e:   # noqa: BLE001
            self._log("error: " + str(e))
            with self.job.lock:
                self.job.message = f"Sync failed: {redact(str(e))}"
            traceback.print_exc()
        finally:
            if svc:
                svc.close()
            with self.job.lock:
                self.job.running = False

    def cancel(self) -> dict:
        if self.job.cancel:
            self.job.cancel.cancel()
        return {"ok": True}

    def export(self) -> dict:
        if not self._archive_exists():
            return {"error": "Nothing to export yet — run a sync first."}
        layout, store, index = open_archive(self.settings)
        try:
            try:
                base, _ = credentials.load()
            except credentials.CredentialsUnavailable:
                base = ""
            n = len(StaticSiteExporter(store, layout, "Canvas Archive", base).export())
            return {"message": f"Wrote {n} pages."}
        finally:
            index.close()
            store.close()

    def search(self, q: str) -> dict:
        if not self._archive_exists():
            return {"hits": []}
        layout, store, index = open_archive(self.settings)
        try:
            hits = []
            for h in index.search(q, 30, mark=("\x01", "\x02")):
                d = dict(h.__dict__)
                # indexed text is untrusted (instructors/students wrote it): escape
                # everything, then re-introduce only our own <b> markers
                d["snippet"] = (_html.escape(h.snippet).replace("\x01", "<b>").replace("\x02", "</b>"))
                hits.append(d)
            return {"hits": hits}
        finally:
            index.close()
            store.close()


class Handler(BaseHTTPRequestHandler):
    app: App
    server_version = "CanvasArchive"

    def log_message(self, *a) -> None:   # quiet
        pass

    # ------------------------------------------------------------- guards
    def _host_ok(self) -> bool:
        host = (self.headers.get("Host") or "").rsplit(":", 1)[0].strip("[]").lower()
        return host in ("127.0.0.1", "localhost", "::1")

    def _send_json(self, data: dict, status: int = 200) -> None:
        body = json.dumps(data).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_bytes(self, body: bytes, ctype: str, status: int = 200,
                    extra: Optional[dict] = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    # ------------------------------------------------------------- GET
    def do_GET(self) -> None:   # noqa: N802
        if not self._host_ok():
            return self._send_json({"error": "bad host"}, 403)
        u = urlsplit(self.path)
        path = u.path
        if path == "/":
            html = (_STATIC / "index.html").read_text(encoding="utf-8").replace("__CSRF__", self.app.csrf)
            return self._send_bytes(html.encode("utf-8"), "text/html; charset=utf-8",
                                    extra={"Cache-Control": "no-store"})
        name = path[len("/_static/"):] if path.startswith("/_static/") else ""
        if name in _APP_ASSETS:
            return self._send_bytes((_STATIC / name).read_bytes(), _APP_ASSETS[name])
        if path == "/guide":
            return self._send_bytes(self.app.guide_page().encode("utf-8"), "text/html; charset=utf-8")
        if path == "/api/state":
            return self._send_json(self.app.state())
        if path == "/api/job":
            return self._send_json(self.app.job.snapshot())
        if path == "/api/courses":
            return self._send_json(self.app.list_courses())
        if path == "/api/search":
            q = parse_qs(u.query).get("q", [""])[0]
            return self._send_json(self.app.search(q))
        if path.startswith("/archive/"):
            return self._serve_archive(unquote(path[len("/archive/"):]))
        self._send_json({"error": "not found"}, 404)

    def _serve_archive(self, rel: str) -> None:
        root = Path(self.app.settings.archive_dir).expanduser().resolve()
        target = (root / rel).resolve()
        # containment: nothing outside the archive root, and not the databases
        if root not in target.parents and target != root:
            return self._send_json({"error": "forbidden"}, 403)
        if (target.suffix == ".sqlite" or target.name == ".sync.lock"
                or target.name.endswith((".sqlite-wal", ".sqlite-shm", ".part"))):
            return self._send_json({"error": "forbidden"}, 403)
        if target.is_dir():
            target = target / "index.html"
        if not target.is_file():
            return self._send_json({"error": "not found"}, 404)
        ctype = mimetypes.guess_type(target.name)[0] or "application/octet-stream"
        if ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
            ctype += "; charset=utf-8"
        # Archived pages are somebody else's HTML and may carry scripts. Sandbox
        # them into an opaque origin so they cannot reach this app's API (which
        # shares the origin); fonts/CSS still load because we allow CORS reads.
        extra = {"Access-Control-Allow-Origin": "*"}
        if ctype.startswith("text/html"):
            extra["Content-Security-Policy"] = ("sandbox allow-scripts allow-popups "
                                                "allow-forms allow-downloads")
        self._send_bytes(target.read_bytes(), ctype, extra=extra)

    # ------------------------------------------------------------- POST
    def do_POST(self) -> None:   # noqa: N802
        if not self._host_ok():
            return self._send_json({"error": "bad host"}, 403)
        if not secrets.compare_digest(self.headers.get("X-CSRF", ""), self.app.csrf):
            return self._send_json({"error": "bad token"}, 403)
        length = int(self.headers.get("Content-Length") or 0)
        try:
            data = json.loads(self.rfile.read(min(length, 1 << 20)) or b"{}")
        except ValueError:
            return self._send_json({"error": "bad json"}, 400)
        path = urlsplit(self.path).path
        a = self.app
        if path == "/api/login":
            return self._send_json(a.login(str(data.get("url", "")), str(data.get("token", ""))))
        if path == "/api/logout":
            return self._send_json(a.logout())
        if path == "/api/settings":
            return self._send_json(a.update_settings(data))
        if path == "/api/sync":
            ids = data.get("course_ids")
            return self._send_json(a.start_sync([int(i) for i in ids] if ids else None))
        if path == "/api/cancel":
            return self._send_json(a.cancel())
        if path == "/api/export":
            return self._send_json(a.export())
        self._send_json({"error": "not found"}, 404)


def make_server(app: App, port: int = 8765) -> ThreadingHTTPServer:
    handler = type("BoundHandler", (Handler,), {"app": app})
    return ThreadingHTTPServer(("127.0.0.1", port), handler)


def serve(port: int = 8765, open_browser: bool = True) -> None:   # pragma: no cover
    import webbrowser
    app = App()
    server = make_server(app, port)
    url = f"http://127.0.0.1:{server.server_address[1]}/"
    print(f"CanvasArchive is running at {url}  (Ctrl+C to stop)")
    if open_browser:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
