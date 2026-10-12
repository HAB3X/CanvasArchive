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

_PAGE = """<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark"><title>CanvasArchive</title>
<link rel="stylesheet" href="/_static/style.css">
<style>
 .bar{display:flex;gap:.6rem;flex-wrap:wrap;margin:.8rem 0}
 button,.btn{font:inherit;padding:.45rem .9rem;border-radius:8px;border:1px solid var(--border);
   background:var(--card);color:var(--fg);cursor:pointer;text-decoration:none}
 button.primary{background:var(--accent);color:#fff;border-color:var(--accent)}
 button:disabled{opacity:.5;cursor:default}
 input[type=text],input[type=password],input[type=search]{font:inherit;padding:.45rem .6rem;
   border:1px solid var(--border);border-radius:8px;background:var(--bg);color:var(--fg);min-width:16rem}
 progress{width:100%;height:.9rem}
 pre#log{background:var(--card);border:1px solid var(--border);border-radius:8px;padding:.7rem;
   max-height:14rem;overflow:auto;font-size:.8rem;white-space:pre-wrap}
 .hit b{background:var(--progress-bg);color:var(--progress-fg)}
 label.row{display:flex;gap:.5rem;align-items:center;margin:.3rem 0}
</style></head><body><main class="content">
<header class="page-head"><h1>CanvasArchive</h1>
<p class="muted" id="where"></p><p><a href="/guide" target="_blank">Help &amp; troubleshooting</a></p></header>

<section id="connect" hidden><h2>Connect to Canvas</h2>
<p class="muted">Your access token is stored in this computer's credential store and is never shown again.</p>
<p><input id="url" type="text" placeholder="https://your-school.instructure.com" autocomplete="off"></p>
<p><input id="token" type="password" placeholder="Canvas access token" autocomplete="off"></p>
<p><button class="primary" id="save">Save</button> <span id="saveMsg" class="muted"></span></p>
<p class="muted small">Create a token in Canvas under Account → Settings → New Access Token.</p></section>

<section id="main" hidden>
 <div class="bar">
  <button class="primary" id="syncAll">Sync all courses</button>
  <button id="cancel" disabled>Cancel</button>
  <button id="export">Rebuild site</button>
  <button id="choose">Choose courses…</button>
  <a class="btn" href="/archive/index.html" target="_blank">Open archive ↗</a>
  <a class="btn" href="/archive/whats-new.html" target="_blank">Sync report ↗</a>
  <button id="forget">Forget token</button>
 </div>
 <section id="chooser" hidden><h2>Courses included in "Sync all"</h2>
  <p class="muted small">Untick anything you don't want archived (old units, tools courses…).</p>
  <ul class="rows" id="courseList"></ul>
  <p><button class="primary" id="saveCourses">Save</button> <span id="courseMsg" class="muted"></span></p></section>
 <progress id="prog" value="0" max="1" hidden></progress>
 <p id="status" class="muted"></p>
 <pre id="log" hidden></pre>
 <h2>Search</h2>
 <p><input id="q" type="search" placeholder="Search everything…"></p>
 <ul class="rows" id="hits"></ul>
 <h2>Courses</h2>
 <section class="grid" id="courses"></section>
 <h2>Settings</h2>
 <label class="row"><input type="checkbox" id="sYoutube"> Download YouTube videos (needs yt-dlp)</label>
 <label class="row"><input type="checkbox" id="sStudio"> Download Canvas Studio videos when allowed</label>
 <label class="row">Max video height <input id="sHeight" type="text" size="5"></label>
 <p><button id="saveSettings">Save settings</button></p>
</section></main>
<script>
const CSRF = "__CSRF__";
const $ = id => document.getElementById(id);
const api = async (path, body) => {
  const r = await fetch(path, body === undefined ? {} : {method: "POST",
    headers: {"Content-Type": "application/json", "X-CSRF": CSRF}, body: JSON.stringify(body)});
  return r.json();
};
const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
let busy = false;
async function refresh() {
  const s = await api("/api/state");
  $("where").textContent = s.archive_dir + (s.base_url ? "  ·  " + s.base_url : "");
  $("connect").hidden = s.connected; $("main").hidden = !s.connected;
  $("sYoutube").checked = s.settings.download_youtube;
  $("sStudio").checked = s.settings.studio === "downloadWhenPermitted";
  if (document.activeElement !== $("sHeight")) $("sHeight").value = s.settings.max_video_height;
  $("courses").innerHTML = s.courses.map(c => `<div class="card">
    <h2><a href="/archive/${encodeURI(c.directory)}/course.html" target="_blank">${esc(c.name)}</a></h2>
    <p class="code">${esc(c.code)}</p>
    <p class="muted small">${c.last_synced_at ? "synced " + esc(c.last_synced_at) : "not synced"}</p>
    <button data-sync="${c.canvas_id}">Sync this course</button></div>`).join("")
    || '<p class="muted">No courses yet — press “Sync all courses”.</p>';
  document.querySelectorAll("[data-sync]").forEach(b => b.onclick = () => start([+b.dataset.sync]));
  render(s.job);
}
function render(job) {
  busy = job.running;
  $("syncAll").disabled = busy; $("cancel").disabled = !busy;
  document.querySelectorAll("[data-sync]").forEach(b => b.disabled = busy);
  $("prog").hidden = !busy && !job.message;
  $("prog").max = Math.max(1, job.total); $("prog").value = job.done;
  $("status").textContent = job.message || "";
  $("log").hidden = !job.log.length; $("log").textContent = job.log.join("\\n");
}
async function start(ids) {
  const r = await api("/api/sync", {course_ids: ids});
  if (r.error) $("status").textContent = r.error;
  poll();
}
async function poll() {
  for (;;) {
    const s = await api("/api/job"); render(s);
    if (!s.running) { refresh(); return; }
    await new Promise(r => setTimeout(r, 800));
  }
}
$("syncAll").onclick = () => start(null);
$("choose").onclick = async () => {
  const box = $("chooser");
  if (!box.hidden) { box.hidden = true; return; }
  $("courseList").innerHTML = '<li class="muted">Asking Canvas…</li>'; box.hidden = false;
  const r = await api("/api/courses");
  if (r.error) { $("courseList").innerHTML = '<li class="muted">' + esc(r.error) + "</li>"; return; }
  $("courseList").innerHTML = r.courses.map(c => `<li><label><input type="checkbox" data-cid="${c.id}"
    ${c.included ? "checked" : ""}> ${esc(c.name)} <span class="muted small">${esc(c.term || "")}</span></label></li>`).join("");
};
$("saveCourses").onclick = async () => {
  const off = [...document.querySelectorAll("[data-cid]")].filter(b => !b.checked).map(b => +b.dataset.cid);
  await api("/api/settings", {excluded_courses: off});
  $("courseMsg").textContent = "Saved."; };
$("cancel").onclick = () => api("/api/cancel", {});
$("export").onclick = async () => { $("status").textContent = "Rebuilding site…";
  const r = await api("/api/export", {}); $("status").textContent = r.message || r.error; };
$("forget").onclick = async () => { await api("/api/logout", {}); refresh(); };
$("save").onclick = async () => {
  const r = await api("/api/login", {url: $("url").value, token: $("token").value});
  $("token").value = ""; $("saveMsg").textContent = r.error || "Saved."; refresh(); };
$("saveSettings").onclick = async () => {
  await api("/api/settings", {download_youtube: $("sYoutube").checked,
    studio: $("sStudio").checked ? "downloadWhenPermitted" : "embedOnly",
    max_video_height: parseInt($("sHeight").value) || 720}); refresh(); };
let t;
$("q").oninput = () => { clearTimeout(t); t = setTimeout(async () => {
  const q = $("q").value.trim(); if (!q) { $("hits").innerHTML = ""; return; }
  const r = await api("/api/search?q=" + encodeURIComponent(q));
  $("hits").innerHTML = r.hits.map(h => `<li class="hit"><a href="/archive/${encodeURI(h.path).replace(/#/g, '%23').replace(/\\?/g, '%3F')}" target="_blank">${esc(h.title)}</a>
    <span class="chip">${esc(h.kind)}</span><span class="row-sub muted">${h.snippet}</span></li>`).join("")
    || '<li class="muted">No results.</li>'; }, 250); };
refresh().then(() => { if (busy) poll(); });
</script></body></html>"""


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
            html = _PAGE.replace("__CSRF__", self.app.csrf)
            return self._send_bytes(html.encode("utf-8"), "text/html; charset=utf-8")
        if path == "/_static/style.css":
            css = (Path(__file__).parent / "static" / "style.css").read_bytes()
            return self._send_bytes(css, "text/css; charset=utf-8")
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
