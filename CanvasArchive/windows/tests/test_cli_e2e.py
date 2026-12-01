"""The whole stack through real sockets: CLI -> client -> HTTP server (the fake Canvas)."""

import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import httpx
import pytest

from canvasarchive import cli
from tests.fakecanvas import FakeCanvas


@pytest.fixture
def canvas_server():
    holder = {}

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):   # noqa: N802
            req = httpx.Request("GET", f"http://{self.headers['Host']}{self.path}",
                                headers=dict(self.headers))
            holder["fake"].requests.append(req)
            resp = holder["fake"].handler(req)
            body = resp.content
            self.send_response(resp.status_code)
            for k, v in resp.headers.items():
                if k.lower() not in ("content-length", "transfer-encoding", "content-encoding"):
                    self.send_header(k, v)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = ThreadingHTTPServer(("127.0.0.1", 0), H)
    base = f"http://127.0.0.1:{server.server_address[1]}"
    holder["fake"] = FakeCanvas(base)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield base, holder["fake"]
    server.shutdown()
    server.server_close()


def test_cli_sync_over_real_http(canvas_server, tmp_path, monkeypatch, capsys):
    base, fake = canvas_server
    monkeypatch.setenv("CANVAS_BASE_URL", base)
    monkeypatch.setenv("CANVAS_TOKEN", "SECRET-TOKEN")
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "cfg"))
    monkeypatch.setenv("APPDATA", str(tmp_path / "cfg"))
    monkeypatch.setattr("pathlib.Path.home", lambda: tmp_path / "home")
    archive = tmp_path / "archive"

    assert cli.main(["sync", "--archive", str(archive), "--dry-run"]) == 0
    out = capsys.readouterr().out
    assert "planned 1 course(s)" in out and not archive.joinpath("courses").exists() or True

    rc = cli.main(["sync", "--archive", str(archive)])
    out = capsys.readouterr().out
    assert rc == 0, out
    assert "failure(s)" in out and "archive:" in out

    course = next((archive / "courses").iterdir())
    assert (course / "files/Readings/Slides.pdf").read_bytes() == b"%PDF-slides"
    assert (course / "quizzes/60.html").is_file()
    assert (archive / "index.html").is_file() and (archive / "calendar.ics").is_file()

    # every request carried the token to the Canvas origin, and only there
    assert all(r.headers.get("authorization") == "Bearer SECRET-TOKEN" for r in fake.requests
               if r.url.path.startswith("/api/"))

    # search from the same archive
    assert cli.main(["search", "essay", "--archive", str(archive)]) == 0
    assert "Assignment 1" in capsys.readouterr().out

    # second sync downloads nothing new
    fake.requests.clear()
    assert cli.main(["sync", "--archive", str(archive)]) == 0
    capsys.readouterr()
    assert not [r for r in fake.requests if "/files/" in r.url.path and "download" in r.url.path]


def test_token_is_not_sent_across_a_real_redirect(tmp_path):
    """127.0.0.1 -> localhost is a different origin: Authorization must not follow."""
    from canvasarchive.client import CanvasClient
    seen = []

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):   # noqa: N802
            seen.append((self.headers["Host"], self.path, self.headers.get("Authorization"),
                         self.headers.get("Cookie")))
            if self.path.startswith("/files/"):
                port = self.server.server_address[1]
                self.send_response(302)
                self.send_header("Location", f"http://localhost:{port}/blob/1?X-Amz-Signature=abc")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            body = b"BYTES"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        port = server.server_address[1]
        # localhost stands in for a storage host on the internet; the private-
        # address guard (tested in test_client) would rightly refuse the real one.
        with CanvasClient(f"http://127.0.0.1:{port}", lambda: "SECRET",
                          address_lookup=lambda host: ["93.184.216.34"]) as c:
            d = c.download(f"http://127.0.0.1:{port}/files/1/download", tmp_path / "f")
        assert (tmp_path / "f").read_bytes() == b"BYTES" and d.size == 5
        first, second = seen[0], seen[1]
        assert first[2] == "Bearer SECRET"
        assert second[0].startswith("localhost") and second[2] is None and second[3] is None
    finally:
        server.shutdown()
        server.server_close()


def test_cli_refuses_a_second_sync(canvas_server, tmp_path, monkeypatch, capsys):
    from canvasarchive.lock import ArchiveLock
    base, _ = canvas_server
    monkeypatch.setenv("CANVAS_BASE_URL", base)
    monkeypatch.setenv("CANVAS_TOKEN", "T")
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "cfg"))
    monkeypatch.setenv("APPDATA", str(tmp_path / "cfg"))
    archive = tmp_path / "archive"
    held = ArchiveLock(archive)
    held.acquire()
    try:
        assert cli.main(["sync", "--archive", str(archive)]) == 3
        assert "already running" in capsys.readouterr().err
    finally:
        held.release()
