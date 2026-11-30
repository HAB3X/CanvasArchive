"""The window bridge, driven by a fake pywebview (no real window opens)."""

import threading
from http.cookies import SimpleCookie

from canvasarchive import desktop
from canvasarchive.signin import SignInWatcher

BASE = "https://lms.school.edu"


def cookie(name, value, domain):
    jar = SimpleCookie()
    jar[name] = value
    jar[name]["domain"] = domain
    return jar


class FakeEvent:
    def __init__(self):
        self.handlers = []

    def __iadd__(self, fn):
        self.handlers.append(fn)
        return self


class FakeWindow:
    def __init__(self, pages):
        self.pages = list(pages)   # (url, cookies) per poll; the last one repeats
        self.events = type("Events", (), {})()
        self.events.closed = FakeEvent()
        self.destroyed = threading.Event()

    def _now(self):
        return self.pages.pop(0) if len(self.pages) > 1 else self.pages[0]

    def get_current_url(self):
        self._page = self._now()
        return self._page[0]

    def get_cookies(self):
        return self._page[1]

    def destroy(self):
        self.destroyed.set()

    def close_by_user(self):
        for fn in self.events.closed.handlers:
            fn()


class FakeWebview:
    def __init__(self, window):
        self.window, self.created = window, []

    def create_window(self, title, url, **_):
        self.created.append((title, url))
        return self.window


def run_sign_in(window, monkeypatch, verify=lambda b, s: True):
    monkeypatch.setattr(desktop, "POLL_SECONDS", 0.01)
    reports, finished = [], threading.Event()

    def report(state, message, secret):
        reports.append((state, message, secret))
        if state != "waiting":
            finished.set()

    fake = FakeWebview(window)
    desktop.WindowBridge(fake).open_sign_in(SignInWatcher(BASE, verify=verify), report)
    return fake, reports, finished


def test_the_window_closes_itself_once_canvas_accepts_the_sign_in(monkeypatch):
    window = FakeWindow([(BASE + "/login/saml", []),
                         ("https://login.microsoftonline.com/x", [cookie("ESTSAUTH", "sso", "login.microsoftonline.com")]),
                         (BASE + "/", [cookie("canvas_session", "S", "lms.school.edu"),
                                       cookie("_csrf_token", "C", "lms.school.edu")])])
    fake, reports, finished = run_sign_in(window, monkeypatch)
    assert finished.wait(5)
    assert fake.created == [("Sign in to Canvas", BASE + "/login")]
    assert reports == [("done", "", "cookies canvas_session=S; _csrf_token=C")]
    assert window.destroyed.is_set()


def test_closing_the_window_early_is_reported(monkeypatch):
    window = FakeWindow([(BASE + "/login/saml", [])])
    _, reports, finished = run_sign_in(window, monkeypatch)
    window.close_by_user()
    assert finished.wait(5)
    assert reports[-1] == ("failed", desktop.CLOSED_EARLY, None)


def test_network_trouble_keeps_waiting_and_says_why(monkeypatch):
    calls = {"n": 0}

    def flaky(base, secret):
        calls["n"] += 1
        if calls["n"] == 1:
            raise OSError("offline")
        return True

    window = FakeWindow([(BASE + "/", [cookie("canvas_session", "S", "lms.school.edu")])])
    _, reports, finished = run_sign_in(window, monkeypatch, verify=flaky)
    assert finished.wait(5)
    assert reports[0][0] == "waiting" and "Couldn't reach Canvas" in reports[0][1]
    assert reports[-1][0] == "done"
