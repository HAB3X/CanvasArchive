import pytest

from canvasarchive.layout import ArchiveLayout, VendorPayloadMissing


def test_course_dir_always_has_id_suffix(tmp_path):
    lay = ArchiveLayout(tmp_path)
    a = lay.course_dir("ECON 101", 7)
    assert a == lay.courses_root / "ECON 101-7"
    assert lay.course_dir("", 9).name == "untitled-9"
    assert lay.course_dir("CON", 1).name == "CON_-1"


def test_relative_path_and_depth(tmp_path):
    lay = ArchiveLayout(tmp_path)
    course = lay.course_dir("X", 1)
    assert lay.relative_path(lay.index_html) == "index.html"
    assert lay.depth_from_root(lay.index_html) == 0
    assert lay.depth_from_root(lay.course_html(course)) == 2
    page = lay.html_file(course, "pages", "intro")
    assert lay.depth_from_root(page) == 3
    assert lay.root_prefix(page) == "../../../"
    assert lay.relative_path(page) == "courses/X-1/pages/intro.html"


def test_relative_path_rejects_outside(tmp_path):
    with pytest.raises(ValueError):
        ArchiveLayout(tmp_path / "a").relative_path(tmp_path / "b" / "x")


def test_html_file_name_is_sanitised_and_suffixed_once(tmp_path):
    lay = ArchiveLayout(tmp_path)
    c = lay.course_dir("X", 1)
    assert lay.html_file(c, "pages", "a/b").name == "a_b.html"
    assert lay.html_file(c, "pages", "done.HTML").name == "done.HTML"
    with pytest.raises(ValueError):
        lay.html_file(c, "bogus", "x")


def test_ensure_course_directories_idempotent(tmp_path):
    lay = ArchiveLayout(tmp_path)
    d = lay.ensure_course_directories("X", 1)
    assert lay.ensure_course_directories("X", 1) == d
    for sub in ("files", "pages", "media/shortcuts", "syllabus", "discussions"):
        assert (d / sub).is_dir()


def test_vendor_install_once_and_refresh(tmp_path):
    src = tmp_path / "src"
    (src / "katex").mkdir(parents=True)
    (src / "katex" / "k.js").write_text("1")
    (src / "VENDOR.md").write_text("v1")
    lay = ArchiveLayout(tmp_path / "arc")
    lay.install_vendor_assets(src)
    assert (lay.vendor_dir / "katex" / "k.js").read_text() == "1"
    (src / "katex" / "k.js").write_text("2")
    lay.install_vendor_assets(src)           # same marker: not re-copied
    assert (lay.vendor_dir / "katex" / "k.js").read_text() == "1"
    (src / "VENDOR.md").write_text("v2")
    lay.install_vendor_assets(src)           # new marker: refreshed
    assert (lay.vendor_dir / "katex" / "k.js").read_text() == "2"
    with pytest.raises(VendorPayloadMissing):
        lay.install_vendor_assets(tmp_path / "nope")
