import httpx
import pytest

from canvasarchive.client import (
    BlockedAddressError, CanvasClient, NotFoundError, SignedOutError, UnauthorizedError,
    is_canvas_origin, is_known_storage_host, non_public_address,
)
from canvasarchive.ratelimit import RateLimiter

BASE = "https://lms.example.edu"


def client(handler, **kw):
    rl = RateLimiter(sleeper=lambda s: None, jitter=lambda: 0.0)
    return CanvasClient(BASE, lambda: "SECRET", rate_limiter=rl,
                        transport=httpx.MockTransport(handler), **kw)


def test_bearer_header_and_per_page():
    seen = []

    def h(req):
        seen.append(req)
        return httpx.Response(200, json=[{"id": 1}])

    with client(h) as c:
        assert list(c.paginate("courses")) == [{"id": 1}]
    assert seen[0].headers["authorization"] == "Bearer SECRET"
    assert seen[0].url.params["per_page"] == "100"
    assert seen[0].url.path == "/api/v1/courses"


def test_pagination_follows_link_next_only():
    def h(req):
        page = req.url.params.get("page", "1")
        if page == "1":
            nxt = f'<{BASE}/api/v1/courses?page=2>; rel="next"'
            return httpx.Response(200, json=[{"id": 1}], headers={"Link": nxt})
        return httpx.Response(200, json=[{"id": 2}])

    with client(h) as c:
        assert [x["id"] for x in c.paginate("courses")] == [1, 2]


def test_auth_stripped_on_cross_origin_redirect(tmp_path):
    seen = []

    def h(req):
        seen.append(req)
        if req.url.host == "lms.example.edu":
            return httpx.Response(302, headers={
                "Location": "https://bucket.s3.amazonaws.com/f?X-Amz-Signature=abc"})
        return httpx.Response(200, content=b"hello", headers={"ETag": '"e1"'})

    dest = tmp_path / "f.bin"
    with client(h) as c:
        d = c.download("courses/1/files/9/download", dest)
    assert seen[0].headers["authorization"] == "Bearer SECRET"
    assert "authorization" not in seen[1].headers
    assert "cookie" not in seen[1].headers
    assert dest.read_bytes() == b"hello"
    assert d.size == 5 and d.etag == '"e1"'
    assert d.sha256 == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    assert not (tmp_path / "f.bin.part").exists()


def test_same_instructure_shard_keeps_auth(tmp_path):
    assert is_canvas_origin("school.instructure.com", "school.instructure.com")
    assert is_canvas_origin("school.beta.instructure.com", "school.instructure.com")
    assert not is_canvas_origin("other.instructure.com", "school.instructure.com")
    assert not is_canvas_origin("evil.example.com", "school.instructure.com")
    assert is_known_storage_host("x.s3.amazonaws.com")


def test_429_is_retried_then_succeeds():
    calls = {"n": 0}

    def h(req):
        calls["n"] += 1
        if calls["n"] == 1:
            return httpx.Response(429, headers={"Retry-After": "1"})
        return httpx.Response(200, json={"ok": True})

    with client(h) as c:
        assert c.get_json("users/self") == {"ok": True}
    assert calls["n"] == 2


def test_5xx_retried_and_gives_up():
    def h(req):
        return httpx.Response(503)

    with client(h, max_retries=2) as c:
        with pytest.raises(Exception) as e:
            c.get_json("x")
    assert "503" in str(e.value)


def test_401_and_plain_403_are_unauthorized_but_rate_limit_403_is_not():
    with client(lambda r: httpx.Response(401)) as c:
        with pytest.raises(UnauthorizedError):
            c.get_json("x")
    with client(lambda r: httpx.Response(403, text="user not authorized")) as c:
        with pytest.raises(UnauthorizedError):
            c.get_json("x")
    n = {"i": 0}

    def h(req):
        n["i"] += 1
        if n["i"] == 1:
            return httpx.Response(403, text="403 Forbidden (Rate Limit Exceeded)")
        return httpx.Response(200, json={"ok": 1})

    with client(h) as c:
        assert c.get_json("x") == {"ok": 1}


def test_404():
    with client(lambda r: httpx.Response(404)) as c:
        with pytest.raises(NotFoundError):
            c.get_json("nope")


def test_rejects_bad_base_url():
    with pytest.raises(ValueError):
        CanvasClient("not a url", lambda: "t")


