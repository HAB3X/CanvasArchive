from canvasarchive.cookies_txt import cookies_for

FILE = "\n".join([
    "# Netscape HTTP Cookie File",
    "#HttpOnly_lms.example.edu\tFALSE\t/\tTRUE\t0\tcanvas_session\tsess-1",
    ".example.edu\tTRUE\t/\tTRUE\t1900000000\t_csrf_token\tcsrf%2B1",
    ".example.edu\tTRUE\t/\tTRUE\t1000\told_cookie\texpired",
    "other.edu\tFALSE\t/\tTRUE\t0\tcanvas_session\tsomeone-else",
    "lms.example.edu\tFALSE\t/\tTRUE\t0\tcanvas_session\tsess-2",
    "broken line",
])


def test_keeps_the_canvas_hosts_unexpired_cookies():
    got = cookies_for(FILE, "LMS.example.edu", now=1_800_000_000)
    assert got == {"_csrf_token": "csrf%2B1", "canvas_session": "sess-2"}
    assert cookies_for(FILE, "example.org", now=1_800_000_000) == {}


def test_signing_in_with_a_cookies_file(monkeypatch):
    from canvasarchive import web
    app = web.App.__new__(web.App)
    seen = {}
    app._verify = lambda base, secret: seen.setdefault("secret", secret) and True
    app._keep_sign_in = lambda base, secret: {"ok": True}
    assert app.login("https://lms.example.edu", cookies_txt=FILE) == {"ok": True}
    assert "canvas_session=sess-2" in seen["secret"] and "_csrf_token=csrf%2B1" in seen["secret"]
    assert "no canvas_session" in app.login("https://canvas.other.org", cookies_txt=FILE)["error"]
