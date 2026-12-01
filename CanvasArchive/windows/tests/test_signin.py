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

    transport = httpx.MockTransport(handler)
    assert signin.verify_with_canvas(BASE, "cookies canvas_session=good", transport) is True
    assert signin.verify_with_canvas(BASE, "cookies canvas_session=old", transport) is False


# ------------------------------------------------- a 120-day key from the session
COOKIES = "cookies canvas_session=S; _csrf_token=ab%2Bc%3D%3D"


def canvas_tokens(answer):
    """A Canvas that issues tokens per `answer(request)`; records requests."""
    seen = []

    def handler(req):
        seen.append(req)
        if req.url.path == "/api/v1/users/self/tokens":
            return answer(req)
        if req.url.path == "/api/v1/users/self":
            ok = req.headers.get("authorization") == "Bearer 1~LONG"
            return httpx.Response(200 if ok else 401, json={"id": 1})
        return httpx.Response(404)
    return handler, seen


def test_a_signed_in_session_gets_a_120_day_key(monkeypatch):
    handler, seen = canvas_tokens(lambda req: httpx.Response(
        200, json={"id": 77, "visible_token": "1~LONG", "expires_at": "2027-03-31T00:00:00Z"}))
    key = signin.request_long_sign_in(BASE, COOKIES, transport=httpx.MockTransport(handler))
    assert key == signin.LongSignIn(token="1~LONG", token_id=77, expires_at="2027-03-31T00:00:00Z")
    post = seen[0]
    assert post.method == "POST"
    assert post.headers["x-csrf-token"] == "ab+c=="              # decoded, as Canvas's own page sends it
    assert "canvas_session=S" in post.headers["cookie"]
    form = dict(x.split("=", 1) for x in post.content.decode().split("&"))
    assert form["token%5Bpurpose%5D"].startswith("CanvasArchive")
    assert "token%5Bexpires_at%5D" in form


def test_no_key_means_keep_the_session(monkeypatch):
    for answer in (lambda r: httpx.Response(401, json={"status": "unauthorized"}),           # students may not
                   lambda r: httpx.Response(302, headers={"location": BASE + "/login"}),     # remember-me session
                   lambda r: httpx.Response(200, json={"id": 1}),                           # no token in the reply
                   lambda r: httpx.Response(200, json={"id": 1, "visible_token": "1~BAD"})):  # one Canvas won't accept
        handler, _ = canvas_tokens(answer)
        assert signin.request_long_sign_in(BASE, COOKIES, transport=httpx.MockTransport(handler)) is None
    # Not a cookie sign-in at all (a token typed by hand): nothing to swap.
    assert signin.request_long_sign_in(BASE, "1~TYPED", transport=httpx.MockTransport(lambda r: httpx.Response(500))) is None
