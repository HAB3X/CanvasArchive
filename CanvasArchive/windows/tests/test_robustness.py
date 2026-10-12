"""Hostile / malformed input: nothing may crash, and unchanged bytes stay unchanged."""

import random

import httpx
import pytest

from canvasarchive import html_scan as hs
from canvasarchive.media import MediaDetector
from canvasarchive.references import CanvasReferenceResolver
from tests.fakecanvas import FakeCanvas
from tests.test_engine import build

TOKENS = ["<", ">", "</", "/>", "<a ", "<img ", "<iframe ", "<script>", "</script>", "<style>",
          "<!--", "-->", "<![CDATA[", "]]>", "src=", "href=", "style=", "srcset=", '"', "'", "=",
          "&amp;", "&#x41;", "&bogus;", "&", "url(", ")", " ", "\n", "x", "files/12", "/courses/9/",
          "$CANVAS_OBJECT_REFERENCE$", "‮", "\x00", "é", "😀", "%", "%zz", "#", "?"]


def soup(rng: random.Random, n: int) -> str:
    return "".join(rng.choice(TOKENS) for _ in range(n))


@pytest.mark.parametrize("seed", range(60))
def test_scanner_never_crashes_and_preserves_bytes(seed):
    rng = random.Random(seed)
    html = soup(rng, rng.randint(1, 120))
    assert hs.rewrite_attributes(html, lambda *a: None) == html     # identity is byte-exact
    hs.scan_tags(html)
    MediaDetector("lms.example.edu").matches(html)
    res = CanvasReferenceResolver("lms.example.edu", 9)
    out = hs.rewrite_attributes(html, lambda t, a, v: (
        (r := res.resolve(v, t, a)) and r.rewritten_target) or None)
    assert isinstance(out, str)
    hs.repair_double_encoded_utf8(html)
    hs.ensuring_utf8_charset(html)


def test_resolver_handles_hostile_values():
    r = CanvasReferenceResolver("lms.example.edu", 9)
    for v in ["", " ", "http://", "https://[::1", "//", "///", "$", "$$", "$X$", "%", "%%%", "\x00",
              "a" * 5000, "https://lms.example.edu/files/99999999999999999999999/download",
              "/courses//files//", "files/", "../../../etc/passwd", "file:///etc/passwd",
              "https://user:pass@lms.example.edu/files/1", "https://lms.example.edu:99999/files/1"]:
        r.resolve(v, "a", "href")        # must not raise


def test_engine_survives_null_and_missing_fields(tmp_path):
    fake = FakeCanvas()
    fake.pages = {"nul": {"url": "nul", "page_id": None, "title": None, "body": None,
                          "updated_at": None}}
    fake.assignments = [{"id": "50", "name": None, "description": None, "updated_at": None,
                         "submission": {"attachments": [{"id": None}, "junk"]},
                         "rubric": [{"id": None}], "all_dates": [None]}]
    fake.files = [{"id": "70", "display_name": None, "filename": None, "folder_id": None,
                   "size": None, "url": None, "md5": None}]
    fake.topics = [{"id": "30", "title": None, "message": None, "attachments": "nonsense"}]
    fake.announcements = []
    fake.items = [{"id": "900", "title": None, "type": None, "position": None}]
    fake.quizzes = [{"id": "60", "title": None, "question_count": None}]
    _, engine, layout, store, index = build(tmp_path, fake)
    summary = engine.run(course_ids=[7])
    assert summary.finished_at is not None            # completed rather than raising
    assert store.record(7, "page", "nul") is not None


def test_engine_survives_total_api_failure(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.client._http = httpx.Client(transport=httpx.MockTransport(lambda r: httpx.Response(500)))
    engine.client.max_retries = 0
    summary = engine.run(course_ids=[7])
    assert summary.failures and summary.finished_at is not None


def test_html_with_huge_attribute_is_linear_enough():
    import time
    big = '<a href="' + "x" * 2_000_000 + '">t</a>' + "<p>" * 50_000
    t0 = time.time()
    hs.rewrite_attributes(big, lambda *a: None)
    hs.scan_tags(big)
    assert time.time() - t0 < 10
