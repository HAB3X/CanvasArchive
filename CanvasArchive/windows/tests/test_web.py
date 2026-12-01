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


@pytest.fixture(autouse=True)
def no_long_sign_in(monkeypatch):
    """No test here may ask a real Canvas for a 120-day token; the ones about
    that pass their own stand-ins (test_signin covers the requests)."""
    monkeypatch.setattr("canvasarchive.web.request_long_sign_in", lambda base, secret: None)
    monkeypatch.setattr("canvasarchive.web.revoke_long_sign_in", lambda base, token, token_id: True)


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


# --------------------------------------------------------------- guided setup
class FakeWindows:
    """Stands in for desktop.py's window: signs in with the cookies given."""

    def __init__(self, cookies=None, folder=None):
        self.cookies, self.folder, self.opened = cookies, folder, []

    def open_sign_in(self, watcher, report):
        self.opened.append(watcher.login_url)
        if self.cookies is None:
            report("failed", "The sign-in window was closed before you finished signing in.")
            return
        report("done", "", watcher.check(watcher.base_url + "/", self.cookies))

    def choose_folder(self, start):
        return self.folder


@pytest.fixture
def kept(monkeypatch):
    saved = {}
    monkeypatch.setattr(credentials, "save", lambda base, secret: saved.update(base=base, secret=secret))
    monkeypatch.setattr("canvasarchive.web.save_settings", lambda s: None)
    return saved


def test_sign_in_window_keeps_what_canvas_accepted(kept, tmp_path):
    windows = FakeWindows(cookies=[("canvas_session", "S", "lms.school.edu"), ("_csrf_token", "C", "lms.school.edu")])
    app = App(Settings(archive_dir=str(tmp_path)), windows=windows, verify=lambda b, s: True)
    assert app.start_sign_in("lms.school.edu") == {"ok": True}
    assert windows.opened == ["https://lms.school.edu/login"]
    assert kept == {"base": "https://lms.school.edu", "secret": "cookies canvas_session=S; _csrf_token=C"}
    assert app.state()["signin"]["state"] == "done"


def test_closing_the_sign_in_window_says_so_and_keeps_nothing(kept, tmp_path):
    app = App(Settings(archive_dir=str(tmp_path)), windows=FakeWindows(cookies=None), verify=lambda b, s: True)
    app.start_sign_in("lms.school.edu")
    assert kept == {}
    assert app.state()["signin"] == {"state": "failed",
                                     "message": "The sign-in window was closed before you finished signing in."}


def test_without_a_window_the_page_offers_the_other_ways(kept, tmp_path):
    app = App(Settings(archive_dir=str(tmp_path)))
    assert "other ways" in app.start_sign_in("lms.school.edu")["error"]
    assert app.state()["window"] is False
    assert "path" in app.choose_folder()["error"]


def test_copied_cookies_are_checked_with_canvas_before_they_are_kept(kept, tmp_path):
    accept = {"ok": False}
    app = App(Settings(archive_dir=str(tmp_path)), verify=lambda b, s: accept["ok"])
    assert "both cookies" in app.login("lms.school.edu", canvas_session="S")["error"]
    assert "didn't accept" in app.login("lms.school.edu", canvas_session="S", csrf_token="C")["error"]
    assert kept == {}
    accept["ok"] = True
    assert app.login("lms.school.edu", canvas_session="S", csrf_token="C") == {"ok": True, "until": ""}
    assert kept["secret"] == "cookies canvas_session=S; _csrf_token=C"


def test_setup_keeps_the_folder_and_is_then_done(kept, tmp_path):
    app = App(Settings(archive_dir=str(tmp_path / "default")))
    assert app.state()["setup_done"] is False
    assert "full path" in app.finish_setup("relative/folder")["error"]
    (tmp_path / "a-file").write_text("x")
    assert "is a file" in app.finish_setup(str(tmp_path / "a-file"))["error"]
    assert app.finish_setup(str(tmp_path / "new" / "Archive")) == {"ok": True}
    assert (tmp_path / "new" / "Archive").is_dir()
    assert app.state()["setup_done"] is True


def test_a_chosen_folder_with_other_files_gets_an_archive_folder_inside(tmp_path):
    (tmp_path / "Documents").mkdir()
    (tmp_path / "Documents" / "essay.docx").write_text("x")
    (tmp_path / "Empty").mkdir()
    app = App(Settings(archive_dir=str(tmp_path)), windows=FakeWindows(folder=str(tmp_path / "Documents")))
    assert app.choose_folder() == {"path": str(tmp_path / "Documents" / "CanvasArchive")}
    app.windows = FakeWindows(folder=str(tmp_path / "Empty"))
    assert app.choose_folder() == {"path": str(tmp_path / "Empty")}
    app.windows = FakeWindows(folder=None)
    assert app.choose_folder() == {"cancelled": True}


