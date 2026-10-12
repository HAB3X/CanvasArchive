from canvasarchive.exporter import StaticSiteExporter, _byte_size, esc, safe_external_url
from tests.test_engine import build


def test_export_after_sync(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    written = StaticSiteExporter(store, layout, "My Archive", "https://lms.example.edu").export()
    assert layout.index_html in written
    home = layout.index_html.read_text(encoding="utf-8")
    assert "My Archive" in home and "Intro to Economics" in home
    assert 'href="courses/ECON101-7/course.html"' in home
    assert "1 modules" in home

    course = layout.course_dir("ECON101", 7)
    mods = (course / "course.html").read_text(encoding="utf-8")
    assert 'href="../../courses/ECON101-7/modules/items/900.html"' in mods
    assert "Gradescope quiz" in mods and 'rel="noopener noreferrer"' not in mods.split("Intro page")[0]
    assert (course / "assignments.html").read_text(encoding="utf-8").count("Assignment 1: Essay") == 1
    assert "40 pts" in (course / "assignments.html").read_text(encoding="utf-8")
    files = (course / "files.html").read_text(encoding="utf-8")
    assert "Readings" in files and "Slides.pdf" in files and "11 B" in files
    assert 'href="../../courses/ECON101-7/files/Readings/Slides.pdf"' in files
    assert (layout.shared_assets_dir / "style.css").is_file()
    assert (layout.shared_assets_dir / "nav.js").is_file()
    assert (course / "syllabus.html").is_file()
    assert "Welcome!" in (course / "announcements.html").read_text(encoding="utf-8")


def test_orphans_are_left_out_of_listings_but_files_stay(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    del fake.pages["week-1"]
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    pages = (layout.course_dir("ECON101", 7) / "pages.html").read_text(encoding="utf-8")
    assert "Week 1" not in pages and "Intro" in pages


def test_helpers():
    assert esc('<a href="x">&\'') == "&lt;a href=&quot;x&quot;&gt;&amp;&#39;"
    assert safe_external_url("javascript:alert(1)") is None
    assert safe_external_url("https://x") == "https://x"
    assert _byte_size(1500) == "1.5 KB" and _byte_size(999) == "999 B"
