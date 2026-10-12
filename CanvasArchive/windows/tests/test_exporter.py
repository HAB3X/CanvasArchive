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


def test_new_pages_and_a_clean_link_crawl(tmp_path):
    from urllib.parse import unquote, urlsplit
    from canvasarchive import html_scan as hs

    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout, "Mine", "https://lms.example.edu").export()
    course = layout.course_dir("ECON101", 7)

    people = (course / "people.html").read_text(encoding="utf-8")
    assert "Prof Xavier" in people and "Teacher" in people and "Tutorial 3" in people
    assert 'href="mailto:x@school.edu"' in people
    events = (course / "events.html").read_text(encoding="utf-8")
    assert "Midterm review session" in events and "Room N44" in events
    groups = (course / "groups.html").read_text(encoding="utf-8")
    assert "Project Team" in groups and "Kickoff" in groups and "Who does what?" in groups
    grades_page = (course / "grades.html").read_text(encoding="utf-8")
    assert "Canvas reports:" in grades_page and "81.2%" in grades_page
    assert "Critical thinking" in grades_page and "mastered" in grades_page
    assert "Groups" in (course / "course.html").read_text(encoding="utf-8")

    home = layout.index_html.read_text(encoding="utf-8")
    assert 'href="inbox.html"' in home and 'href="my-files.html"' in home and "calendar.ics" in home
    inbox = (layout.root / "inbox.html").read_text(encoding="utf-8")
    assert "Extension request" in inbox and 'href="inbox/500.html"' in inbox
    assert "cv.pdf" in (layout.root / "my-files.html").read_text(encoding="utf-8")

    raw = (layout.root / "calendar.ics").read_bytes()
    assert b"\r\n" in raw and b"\n" not in raw.replace(b"\r\n", b"")   # RFC 5545: CRLF only
    cal = raw.decode("utf-8")
    assert "Midterm review session" in cal and "Dentist" in cal and "To do" in cal
    assert cal.count("BEGIN:VEVENT") == cal.count("END:VEVENT") >= 4
    assert cal.endswith("END:VCALENDAR\r\n") and cal.count("BEGIN:VCALENDAR") == 1

    broken = []
    for page in layout.root.rglob("*.html"):
        for tag in hs.scan_tags(page.read_text(encoding="utf-8")):
            for attr in ("href", "src"):
                v = tag.attr(attr)
                if (not v or v.startswith(("http", "mailto:", "#", "javascript:", "//"))
                        or "vendor/katex" in v):
                    continue
                if not (page.parent / unquote(urlsplit(v).path)).exists():
                    broken.append((page.name, v))
    assert not broken, broken
