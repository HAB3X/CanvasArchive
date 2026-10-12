import json
import threading
import urllib.error
import urllib.request

import httpx
import pytest

from canvasarchive import credentials
from canvasarchive.client import CanvasClient
from canvasarchive.config import Services, Settings, build_services
from canvasarchive.engine import SyncEngine
from canvasarchive.layout import ArchiveLayout
from canvasarchive.pipeline import AssetPipeline
from canvasarchive.ratelimit import RateLimiter
from canvasarchive.search import SearchIndex
from canvasarchive.store import Store
from canvasarchive.web import App, make_server
from tests.fakecanvas import BASE, FakeCanvas


@pytest.fixture
def running(tmp_path, monkeypatch):
    monkeypatch.setenv("CANVAS_BASE_URL", BASE)
    monkeypatch.setenv("CANVAS_TOKEN", "TOKEN")
    monkeypatch.setattr("canvasarchive.web.save_settings", lambda s: None)
    fake = FakeCanvas()
    settings = Settings(archive_dir=str(tmp_path / "arc"))

    def factory(settings, progress=None, **_):
        client = CanvasClient(BASE, lambda: "TOKEN", transport=httpx.MockTransport(fake.handler),
                              rate_limiter=RateLimiter(sleeper=lambda s: None))
        layout = ArchiveLayout(settings.archive_dir)
        layout.ensure_directories()
        store, index = Store(layout.metadata_store), SearchIndex(layout.search_index)
        engine = SyncEngine(client, AssetPipeline(client, layout), layout, store, index,
                            settings.media(), progress=progress)
        return Services(client, layout, store, index, engine, settings)

    app = App(settings, factory)
    server = make_server(app, 0)
    port = server.server_address[1]
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield app, f"http://127.0.0.1:{port}", fake
    server.shutdown()
    server.server_close()


def get(url, headers=None):
    req = urllib.request.Request(url, headers=headers or {})
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, r.read(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers


def post(url, data, csrf):
    req = urllib.request.Request(url, data=json.dumps(data).encode(), method="POST",
                                 headers={"Content-Type": "application/json", "X-CSRF": csrf})
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read())


def test_page_and_state(running):
    app, url, _ = running
    status, body, headers = get(url + "/")
    assert status == 200 and b"CanvasArchive" in body and app.csrf.encode() in body
    status, body, _ = get(url + "/api/state")
    s = json.loads(body)
    assert s["connected"] and s["courses"] == [] and s["base_url"] == BASE


def test_mutations_need_the_csrf_token(running):
    app, url, _ = running
    assert post(url + "/api/cancel", {}, "wrong")[0] == 403
    assert post(url + "/api/cancel", {}, app.csrf)[0] == 200


def test_foreign_host_header_is_refused(running):
    app, url, _ = running
    status, _, _ = get(url + "/api/state", {"Host": "evil.example.com"})
    assert status == 403


def test_sync_through_the_api_then_search_and_browse(running):
    app, url, fake = running
    assert post(url + "/api/sync", {"course_ids": None}, app.csrf)[1] == {"ok": True}
    app.job.lock.acquire(); app.job.lock.release()
    for _ in range(200):                      # wait for the worker thread
        if not app.job.snapshot()["running"]:
            break
        threading.Event().wait(0.05)
    job = json.loads(get(url + "/api/job")[1])
    assert not job["running"] and "Finished" in job["message"], job

    state = json.loads(get(url + "/api/state")[1])
    assert [c["name"] for c in state["courses"]] == ["Intro to Economics"]
    hits = json.loads(get(url + "/api/search?q=markets")[1])["hits"]
    assert hits and hits[0]["path"].endswith("assignments/50.html")

    status, body, headers = get(url + "/archive/index.html")
    assert status == 200 and b"Intro to Economics" in body
    assert headers["Content-Type"].startswith("text/html")
    status, body, _ = get(url + "/archive/" + hits[0]["path"])
    assert status == 200 and b"essay" in body.lower()


def test_archive_route_blocks_traversal_and_databases(running):
    app, url, _ = running
    post(url + "/api/sync", {}, app.csrf)
    for _ in range(200):
        if not app.job.snapshot()["running"]:
            break
        threading.Event().wait(0.05)
    assert get(url + "/archive/archive.sqlite")[0] == 403
    assert get(url + "/archive/search.sqlite")[0] == 403
    assert get(url + "/archive/%2e%2e/%2e%2e/etc/passwd")[0] in (403, 404)
    assert get(url + "/archive/../../etc/passwd")[0] in (403, 404)