def test_an_expired_sign_in_stops_the_sync_and_asks_to_sign_in_again(running, kept):
    app, url, fake = running
    fake.signed_out = True
    app.start_sync(None, wait=True)
    state = app.state()
    assert state["signed_out"] is True
    assert state["job"]["message"] == "Canvas has signed you out, so the sync stopped. Sign in again to carry on."
    assert state["courses"] == []
    app._verify = lambda b, s: True
    assert app.login("lms.school.edu", token="new") == {"ok": True, "until": ""}
    assert app.state()["signed_out"] is False



def test_a_browser_sign_in_is_swapped_for_a_120_day_key_and_sign_out_removes_it(kept, tmp_path, monkeypatch):
    from canvasarchive.signin import LongSignIn
    revoked = []
    windows = FakeWindows(cookies=[("canvas_session", "S", "lms.school.edu"), ("_csrf_token", "C", "lms.school.edu")])
    app = App(Settings(archive_dir=str(tmp_path)), windows=windows, verify=lambda b, s: True,
              long_sign_in=lambda base, secret: LongSignIn("1~LONG", 77, "2027-03-31T00:00:00Z"),
              revoke=lambda base, token, token_id: revoked.append((token, token_id)) or True)
    app.start_sign_in("lms.school.edu")
    assert kept["secret"] == "1~LONG"
    signin = app.state()["signin"]
    assert signin["state"] == "done" and "2027-03-31" in signin["message"] and "Approved Integrations" in signin["message"]

    monkeypatch.setattr(credentials, "load", lambda: ("https://lms.school.edu", "1~LONG"))
    monkeypatch.setattr(credentials, "delete", lambda: None)
    assert app.logout() == {"ok": True}
    assert revoked == [("1~LONG", 77)]
    assert app.settings.long_sign_in_id is None


def test_a_course_downloads_as_one_zip(running):
    import io
    import zipfile
    app, url, fake = running
    app.start_sync(None, wait=True)
    directory = app.state()["courses"][0]["directory"]
    status, body, headers = get(url + "/api/course-zip?dir=" + directory)
    assert status == 200 and headers["Content-Type"] == "application/zip"
    assert "attachment" in headers["Content-Disposition"]
    names = zipfile.ZipFile(io.BytesIO(body)).namelist()
    assert any(n.endswith("course.html") for n in names) and any(n.endswith("Slides.pdf") for n in names)
    # Only course folders: nothing else in the archive, and no escaping it.
    assert get(url + "/api/course-zip?dir=../..")[0] == 404
    assert get(url + "/api/course-zip?dir=archive.sqlite")[0] == 404



def test_the_sync_says_how_much_it_will_download(running):
    app, url, fake = running
    app.start_sync(None, wait=True)
    assert any("to download" in line for line in app.job.snapshot()["log"])


def _wait_for(predicate, seconds=20.0):
    import time
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if predicate():
            return True
        time.sleep(0.05)
    return False


def test_a_reviewed_sync_waits_for_start(running):
    app, url, fake = running
    app.start_sync(None, review=True)
    assert _wait_for(lambda: app.job.snapshot()["review"] is not None)
    review = app.job.snapshot()["review"]
    assert review["courses"] and review["new"] > 0 and "Start" in app.job.snapshot()["message"]
    assert app.job.snapshot()["running"]
    assert app.confirm() == {"ok": True}
    assert _wait_for(lambda: not app.job.snapshot()["running"])
    assert app.job.snapshot()["message"].startswith("Finished")
    assert app.confirm() == {"error": "No sync is waiting to start."}


def test_cancelling_the_review_saves_nothing(running):
    app, url, fake = running
    app.start_sync(None, review=True)
    assert _wait_for(lambda: app.job.snapshot()["review"] is not None)
    app.cancel()
    assert _wait_for(lambda: not app.job.snapshot()["running"])
    assert app.job.snapshot()["message"] == "Cancelled before anything was saved."
    assert app.job.snapshot()["review"] is None
    assert app.state()["courses"] == [] or all(not c.get("last_synced_at") for c in app.state()["courses"])