def test_cookie_sign_in_sends_session_and_csrf_only_to_canvas(tmp_path):
    from canvasarchive.client import auth_headers, cookie_secret
    secret = cookie_secret("SESSION", "CSRF%2B1")
    assert auth_headers(secret) == {"Cookie": "canvas_session=SESSION; _csrf_token=CSRF%2B1",
                                    "X-CSRF-Token": "CSRF%2B1"}
    assert auth_headers("TOKEN") == {"Authorization": "Bearer TOKEN"}

    seen = {}

    def handler(req):
        seen[req.url.host] = dict(req.headers)
        if req.url.host == "lms.example.edu":
            return httpx.Response(302, headers={"location": "https://bucket.s3.amazonaws.com/f.bin?sig=x"})
        return httpx.Response(200, content=b"DATA")

    c = client(handler)
    c._token = lambda: secret
    c.download(BASE + "/files/1/download", tmp_path / "f.bin")
    canvas, s3 = seen["lms.example.edu"], seen["bucket.s3.amazonaws.com"]
    assert canvas["cookie"] == "canvas_session=SESSION; _csrf_token=CSRF%2B1"
    assert canvas["x-csrf-token"] == "CSRF%2B1" and "authorization" not in canvas
    assert "cookie" not in s3 and "x-csrf-token" not in s3 and "authorization" not in s3


def test_redact_hides_session_cookies():
    from canvasarchive.textutil import redact
    out = redact("Cookie: canvas_session=abc123; _csrf_token=def456")
    assert "abc123" not in out and "def456" not in out


UNAUTHENTICATED = {"status": "unauthenticated", "errors": [{"message": "user authorization required"}]}
NOT_AUTHORIZED = {"status": "unauthorized", "errors": [{"message": "user not authorized to perform that action"}]}


def test_an_expired_sign_in_is_told_apart_from_a_hidden_area():
    # Canvas answers 401 for both; only the reply says which.
    with client(lambda r: httpx.Response(401, json=NOT_AUTHORIZED)) as c:
        with pytest.raises(UnauthorizedError):
            c.get_json("x")
        assert c.signed_out is False
    for body in (UNAUTHENTICATED, {"errors": [{"message": "Invalid access token."}]},
                 {"errors": [{"message": "Expired access token."}]}):
        with client(lambda r, b=body: httpx.Response(401, json=b)) as c:
            with pytest.raises(SignedOutError):
                c.get_json("x")
            assert c.signed_out is True


def test_once_signed_out_no_further_request_is_sent():
    sent = []

    def h(req):
        sent.append(req.url.path)
        return httpx.Response(401, json=UNAUTHENTICATED)

    with client(h) as c:
        with pytest.raises(SignedOutError):
            c.get_json("courses")
        with pytest.raises(SignedOutError):
            c.get_json("courses/7")
    assert sent == ["/api/v1/courses"]


def test_a_login_page_where_json_was_expected_means_signed_out():
    with client(lambda r: httpx.Response(200, html="<html><form id='login_form'>")) as c:
        with pytest.raises(SignedOutError):
            c.get_json("courses")


def test_non_public_addresses_are_recognised():
    fixed = {"router.home": ["192.168.1.1"], "me": ["127.0.0.1"], "cg": ["100.64.0.9"],
             "v6": ["fe80::1"], "cdn.example.com": ["93.184.216.34"], "mixed": ["93.184.216.34", "10.0.0.2"]}
    look = fixed.__getitem__
    assert non_public_address("router.home", look) == "192.168.1.1"
    assert non_public_address("me", look) == "127.0.0.1"
    assert non_public_address("cg", look) == "100.64.0.9"
    assert non_public_address("v6", look) == "fe80::1"
    assert non_public_address("mixed", look) == "10.0.0.2"
    assert non_public_address("cdn.example.com", look) is None


def test_downloads_never_reach_the_home_network(tmp_path):
    """A page can embed any address. Fetching http://192.168.1.1/... would reach
    the student's router, so a non-Canvas host on a private address is refused,
    also when a public address redirects there."""
    addresses = {"cdn.example.com": ["93.184.216.34"], "router.home": ["192.168.1.1"],
                 "lms.example.edu": ["10.1.2.3"]}   # campus DNS may answer privately for Canvas itself
    sent = []

    def h(req):
        sent.append(req.url.host)
        if req.url.path == "/bounce":
            return httpx.Response(302, headers={"location": "http://router.home/admin"})
        return httpx.Response(200, content=b"ok")

    with client(h, address_lookup=addresses.__getitem__) as c:
        with pytest.raises(BlockedAddressError):
            c.download("http://router.home/cam.jpg", tmp_path / "a")
        with pytest.raises(BlockedAddressError):
            c.download("https://cdn.example.com/bounce", tmp_path / "b")
        assert c.download("https://cdn.example.com/pic.png", tmp_path / "c").size == 2
        assert c.download(BASE + "/files/1/download", tmp_path / "d").size == 2
    assert "router.home" not in sent