def test_login_validation(running):
    app, url, _ = running
    assert "https" in post(url + "/api/login", {"url": "http://x", "token": "t"}, app.csrf)[1]["error"]
    assert "token" in post(url + "/api/login", {"url": "https://x.edu", "token": " "}, app.csrf)[1]["error"]


def test_second_sync_is_refused_while_running(running):
    app, url, _ = running
    with app.job.lock:
        app.job.running = True
    assert "already running" in post(url + "/api/sync", {}, app.csrf)[1]["error"]
    with app.job.lock:
        app.job.running = False


def test_viewing_state_does_not_create_the_archive(running, tmp_path):
    app, url, _ = running
    json.loads(get(url + "/api/state")[1])
    json.loads(get(url + "/api/search?q=x")[1])
    assert post(url + "/api/export", {}, app.csrf)[1].get("error")
    assert not (tmp_path / "arc").exists()


def _synced(running):
    app, url, fake = running
    post(url + "/api/sync", {}, app.csrf)
    for _ in range(300):
        if not app.job.snapshot()["running"]:
            break
        threading.Event().wait(0.05)
    return app, url, fake


def test_search_snippets_cannot_inject_html(tmp_path, running):
    app, url, fake = running
    fake.pages["week-1"]["body"] = "<p>essay &lt;script&gt;alert(1)&lt;/script&gt; <img src=x onerror=alert(2)></p>"
    fake.pages["week-1"]["updated_at"] = "2026-09-09T00:00:00Z"
    _synced(running)
    hits = json.loads(get(url + "/api/search?q=essay")[1])["hits"]
    snippets = " ".join(h["snippet"] for h in hits)
    assert "<script" not in snippets.lower() and "onerror" not in snippets.lower().replace("&", "")\
        or "&lt;" in snippets
    assert "<img" not in snippets
    assert "<b>" in snippets          # our own highlight markers survive


def test_archived_html_is_sandboxed_and_assets_are_cors_readable(running):
    app, url, _ = _synced(running)
    status, _, headers = get(url + "/archive/index.html")
    assert status == 200
    assert "sandbox" in headers["Content-Security-Policy"]
    assert "allow-same-origin" not in headers["Content-Security-Policy"]
    assert headers["Access-Control-Allow-Origin"] == "*"
    status, _, headers = get(url + "/archive/assets/style.css")
    assert status == 200 and "Content-Security-Policy" not in headers


def test_bad_settings_values_do_not_crash(running):
    app, url, _ = running
    r = post(url + "/api/settings", {"max_video_height": "banana", "studio": "x",
                                      "images": "nope", "download_youtube": 1}, app.csrf)
    assert r[0] == 200
    s = json.loads(get(url + "/api/state")[1])["settings"]
    assert s["max_video_height"] == 720 and s["studio"] == "downloadWhenPermitted"
    assert s["images"] == "localizeAll" and s["download_youtube"] is True


def test_guide_page(running):
    app, url, _ = running
    status, body, headers = get(url + "/guide")
    assert status == 200 and b"user guide" in body.lower() and headers["Content-Type"].startswith("text/html")
    assert b"First run" in body


def test_choose_courses_lists_from_canvas_and_remembers_exclusions(running):
    app, url, fake = running
    app._client_factory = lambda b, t: CanvasClient(
        BASE, lambda: t, transport=httpx.MockTransport(fake.handler),
        rate_limiter=RateLimiter(sleeper=lambda s: None))
    r = json.loads(get(url + "/api/courses")[1])
    assert [c["id"] for c in r["courses"]] == [7] and r["courses"][0]["included"] is True

    assert post(url + "/api/settings", {"excluded_courses": ["7", "bogus", 8]}, app.csrf)[0] == 200
    assert app.settings.excluded_courses == [7, 8]
    r = json.loads(get(url + "/api/courses")[1])
    assert r["courses"][0]["included"] is False
    # ordinary settings changes do not disturb the exclusions
    post(url + "/api/settings", {"max_video_height": 480}, app.csrf)
    assert app.settings.excluded_courses == [7, 8] and app.settings.max_video_height == 480


def test_sync_all_skips_excluded_courses(running):
    app, url, fake = running
    app.settings.excluded_courses = [7]
    post(url + "/api/sync", {}, app.csrf)
    for _ in range(200):
        if not app.job.snapshot()["running"]:
            break
        threading.Event().wait(0.05)
    assert not [r for r in fake.requests if r.url.path.startswith("/api/v1/courses/7")]
    assert "planning 0 course(s)" in " ".join(app.job.snapshot()["log"])