def test_pause_remembers_the_courses_and_resume_finishes_them(running, monkeypatch):
    app, url, fake = running
    monkeypatch.setattr("canvasarchive.web.save_settings", lambda s: None)
    assert app.pause() == {"error": "Nothing is syncing."}
    app.start_sync(None, review=True)              # held at the review: a sync we can pause
    assert _wait_for(lambda: app.job.snapshot()["review"] is not None)
    assert app.pause() == {"ok": True}
    assert _wait_for(lambda: not app.job.snapshot()["running"])
    paused = list(app.settings.paused_courses)
    assert paused
    assert app.resume() == {"ok": True}
    assert app.settings.paused_courses == []
    assert _wait_for(lambda: not app.job.snapshot()["running"])
    assert app.job.snapshot()["message"].startswith("Finished")
    assert app.resume() == {"error": "Nothing is paused."}


def test_saved_setups_switch_courses_and_settings(tmp_path, monkeypatch):
    monkeypatch.setattr("canvasarchive.web.save_settings", lambda s: None)
    app = App.__new__(App)
    app.settings = Settings(archive_dir=str(tmp_path), excluded_courses=[5], download_youtube=True)
    assert app.setups({"action": "save", "name": "Everything"})["setups"] == ["Everything"]
    app.settings.excluded_courses, app.settings.download_youtube = [5, 6, 7], False
    assert app.setups({"action": "save", "name": "Light"})["setups"] == ["Everything", "Light"]
    assert app.setups({"action": "use", "name": "Everything"}) == {"ok": True, "setups": ["Everything", "Light"]}
    assert app.settings.excluded_courses == [5] and app.settings.download_youtube is True
    assert app.setups({"action": "save", "name": "light"})["setups"] == ["Everything", "light"]   # replaces, any case
    assert "error" in app.setups({"action": "use", "name": "Nope"})
    assert app.setups({"action": "delete", "name": "Everything"})["setups"] == ["light"]


def test_your_own_module_names_shape_the_course_page(running, monkeypatch):
    app, url, fake = running
    monkeypatch.setattr("canvasarchive.web.save_settings", lambda s: None)
    app.start_sync(None, wait=True)
    course = app.state()["courses"][0]
    mod = app.modules(course["canvas_id"])["modules"][0]
    r = app.arrange_modules({"course_id": course["canvas_id"], "order": [mod["key"]],
                             "names": {mod["key"]: "Start here"}})
    assert "Wrote" in r["message"]
    assert app.modules(course["canvas_id"])["modules"][0]["name"] == "Start here"
    from pathlib import Path
    pages = list(Path(app.settings.archive_dir).expanduser().glob("courses/*/course.html"))
    assert any("Start here" in p.read_text(encoding="utf-8") for p in pages)
    app.arrange_modules({"course_id": course["canvas_id"], "order": [], "names": {}})
    assert str(course["canvas_id"]) not in app.settings.module_arrangements
    assert "error" in app.arrange_modules({"course_id": "x"})


def test_your_module_order_comes_first_then_new_modules_by_position():
    from canvasarchive.exporter import arrange_modules
    mods = [{"key": "10", "position": 1}, {"key": "20", "position": 2},
            {"key": "30", "position": 3}, {"key": "40", "position": 0}]
    assert [m["key"] for m in arrange_modules(mods, ["30", "10", "99"])] == ["30", "10", "40", "20"]
    assert [m["key"] for m in arrange_modules(mods, [])] == ["40", "10", "20", "30"]


def test_new_quizzes_are_labelled_and_keep_their_instructions(running):
    app, url, fake = running
    base = dict(fake.assignments[0], submission=None, submission_types=["external_tool"],
                is_quiz_lti_assignment=True, description="<p>Covers weeks 1-3.</p>")
    fake.assignments += [dict(base, id="61", name="Quiz 1", html_url=fake.base + "/courses/7/assignments/61"),
                         dict(base, id="62", name="Quiz 2", html_url=fake.base + "/courses/7/assignments/62")]
    fake.new_quizzes["61"] = {"id": "61", "title": "Quiz 1", "instructions": "<p>Open book, 30 minutes.</p>"}
    app.start_sync(None, wait=True)
    assert app.job.snapshot()["message"].startswith("Finished")      # a refused quiz isn't a sign-out
    from pathlib import Path
    pages = {p.name: p.read_text(encoding="utf-8")
             for p in Path(app.settings.archive_dir).expanduser().glob("courses/*/assignments/*.html")}
    quiz1, quiz2, essay = pages["61.html"], pages["62.html"], pages["50.html"]
    assert "Canvas New Quiz." in quiz1 and "Open book, 30 minutes." in quiz1 and "Covers weeks 1-3." in quiz1
    assert "Canvas New Quiz." in quiz2 and "Quiz instructions" not in quiz2
    assert "Canvas New Quiz." not in essay
