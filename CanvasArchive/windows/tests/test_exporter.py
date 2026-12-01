from canvasarchive.exporter import StaticSiteExporter, _byte_size, esc, safe_external_url
from tests.test_engine import build, link_target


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
                if not link_target(page, unquote(urlsplit(v).path)).exists():
                    broken.append((page.name, v))
    assert not broken, broken


def test_sync_report_lists_changes_and_problems(tmp_path):
    import httpx
    fake, engine, layout, store, index = build(tmp_path)
    orig = fake.handler

    def flaky(req):
        if req.url.path == "/files/71/download":
            return httpx.Response(500)
        return orig(req)

    engine.client._http = httpx.Client(transport=httpx.MockTransport(flaky))
    engine.client.max_retries = 0
    summary = engine.run(course_ids=[7])
    assert any(c["kind"] == "assignment" and c["new"] for c in summary.changes)
    assert any(c["kind"] == "courseGrade" for c in summary.changes)
    StaticSiteExporter(store, layout).export()
    page = (layout.root / "whats-new.html").read_text(encoding="utf-8")
    assert "What changed in the last sync" in page and "Assignment 1: Essay" in page
    assert "Needs attention" in page and "could not be downloaded" in page and "diagram.png" in page
    assert 'href="whats-new.html"' in layout.index_html.read_text(encoding="utf-8")
    assert store.runs(1)[0]["changes"]

    # second run: nothing new; the failed file is retried and cleared
    engine.client._http = httpx.Client(transport=httpx.MockTransport(orig))
    s2 = engine.run(course_ids=[7])
    assert [c for c in s2.changes if c["kind"] in ("page", "assignment")] == []
    StaticSiteExporter(store, layout).export()
    page2 = (layout.root / "whats-new.html").read_text(encoding="utf-8")
    assert "Nothing — everything that could be saved was saved." in page2
    assert "Earlier syncs" in page2


def test_report_command(tmp_path, monkeypatch, capsys):
    from canvasarchive import cli
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    store.close()
    index.close()
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "cfg"))
    monkeypatch.setenv("APPDATA", str(tmp_path / "cfg"))
    assert cli.main(["report", "--archive", str(layout.root)]) == 0
    out = capsys.readouterr().out
    assert "last sync:" in out and "Assignment 1: Essay" in out


def test_a_course_lists_its_outside_links(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    fake.pages["week-1"]["body"] = ('<p>Read <a href="https://www.rba.gov.au/statistics/">the RBA data</a> '
                                    'and <a href="/courses/7/pages/intro">the intro</a>.</p>')
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    course = layout.course_dir("ECON101", 7)
    links = (course / "links.html").read_text(encoding="utf-8")
    assert "https://www.gradescope.com/courses/1" in links and "Gradescope quiz" in links   # module item
    assert "https://www.rba.gov.au/statistics/" in links and "Week 1" in links             # in a page, with where
    assert "/courses/7/pages/intro" not in links                                          # Canvas's own links aren't "outside"
    assert 'href="links.html"' in (course / "course.html").read_text(encoding="utf-8")


def test_the_archive_lists_every_saved_file_with_its_fingerprint(tmp_path):
    import csv
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    rows = list(csv.DictReader((layout.root / "manifest.csv").open(encoding="utf-8-sig", newline="")))
    slides = next(r for r in rows if r["Path"].endswith("files/Readings/Slides.pdf"))
    import hashlib
    assert slides["SHA-256"] == hashlib.sha256((layout.root / slides["Path"]).read_bytes()).hexdigest()
    assert slides["Bytes"] == str(len(b"%PDF-slides"))


def test_pages_saved_as_markdown_when_asked(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    course = layout.course_dir("ECON101", 7)
    assert not (course / "markdown").exists()                     # off by default
    StaticSiteExporter(store, layout, markdown_copies=True).export()
    md = next((course / "markdown").rglob("week-1*.md")).read_text(encoding="utf-8")
    assert md.startswith("# Week 1") and "Reading list for week one." in md



def test_what_the_last_sync_could_not_save_as_a_spreadsheet(tmp_path):
    import csv
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    store.add_run(started_at="2026-12-01T00:00:00Z", finished_at="2026-12-01T00:01:00Z", courses=[7],
                  items_discovered=0, items_updated=0, bytes=0, requests=1, cancelled=False,
                  failures=[{"kind": "file", "key": "70", "phase": "downloadingAssets", "message": "HTTP 500, try later"}],
                  changes=[])
    StaticSiteExporter(store, layout).export()
    rows = list(csv.DictReader((layout.root / "not-saved.csv").open(encoding="utf-8-sig", newline="")))
    assert rows == [{"Outcome": "Failed", "Kind": "file", "Canvas id": "70", "Reason": "HTTP 500, try later"}]


def test_a_timeline_of_every_deadline_across_courses(tmp_path):
    from datetime import datetime, timezone
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout, now=datetime(2026, 8, 28, tzinfo=timezone.utc)).export()
    page = (layout.root / "timeline.html").read_text(encoding="utf-8")
    assert "This week" in page and "Assignment 1: Essay" in page and "ECON101" in page
    assert "graded 33 / 40" in page                                   # its status
    assert 'href="courses/ECON101-7/' in page                         # opens the assignment
    assert 'href="timeline.html"' in layout.index_html.read_text(encoding="utf-8")


def test_courses_filed_under_the_students_own_groups(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    home = layout.index_html.read_text(encoding="utf-8")
    term = store.courses()[0]["term"]
    assert f"<h2>{term}</h2>" in home if term else "<h2>Other courses</h2>" in home
    StaticSiteExporter(store, layout, course_groups={"7": "Finance & Econ"}).export()
    home = layout.index_html.read_text(encoding="utf-8")
    assert "<h2>Finance &amp; Econ</h2>" in home
