"""Resuming a large download that was cut off, instead of starting again."""

import httpx
import pytest

from canvasarchive import resume

BODY = bytes(range(256)) * 400          # 102,400 bytes
ETAG = '"v1"'


class Server:
    """Serves BODY; can cut the connection after `cut` bytes, and honours
    Range + If-Range the way S3/CloudFront do."""

    def __init__(self, etag=ETAG, cut=None):
        self.etag, self.cut, self.ranges = etag, cut, []

    def handler(self, req: httpx.Request) -> httpx.Response:
        start = 0
        rng, if_range = req.headers.get("range"), req.headers.get("if-range")
        self.ranges.append(rng)
        if rng and if_range == self.etag:
            start = int(rng.split("=")[1].rstrip("-"))
        body = BODY[start:]
        cut = self.cut
        self.cut = None   # only the first request is cut off

        def chunks():
            sent = 0
            for i in range(0, len(body), 8192):
                piece = body[i:i + 8192]
                if cut is not None and sent + len(piece) > cut:
                    yield piece[: cut - sent]
                    raise httpx.ReadError("connection reset")
                sent += len(piece)
                yield piece

        headers = {"etag": self.etag, "content-length": str(len(body))}
        if start:
            headers["content-range"] = f"bytes {start}-{len(BODY) - 1}/{len(BODY)}"
            return httpx.Response(206, headers=headers, stream=_Stream(chunks()))
        return httpx.Response(200, headers=headers, stream=_Stream(chunks()))


class _Stream(httpx.SyncByteStream):
    def __init__(self, it):
        self.it = it

    def __iter__(self):
        yield from self.it


def http(server):
    return httpx.Client(transport=httpx.MockTransport(server.handler))


def test_a_cut_off_download_continues_where_it_stopped(tmp_path):
    server = Server(cut=50_000)
    dest = tmp_path / "Lecture 1.mp4"
    with pytest.raises(httpx.ReadError):
        resume.download(http(server), "https://cdn/x.mp4?sig=1", dest)
    assert not dest.exists()
    assert resume.partial_size(dest) == 50_000

    # The next sync has a freshly signed URL for the same file.
    resume.download(http(server), "https://cdn/x.mp4?sig=2", dest)
    assert dest.read_bytes() == BODY
    assert server.ranges == [None, "bytes=50000-"]
    assert resume.partial_size(dest) == 0          # nothing left behind


def test_a_changed_file_starts_again(tmp_path):
    server = Server(cut=50_000)
    dest = tmp_path / "Lecture 1.mp4"
    with pytest.raises(httpx.ReadError):
        resume.download(http(server), "https://cdn/x.mp4", dest)
    server.etag = '"v2"'                               # re-uploaded since
    resume.download(http(server), "https://cdn/x.mp4", dest)
    assert dest.read_bytes() == BODY                   # whole file, not old half + new half


def test_without_a_version_tag_nothing_is_resumed(tmp_path):
    server = Server(etag="", cut=50_000)
    dest = tmp_path / "v.mp4"
    with pytest.raises(httpx.ReadError):
        resume.download(http(server), "https://cdn/x.mp4", dest)
    resume.download(http(server), "https://cdn/x.mp4", dest)
    assert dest.read_bytes() == BODY
    assert server.ranges == [None, None]


def test_stale_partials_are_found_for_cleanup(tmp_path):
    keep = tmp_path / ".a.mp4.part"
    keep.write_bytes(b"x")
    (tmp_path / ".a.mp4.part.etag").write_text('"v1"')
    lone = tmp_path / ".b.pdf.part"
    lone.write_bytes(b"x")
    assert resume.unresumable_partials(tmp_path) == [lone]
