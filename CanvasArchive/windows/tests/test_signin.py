import httpx
import pytest

from canvasarchive import canvas_url, signin
from canvasarchive.client import auth_headers

HOST = "lms.school.edu"
BASE = f"https://{HOST}"
SIGNED_IN = [("canvas_session", "S1", HOST), ("_csrf_token", "C1", HOST),
             ("ESTSAUTH", "sso", "login.microsoftonline.com"), ("lb", "x", ".school.edu")]


@pytest.mark.parametrize("text,expected", [
    ("lms.school.edu", BASE),
    ("  https://LMS.school.edu/courses/12?x=1 ", BASE),
    ("lms.school.edu:8443", BASE + ":8443"),
])
def test_canvas_url_accepts_what_students_type(text, expected):
    assert canvas_url.parse(text) == expected


@pytest.mark.parametrize("text,message", [
    ("", canvas_url.EMPTY), ("https://", canvas_url.EMPTY),
    ("http://lms.school.edu", canvas_url.NOT_HTTPS),
    ("Griffith", canvas_url.NOT_AN_ADDRESS), ("my school.edu", canvas_url.NOT_AN_ADDRESS),
])
def test_canvas_url_explains_a_refusal(text, message):
    with pytest.raises(canvas_url.CanvasURLProblem, match=message[:20]):
        canvas_url.parse(text)


def test_only_the_cookies_canvas_would_receive_are_kept():
    assert signin.canvas_cookies(SIGNED_IN, HOST) == {"canvas_session": "S1", "_csrf_token": "C1", "lb": "x"}


def test_login_pages_and_other_hosts_are_not_signed_in():
    assert not signin.is_signed_in_page(f"{BASE}/login/saml", HOST)
    assert not signin.is_signed_in_page("https://login.microsoftonline.com/x", HOST)
    assert not signin.is_signed_in_page(None, HOST)
    assert signin.is_signed_in_page(f"{BASE}/?login_success=1", HOST)


def test_watcher_returns_the_credential_once_canvas_accepts_it():
    asked = []
    w = signin.SignInWatcher(BASE, verify=lambda base, secret: asked.append(secret) or True)
    assert w.check(f"{BASE}/login/canvas", SIGNED_IN) is None   # still on the form
    assert asked == []
    secret = w.check(f"{BASE}/", SIGNED_IN)
    assert secret is not None and len(asked) == 1
    headers = auth_headers(secret)
    assert headers["Cookie"] == "canvas_session=S1; _csrf_token=C1; lb=x"
    assert headers["X-CSRF-Token"] == "C1"


def test_watcher_waits_for_the_session_cookie_and_asks_once_per_refused_set():
    asked = []
    w = signin.SignInWatcher(BASE, verify=lambda base, secret: asked.append(secret) and False)
    assert w.check(f"{BASE}/", [("_csrf_token", "C1", HOST)]) is None
    assert asked == []
    assert w.check(f"{BASE}/", SIGNED_IN) is None
    assert w.check(f"{BASE}/", SIGNED_IN) is None
    assert len(asked) == 1


def test_verify_with_canvas_distinguishes_refused_from_accepted(monkeypatch):
    def handler(request: httpx.Request) -> httpx.Response:
        if "canvas_session=good" in request.headers.get("Cookie", ""):
            return httpx.Response(200, json={"id": 1})
        # What Canvas really answers for a session it no longer accepts.
        return httpx.Response(401, json={"status": "unauthenticated",
                                         "errors": [{"message": "user authorization required"}]})

    real_client = signin.CanvasClient
    monkeypatch.setattr(signin, "CanvasClient",
                        lambda *a, **k: real_client(*a, transport=httpx.MockTransport(handler), **k))
    assert signin.verify_with_canvas(BASE, "cookies canvas_session=good") is True
    assert signin.verify_with_canvas(BASE, "cookies canvas_session=old") is False
