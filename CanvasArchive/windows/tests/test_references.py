import pytest

from canvasarchive.references import (
    CanvasReferenceResolver, DefaultPathPlanner, FileNameHint, ImageStrategy, Kind,
    sanitize_component,
)

HOST = "school.instructure.com"


def res(policy=ImageStrategy.LOCALIZE_ALL, index=None):
    return CanvasReferenceResolver(HOST, 9, remote_asset_policy=policy, file_index=index or {})


def test_untouchable_references():
    r = res()
    for v in ["", "  ", "#top", "mailto:a@b.c", "tel:1", "javascript:void(0)", "data:image/png;base64,xx"]:
        assert r.resolve(v, "a", "href") is None


def test_bare_file_link_by_id():
    out = res().resolve("/files/123/download?verifier=abc", "a", "href")
    assert out.is_internal and out.ref.canvas_file_id == 123
    assert out.ref.kind == Kind.FILE
    assert out.rewritten_target == "files/by-id/123"


def test_file_uses_index_name_and_folder():
    idx = {123: FileNameHint("Reading 1.pdf", "course files/Unit 1/Readings")}
    out = res(index=idx).resolve("https://school.instructure.com/courses/9/files/123/preview?wrap=1",
                                 "a", "href")
    assert out.rewritten_target == "files/Unit 1/Readings/Reading 1.pdf"
    assert out.ref.canvas_file_id == 123


def test_image_context_makes_image_kind():
    out = res().resolve("/courses/9/files/5/preview", "img", "src")
    assert out.ref.kind == Kind.IMAGE


@pytest.mark.parametrize("value,expected", [
    ("/courses/9/pages/week-1-notes", "pages/week-1-notes.html"),
    ("/courses/9/assignments/456", "assignments/456.html"),
    ("/courses/9/discussion_topics/33", "discussions/33.html"),
    ("/courses/9/announcements/34", "announcements/34.html"),
    ("/courses/9/modules/items/789", "modules/items/789.html"),
])
def test_internal_documents(value, expected):
    out = res().resolve(value, "a", "href")
    assert out.rewritten_target == expected
    assert out.ref.kind == Kind.INTERNAL_DOCUMENT_LINK


def test_internal_but_unlocalized_shape():
    out = res().resolve("/courses/9/grades", "a", "href")
    assert out.is_internal and out.ref is None and out.rewritten_target is None


def test_tokens():
    r = res()
    cc = r.resolve("$IMS-CC-FILEBASE$/Unit%201/reading.pdf", "a", "href")
    assert cc.rewritten_target == "files/Unit 1/reading.pdf"
    wiki = r.resolve("$WIKI_REFERENCE$/pages/week-1", "a", "href")
    assert wiki.rewritten_target == "pages/week-1.html"
    course = r.resolve("$CANVAS_COURSE_REFERENCE$/modules/items/789", "a", "href")
    assert course.rewritten_target == "modules/items/789.html"
    obj = r.resolve("$CANVAS_OBJECT_REFERENCE$/media_attachments_iframe/5", "iframe", "src")
    assert obj.ref.canvas_file_id == 5
    unknown = r.resolve("$CANVAS_OBJECT_REFERENCE$/quizzes/9x", "a", "href")
    assert unknown.ref.kind == Kind.CANVAS_OBJECT_REFERENCE and unknown.rewritten_target is None
    assert r.resolve("$BROKEN", "a", "href").ref.kind == Kind.CANVAS_OBJECT_REFERENCE


def test_remote_assets_follow_policy():
    url = "https://example.com/pic.PNG"
    out = res(ImageStrategy.LOCALIZE_ALL).resolve(url, "img", "src")
    assert not out.is_internal and out.ref.kind == Kind.IMAGE
    assert out.rewritten_target.startswith("assets/") and out.rewritten_target.endswith(".png")
    assert res(ImageStrategy.KEEP_REMOTE).resolve(url, "img", "src").ref is None
    cdn = res(ImageStrategy.LOCALIZE_CANVAS_AND_KNOWN_CDNS)
    assert cdn.resolve(url, "img", "src").ref is None
    assert cdn.resolve("https://x.cloudfront.net/a.jpg", "img", "src").ref is not None
    assert res().resolve("https://example.com/page", "a", "href").ref is None  # links aren't assets
    v = res().resolve("//cdn.example.com/v.mp4", "video", "src")
    assert v.ref.kind == Kind.MEDIA and v.ref.original_url == "https://cdn.example.com/v.mp4"


def test_remote_asset_path_is_deterministic():
    p = DefaultPathPlanner()
    assert p.remote_asset("https://a.b/c.png") == p.remote_asset("https://a.b/c.png")
    assert p.remote_asset("https://a.b/c.png") != p.remote_asset("https://a.b/d.png")


def test_sibling_instructure_subdomain_is_canvas():
    out = res().resolve("https://cdn.instructure.com/files/77/download", "a", "href")
    assert out.is_internal and out.ref.canvas_file_id == 77


def test_relative_files_path():
    out = res().resolve("../files/12/download", "a", "href")
    assert out.ref.canvas_file_id == 12
    assert res().resolve("reading.pdf", "a", "href") is None


def test_path_sanitizer():
    assert sanitize_component("") == "untitled"
    assert sanitize_component('a<b>:c"d/e\\f|g?h*i') == "abcdefghi"
    assert sanitize_component("CON.txt") == "_CON.txt"
    assert sanitize_component("  __name__  ") == "name"
    assert sanitize_component("a%20b") == "a b"
    assert sanitize_component("50% off") == "50% off"       # malformed escape: untouched
    assert sanitize_component("x‮y") == "xy"
    long = sanitize_component("n" * 200 + ".pdf")
    assert len(long) == 120 and long.endswith(".pdf")


def test_folder_drops_course_files_root():
    p = DefaultPathPlanner()
    assert p.sanitized_folder("course files/Unit 1/Readings") == "Unit 1/Readings"
    assert p.sanitized_folder("course files") == ""
    assert p.file(1, "a.pdf", None) == "files/a.pdf"
    assert p.file(1, None, "x") == "files/by-id/1"
