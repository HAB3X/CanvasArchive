import json

import httpx
import pytest

from canvasarchive.client import CanvasClient
from canvasarchive.engine import (
    Cancellation, PlanRejected, SyncEngine, SyncPlan, safe_stem, superseded_relative_path,
)
from canvasarchive.layout import ArchiveLayout
from canvasarchive.pipeline import AssetPipeline, MediaPreferences
from canvasarchive.ratelimit import RateLimiter
from canvasarchive.search import SearchIndex
from canvasarchive.store import Store
from tests.fakecanvas import BASE, FakeCanvas


def link_target(page, href_path):
    """Where a relative link on `page` points, with ".." worked out here, as a
    browser does. Windows won't resolve ".." inside the \\\\?\\ long-path form
    the archive uses there, so asking it whether page.parent / "../x" exists
    says no even when the file is there."""
    parts = list(page.parent.parts)
    for seg in href_path.split("/"):
        if seg == "..":
            parts.pop()
        elif seg not in ("", "."):
            parts.append(seg)
    return type(page)(*parts)


def build(tmp_path, fake=None, **kw):
    fake = fake or FakeCanvas()
    client = CanvasClient(BASE, lambda: "TOKEN", transport=httpx.MockTransport(fake.handler),
                          rate_limiter=RateLimiter(sleeper=lambda s: None))
    layout = ArchiveLayout(tmp_path / "arc")
    store = Store(layout.metadata_store)
    index = SearchIndex(layout.search_index)
    engine = SyncEngine(client, AssetPipeline(client, layout), layout, store, index,
                        MediaPreferences(), **kw)
    return fake, engine, layout, store, index


def test_discover_and_plan(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    assert [c["id"] for c in engine.discover_courses()] == ["7"]
    plan = engine.plan([7])
    assert plan.course_ids == [7]
    assert plan.items("create") > 10
    assert plan.plans[0].name == "Intro to Economics"
    assert plan.download_estimate == 15           # the two files' sizes


def test_full_sync_writes_site_files_and_store(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures
    course = layout.course_dir("ECON101", 7)

    # HTML sections exist at the paths the resolver links to
    for rel in ("pages/intro.html", "pages/week-1.html", "assignments/50.html",
                "announcements/31.html", "discussions/30.html", "syllabus/syllabus.html"):
        assert (course / rel).is_file(), rel
    intro = (course / "pages/intro.html").read_text(encoding="utf-8")
    assert 'href="../assignments/50.html"' in intro            # assignment link resolves
    assert 'href="../modules/items/900.html"' in intro         # module item link resolves…
    assert (course / "modules/items/900.html").is_file()       # …to a real stub
    assert 'href="../files/Readings/Slides.pdf"' in intro
    assert 'src="../files/Readings/diagram.png"' in intro
    assert "katex" in intro and '<meta charset="utf-8">' in intro

    # files downloaded under their real names; submission attachment too
    assert (course / "files/Readings/Slides.pdf").read_bytes() == b"%PDF-slides"
    assert (course / "files/Readings/diagram.png").read_bytes() == b"\x89PNG"
    assert (course / "submissions/50/essay.docx").read_bytes() == b"DOCX"

    # stubs
    assert 'url=../../pages/intro.html' in (course / "modules/items/900.html").read_text()
    assert 'url=../../assignments/50.html' in (course / "modules/items/901.html").read_text()
    assert 'url=../../files/Readings/Slides.pdf' in (course / "modules/items/902.html").read_text()
    assert "gradescope.com" in (course / "modules/items/903.html").read_text()

    # store
    c = store.course(7)
    assert c["name"] == "Intro to Economics" and c["term"] == "T1 2026"
    page = store.record(7, "page", "intro")
    assert page["state"] == "updated" and page["revision"] == 1
    assert page["local_path"].endswith("pages/intro.html")
    a = store.record(7, "assignment", "50")
    assert a["extra"]["points"] == 40 and a["extra"]["submission"]["score"] == 33
    assert a["extra"]["rubric"][0]["description"] == "Clarity"
    assert len(store.records(7, "moduleItem")) == 5
    assert [e["author"] for e in store.entries(7, 30)] == ["Sam", "Prof X"]
    assert store.entries(7, 30)[1]["parent_id"] == 1
    assert store.assets(7, "complete")
    assert store.record(7, "placeholder", "module_item_903")
    assert len(store.runs()) == 1

    # search
    hits = index.search("essay")
    assert hits and hits[0].kind in ("assignment", "file")
    assert any(h.kind == "assignment" for h in index.search("markets"))
    assert index.search("Slides")[0].kind == "file"


def test_second_run_is_incremental(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    course = layout.course_dir("ECON101", 7)
    intro = course / "pages/intro.html"
    before = intro.stat().st_mtime_ns
    fake.requests.clear()
    summary = engine.run(course_ids=[7])
    assert summary.items_updated == 0
    assert intro.stat().st_mtime_ns == before                   # not rewritten
    downloads = [r for r in fake.requests if r.url.path.endswith("/download")]
    assert downloads == []                                      # no file re-downloaded
    assert store.record(7, "page", "intro")["state"] == "fresh"
    assert store.record(7, "page", "intro")["revision"] == 1


def test_changed_page_gets_new_revision_and_changed_file_is_superseded(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    course = layout.course_dir("ECON101", 7)
    fake.pages["week-1"]["body"] = "<p>Reading list v2</p>"
    fake.pages["week-1"]["updated_at"] = "2026-09-01T00:00:00Z"
    fake.files[0].update(size=20, md5="m70b", updated_at="2026-09-02T00:00:00Z")
    fake.file_bytes["70"] = b"%PDF-slides-v2-longer"
    engine.run(course_ids=[7])
    assert "v2" in (course / "pages/week-1.html").read_text(encoding="utf-8")
    assert store.record(7, "page", "week-1")["revision"] == 2
    assert (course / "files/Readings/Slides.pdf").read_bytes() == b"%PDF-slides-v2-longer"
    assert (course / "files/Readings/Slides.r1.pdf").read_bytes() == b"%PDF-slides"
    assert store.record(7, "file", "70")["revision"] == 2
    assert [h for h in engine.index.search("Reading") if "v2" in h.snippet] or \
        engine.index.search("v2")


def test_removed_item_is_orphaned_never_deleted(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    course = layout.course_dir("ECON101", 7)
    del fake.pages["week-1"]
    fake.files.pop()
    engine.run(course_ids=[7])
    assert store.record(7, "page", "week-1")["state"] == "orphaned"
    assert (course / "pages/week-1.html").is_file()
    assert store.record(7, "file", "71")["state"] == "orphaned"
    assert (course / "files/Readings/diagram.png").is_file()
    plan = engine.plan([7])
    assert plan.items("orphan") == 0          # already orphaned: not re-reported


def test_failures_are_recorded_not_raised(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    fake.file_bytes.pop("70")                 # still 200 with empty body; make one 404 instead
    orig = fake.handler

    def broken(req):
        if req.url.path == "/files/71/download":
            return httpx.Response(500)
        return orig(req)

    engine.client._http = httpx.Client(transport=httpx.MockTransport(broken), follow_redirects=False)
    engine.client.max_retries = 0
    summary = engine.run(course_ids=[7])
    assert any(f["kind"] == "asset" for f in summary.failures)
    assert store.record(7, "file", "71")["state"] == "failed"
    # the rest of the course still synced
    assert store.record(7, "page", "intro") is not None


def test_stale_plan_is_rejected(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    plan = engine.plan([7])
    from datetime import datetime, timedelta, timezone
    plan.generated_at = datetime.now(timezone.utc) - timedelta(hours=2)
    with pytest.raises(PlanRejected):
        engine.run(plan=plan)


def test_cancel_before_start_downloads_nothing(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    c = Cancellation()
    c.cancel()
    summary = engine.run(course_ids=[7], cancel=c)
    assert summary.cancelled
    course = layout.course_dir("ECON101", 7)
    assert not (course / "files/Readings/Slides.pdf").exists()


def test_helpers():
    assert safe_stem('a/b:c?"d') == "a-b-c--d"
    assert superseded_relative_path("files/x/lecture.pdf", 3) == "files/x/lecture.r3.pdf"
    assert superseded_relative_path("noext", 1) == "noext.r1"


def test_quizzes_are_archived_with_attempts_and_questions(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures
    course = layout.course_dir("ECON101", 7)
    page = (course / "quizzes/60.html").read_text(encoding="utf-8")
    assert "Midterm quiz" in page and "Closed book." in page
    assert "What is GDP?" in page and "Define inflation." in page
    assert '<li class="correct">Output \u2713</li>' in page
    assert "<td>15</td>" in page and "2026-09-09T10:00:00Z" in page
    rec = store.record(7, "quiz", "60")
    assert rec["state"] == "updated" and rec["extra"]["questions_available"] is True
    assert rec["extra"]["points"] == 20
    assert any(h.kind == "quiz" for h in index.search("inflation"))
    assert "url=../../quizzes/60.html" in (course / "modules/items/904.html").read_text()


def test_quiz_with_closed_questions_still_archives_the_rest(tmp_path):
    fake = FakeCanvas()
    fake.quiz_questions_open = False
    fake_, engine, layout, store, index = build(tmp_path, fake)
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures           # a closed endpoint is not a failure
    page = (layout.course_dir("ECON101", 7) / "quizzes/60.html").read_text(encoding="utf-8")
    assert "did not make this quiz" in page and "Your attempts" in page
    assert store.record(7, "quiz", "60")["extra"]["questions_available"] is False


def test_course_without_quizzes_is_not_a_failure(tmp_path):
    fake = FakeCanvas()
    orig = fake.handler

    def no_quizzes(req):
        if req.url.path == "/api/v1/courses/7/quizzes":
            return httpx.Response(404, json={"errors": [{"message": "disabled"}]})
        return orig(req)

    fake_, engine, layout, store, index = build(tmp_path, fake)
    engine.client._http = httpx.Client(transport=httpx.MockTransport(no_quizzes))
    assert not engine.run(course_ids=[7]).failures
    assert store.records(7, "quiz") == []


def test_discussion_attachments_are_downloaded_and_linked(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures
    course = layout.course_dir("ECON101", 7)
    assert (course / "discussions/attachments/30/90-rules.pdf").read_bytes() == b"RULES"
    assert (course / "discussions/attachments/30/91-my notes.txt").read_bytes() == b"REPLYFILE"
    doc = (course / "discussions/30.html").read_text(encoding="utf-8")
    assert 'href="attachments/30/90-rules.pdf"' in doc
    assert 'href="attachments/30/91-my%20notes.txt"' in doc
    entries = store.entries(7, 30)
    assert entries[0]["attachments"][0]["name"] == "my notes.txt"
    assert store.record(7, "discussion", "30")["extra"]["attachments"][0]["id"] == 90
    # downloaded with the signed URL Canvas supplied, not a synthesised one
    urls = [str(r.url) for r in fake.requests if "/files/90/download" in str(r.url)]
    assert urls and "verifier=abc" in urls[0]


def test_quiz_change_makes_a_new_revision(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    fake.quiz_submissions["60"].append({"id": "601", "attempt": 2, "score": 18, "kept_score": 18,
                                        "finished_at": "2026-09-10T09:00:00Z",
                                        "workflow_state": "complete"})
    engine.run(course_ids=[7])
    rec = store.record(7, "quiz", "60")
    assert rec["revision"] == 2
    assert "<td>18</td>" in (layout.course_dir("ECON101", 7) / "quizzes/60.html").read_text(
        encoding="utf-8")


# ----------------------------------------------------------------- audit regressions
def test_links_to_awkward_file_names_resolve(tmp_path):
    from pathlib import Path
    from urllib.parse import unquote, urlsplit
    from canvasarchive import html_scan as hs
    from canvasarchive.exporter import StaticSiteExporter

    fake = FakeCanvas()
    fake.files[0].update(display_name="Lecture #3 (50% done).pdf", filename="lec3.pdf")
    fake.pages["intro"]["body"] += '<a href="/courses/7/files/70/download">hash file</a>'
    _, engine, layout, store, index = build(tmp_path, fake)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    checked = 0
    for page in layout.root.rglob("*.html"):
        html = page.read_text(encoding="utf-8")
        for tag in hs.scan_tags(html):
            for attr in ("href", "src"):
                v = tag.attr(attr)
                if not v or v.startswith(("http", "mailto:", "#", "javascript:")) \
                        or "vendor/katex" in v:
                    continue
                u = urlsplit(v)
                assert link_target(page, unquote(u.path)).exists(), (page.name, v)
                checked += 1
    assert checked > 20


def test_course_dir_survives_a_code_rename(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    original = layout.course_dir("ECON101", 7)
    orig_get = fake.handler

    def renamed(req):
        r = orig_get(req)
        if req.url.path == "/api/v1/courses/7":
            data = json.loads(r.content)
            data["course_code"] = "ECON101-RENAMED"
            return httpx.Response(200, json=data)
        return r

    engine.client._http = httpx.Client(transport=httpx.MockTransport(renamed))
    engine.run(course_ids=[7])
    assert not layout.course_dir("ECON101-RENAMED", 7).exists()
    assert (original / "pages/intro.html").is_file()


def test_unweighted_course_and_omitted_assignments_in_grades(tmp_path):
    from canvasarchive import grades
    fake = FakeCanvas()
    fake.assignments.append({
        "id": "51", "name": "Practice", "description": "", "points_possible": 10,
        "assignment_group_id": "5", "omit_from_final_grade": True,
        "submission": {"score": 0}, "updated_at": "2026-08-03T00:00:00Z"})
    _, engine, layout, store, index = build(tmp_path, fake)
    engine.run(course_ids=[7])
    assert grades.course_percentage(store, 7) == pytest.approx(82.5)   # the omitted 0/10 is ignored
    assert store.record(7, "courseSettings", "course")["extra"]["apply_weights"] is True


def test_run_reports_request_count_and_missing_vendor_warning(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    s = engine.run(course_ids=[7])
    assert s.request_count > 10
    assert any("KaTeX" in w for w in s.warnings)


def test_downloads_do_not_ask_for_json(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    dl = [r for r in fake.requests if "/download" in r.url.path]
    api = [r for r in fake.requests if r.url.path.startswith("/api/")]
    assert dl and all(r.headers["accept"] == "*/*" for r in dl)
    assert api and all("json" in r.headers["accept"] for r in api)


def test_archive_is_windows_safe(tmp_path):
    """Every path component the engine wrote must be legal on NTFS."""
    import re
    fake = FakeCanvas()
    fake.files[0].update(display_name="CON.pdf", filename="x.pdf")
    fake.files[1].update(display_name='a<b>:c"d?.png', filename="y.png")
    _, engine, layout, store, index = build(tmp_path, fake)
    engine.run(course_ids=[7])
    reserved = {"CON", "PRN", "AUX", "NUL"} | {f"COM{i}" for i in range(1, 10)} | \
        {f"LPT{i}" for i in range(1, 10)}
    longest = 0
    for p in layout.root.rglob("*"):
        rel = p.relative_to(layout.root)
        longest = max(longest, len(str(rel)))
        for part in rel.parts:
            assert not re.search(r'[<>:"|?*\x00-\x1f]', part), part
            assert part == part.rstrip(" .") or part in (".", ".."), part
            assert part.split(".")[0].upper() not in reserved, part
    assert longest < 200


def test_failed_download_is_retried_on_the_next_run(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    orig = fake.handler
    state = {"fail": True}

    def flaky(req):
        if state["fail"] and req.url.path == "/files/71/download":
            return httpx.Response(500)
        return orig(req)

    engine.client._http = httpx.Client(transport=httpx.MockTransport(flaky))
    engine.client.max_retries = 0
    first = engine.run(course_ids=[7])
    assert any(f["kind"] == "asset" for f in first.failures)
    assert store.record(7, "file", "71")["state"] == "failed"
    state["fail"] = False
    second = engine.run(course_ids=[7])
    assert not second.failures
    assert store.record(7, "file", "71")["state"] == "updated"
    assert (layout.course_dir("ECON101", 7) / "files/Readings/diagram.png").read_bytes() == b"\x89PNG"


def test_orphan_that_comes_back_is_revived(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    saved = fake.pages.pop("week-1")
    engine.run(course_ids=[7])
    assert store.record(7, "page", "week-1")["state"] == "orphaned"
    fake.pages["week-1"] = saved
    engine.run(course_ids=[7])
    assert store.record(7, "page", "week-1")["state"] == "fresh"


def test_verifier_tokens_are_not_stored(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    fake.files[0]["url"] = f"{BASE}/files/70/download?download_frd=1&verifier=SUPERSECRET123"
    engine.run(course_ids=[7])
    blob = layout.metadata_store.read_bytes() + (layout.metadata_store.parent / "archive.sqlite-wal").read_bytes() \
        if (layout.metadata_store.parent / "archive.sqlite-wal").exists() else layout.metadata_store.read_bytes()
    store.close()
    assert b"SUPERSECRET123" not in blob
    assert b"verifier=REDACTED" in blob or b"download_frd" in blob


def test_stale_part_files_are_cleaned_up(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    layout.ensure_directories()
    leftover = layout.courses_root / "old.bin.part"
    leftover.write_bytes(b"half")
    engine.run(course_ids=[7])
    assert not leftover.exists()


def test_feedback_files_media_and_earlier_attempts_are_saved(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures
    course = layout.course_dir("ECON101", 7)
    assert (course / "submissions/50/attempt-1/81-essay-draft.docx").read_bytes() == b"DRAFT"
    assert (course / "submissions/50/feedback/82-marked-up.pdf").read_bytes() == b"MARKEDUP"
    media = next((course / "submissions/50/feedback").glob("media-*.mp4"))
    assert media.read_bytes() == b"VIDEOFEEDBACK"
    page = (course / "assignments/50.html").read_text(encoding="utf-8")
    assert "Your submission" in page and "Good argument." in page and "Watch the citations." in page
    assert "Attempt 1" in page and "Attempt 2" in page
    assert 'href="../submissions/50/feedback/82-marked-up.pdf"' in page
    assert f'<video controls preload="metadata" src="../submissions/50/feedback/{media.name}">' in page
    assert "Clarity" in page and "Rubric" in page
    assert store.record(7, "assignment", "50")["extra"]["submission"]["history"][0]["attempt"] == 1
    assert any("Good argument" in h.snippet or "argument" in h.snippet
               for h in index.search("argument"))


def test_per_attempt_quiz_answers_are_rendered(tmp_path):
    fake = FakeCanvas()
    orig = fake.handler

    def with_answers(req):
        if req.url.path == "/api/v1/quiz_submissions/600/questions":
            return httpx.Response(200, json={"quiz_submission_questions": [
                {"question_name": "Q1", "question_text": "<p>What is GDP?</p>", "answer": "Output"}]})
        return orig(req)

    f_, engine, layout, store, index = build(tmp_path, fake)
    engine.client._http = httpx.Client(transport=httpx.MockTransport(with_answers))
    engine.run(course_ids=[7])
    page = (layout.course_dir("ECON101", 7) / "quizzes/60.html").read_text(encoding="utf-8")
    assert "Attempt 1 — your answers" in page and "Your answer:</em> Output" in page


def test_official_grade_staff_sections_events_outcomes(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures
    g = store.record(7, "courseGrade", "enrollment")["extra"]
    assert g["current_score"] == 81.2 and g["current_grade"] == "D"
    staff = {p["title"]: p["extra"] for p in store.records(7, "person")}
    assert staff["Prof Xavier"]["roles"] == ["Teacher"] and staff["Prof Xavier"]["email"] == "x@school.edu"
    assert staff["Tia Tutor"]["roles"] == ["Ta"]
    assert [s["title"] for s in store.records(7, "section")] == ["Tutorial 3"]
    ev = store.records(7, "event")[0]
    assert ev["title"] == "Midterm review session" and ev["extra"]["location"] == "Room N44"
    assert ev["extra"]["description"] == "Bring questions"
    oc = store.records(7, "outcome")[0]
    assert oc["title"] == "Critical thinking" and oc["extra"]["mastery"] is True


def test_page_revisions_are_archived_and_linked(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    pages = layout.course_dir("ECON101", 7) / "pages"
    assert "Old intro text rev 2" in (pages / "intro.revisions/2.html").read_text(encoding="utf-8")
    assert (pages / "intro.revisions/1.html").is_file()
    assert not (pages / "intro.revisions/3.html").exists()        # the latest is the page itself
    intro = (pages / "intro.html").read_text(encoding="utf-8")
    assert "Earlier versions" in intro and 'href="intro.revisions/2.html"' in intro
    assert "Prof Xavier" in intro
    assert store.record(7, "pageRevision", "intro@2")["state"] == "updated"


def test_extras_absent_is_quiet(tmp_path):
    """A course that exposes none of this must not produce failures."""
    fake = FakeCanvas()
    orig = fake.handler
    hidden = ("enrollments", "courses/7/users", "sections", "calendar_events", "outcome_results",
              "revisions")

    def locked_down(req):
        if any(h in req.url.path for h in hidden):
            return httpx.Response(401, json={"errors": [{"message": "unauthorized"}]})
        return orig(req)

    f, engine, layout, store, index = build(tmp_path, fake)
    engine.client._http = httpx.Client(transport=httpx.MockTransport(locked_down))
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures
    assert store.records(7, "person") == [] and store.records(7, "pageRevision") == []


def test_group_content_is_archived(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures
    course = layout.course_dir("ECON101", 7)
    assert [g["title"] for g in store.records(7, "group")] == ["Project Team"]   # not the other course's
    assert (course / "groups/300/files/Drafts/plan.docx").read_bytes() == b"GROUPPLAN"
    assert "Team plan: ship it." in (course / "groups/300/pages/kickoff.html").read_text(encoding="utf-8")
    disc = (course / "groups/300/discussions/320.html").read_text(encoding="utf-8")
    assert "Assign roles" in disc and "I take slides" in disc
    assert 'href="attachments/320/96-outline.txt"' in disc
    assert (course / "groups/300/discussions/attachments/320/96-outline.txt").read_bytes() == b"OUTLINE"
    tree = {f["extra"]["full_path"] for f in store.records(7, "file")}
    assert "Groups/Project Team/Drafts/plan.docx" in tree
    assert any(h.kind == "groupPage" for h in index.search("ship"))


def test_inbox_planner_events_and_personal_files(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    summary = engine.run(course_ids=[7])
    assert not summary.failures, summary.failures
    page = (layout.root / "inbox/500.html").read_text(encoding="utf-8")
    assert "Extension request" in page and "can I have two more days?" in page
    assert "Prof Xavier" in page and 'href="attachments/500/97-approval.pdf"' in page
    assert (layout.root / "inbox/attachments/500/97-approval.pdf").read_bytes() == b"APPROVAL"
    conv = store.record(0, "conversation", "500")
    assert conv["title"] == "Extension request" and conv["extra"]["message_count"] == 2
    assert store.record(0, "plannerNote", "700")["extra"]["details"] == "Outline first"
    assert store.record(0, "userEvent", "401")["title"] == "Dentist"
    assert (layout.root / "my-files/Personal/cv.pdf").read_bytes() == b"CV"
    assert store.record(0, "myFile", "98")["state"] == "updated"
    assert any(h.kind == "conversation" for h in index.search("extension"))


def test_user_level_sync_is_incremental_and_never_orphans_on_failure(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    fake.requests.clear()
    engine.run(course_ids=[7])
    assert not [r for r in fake.requests if r.url.path.endswith("/conversations/500")]
    assert not [r for r in fake.requests if "/files/98/download" in r.url.path]

    orig = fake.handler

    def flaky(req):
        if req.url.path == "/api/v1/conversations":
            return httpx.Response(500)
        return orig(req)

    engine.client._http = httpx.Client(transport=httpx.MockTransport(flaky))
    engine.client.max_retries = 0
    engine.run(course_ids=[7])
    assert store.record(0, "conversation", "500")["state"] != "orphaned"   # a failed listing != deleted


def test_search_index_updates_in_place_and_skips_unchanged(tmp_path):
    from canvasarchive.search import SearchIndex
    idx = SearchIndex(tmp_path / "s.sqlite")
    idx.upsert(1, "page", "a", "Alpha", "the quick brown fox", "pages/a.html")
    idx.upsert(1, "page", "a", "Alpha", "the quick brown fox", "pages/a.html")   # unchanged
    assert idx.count() == 1
    idx.upsert(1, "page", "a", "Alpha", "a slow green turtle", "pages/a.html")   # changed
    assert idx.count() == 1
    assert not idx.search("fox") and idx.search("turtle")
    idx.remove(1, "page", "a")
    assert idx.count() == 0 and not idx.search("turtle")
    idx.remove(1, "page", "never-existed")                                       # no error
    idx.close()


def test_verify_finds_damage_and_repair_makes_sync_restore_it(tmp_path):
    from canvasarchive.verify import verify
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    course = layout.course_dir("ECON101", 7)
    clean = verify(store, layout, deep=True)
    assert clean.ok and clean.checked > 10

    (course / "files/Readings/Slides.pdf").unlink()                       # deleted
    (course / "files/Readings/diagram.png").write_bytes(b"corrupted!!")   # damaged
    (course / "pages/intro.html").unlink()                               # a page gone
    bad = verify(store, layout, deep=False)
    assert any(p.endswith("Slides.pdf") for p in bad.missing)
    assert any(p.endswith("pages/intro.html") for p in bad.missing)
    assert any(p.endswith("diagram.png") for p in bad.corrupt)

    fixed = verify(store, layout, deep=True, repair=True)
    assert fixed.repaired >= 3
    engine.run(course_ids=[7])
    assert (course / "files/Readings/Slides.pdf").read_bytes() == b"%PDF-slides"
    assert (course / "files/Readings/diagram.png").read_bytes() == b"\x89PNG"
    assert (course / "pages/intro.html").is_file()
    assert verify(store, layout, deep=True).ok


def test_names_that_collide_on_case_insensitive_filesystems_stay_apart(tmp_path):
    fake = FakeCanvas()
    fake.files = [
        {"id": "70", "display_name": "Notes.pdf", "filename": "Notes.pdf", "folder_id": "20",
         "size": 3, "md5": "a", "url": f"{fake.base}/files/70/download"},
        {"id": "71", "display_name": "NOTES.PDF", "filename": "NOTES.PDF", "folder_id": "20",
         "size": 3, "md5": "b", "url": f"{fake.base}/files/71/download"},
        {"id": "72", "display_name": "Notes.pdf", "filename": "Notes.pdf", "folder_id": "21",
         "size": 3, "md5": "c", "url": f"{fake.base}/files/72/download"}]
    fake.file_bytes.update({"70": b"one", "71": b"two", "72": b"three"})
    fake.pages["intro"]["body"] = ('<a href="/courses/7/files/70/download">a</a>'
                                   '<a href="/courses/7/files/71/download">b</a>')
    _, engine, layout, store, index = build(tmp_path, fake)
    assert not engine.run(course_ids=[7]).failures
    folder = layout.course_dir("ECON101", 7) / "files/Readings"
    names = sorted(p.name for p in folder.iterdir())
    assert len({n.lower() for n in names}) == len(names) == 2          # nothing overwritten
    assert sorted(p.read_bytes() for p in folder.iterdir()) == [b"one", b"two"]
    intro = (layout.course_dir("ECON101", 7) / "pages/intro.html").read_text(encoding="utf-8")
    assert "Notes.pdf" in intro and "NOTES%20%2871%29.PDF" in intro        # links follow the new name


def test_requests_identify_themselves_and_errors_do_not_leak_urls(tmp_path, capsys, monkeypatch):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    assert all(r.headers.get("user-agent", "").startswith("CanvasArchive/") for r in fake.requests)
    from canvasarchive.textutil import redact
    leaked = "GET https://x/files/1/download?verifier=SECRET&download_frd=1 failed"
    assert "SECRET" not in redact(leaked)


def test_not_enough_disk_space_stops_before_downloading(tmp_path, monkeypatch):
    import shutil
    from collections import namedtuple
    from canvasarchive.engine import InsufficientSpace
    Usage = namedtuple("Usage", "total used free")
    fake, engine, layout, store, index = build(tmp_path)
    plan = engine.plan([7])
    assert plan.download_estimate > 0
    monkeypatch.setattr(shutil, "disk_usage", lambda p: Usage(10**12, 10**12 - 1000, 1000))
    with pytest.raises(InsufficientSpace) as e:
        engine.run(plan=plan)
    assert "free" in str(e.value)
    assert not (layout.course_dir("ECON101", 7) / "files/Readings/Slides.pdf").exists()


def test_a_sign_in_that_expires_mid_sync_stops_it_and_marks_nothing_removed(tmp_path):
    """Optional sections (quizzes, groups...) used to read an expired sign-in as
    'this course doesn't offer it' and flag every saved record as removed."""
    from canvasarchive.client import SignedOutError
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    kinds = {r[0] for r in store.execute("SELECT DISTINCT kind FROM records WHERE course_id=7")}
    before = {k: [r["state"] for r in store.records(7, k)] for k in kinds}
    assert "orphaned" not in [s for v in before.values() for s in v]

    for cut in (5, 15, 30, 45):   # sign out at several points of the next sync (~53 requests)
        fake.signed_out, fake.api_requests, fake.sign_out_after = False, 0, cut
        engine.client.signed_out = False
        with pytest.raises(SignedOutError):
            engine.run(course_ids=[7])
        assert fake.signed_out, f"the fake never signed out at {cut}"
        after = {k: [r["state"] for r in store.records(7, k)] for k in kinds}
        assert after == before, f"records changed when Canvas signed out after {cut} requests"


def test_a_file_you_edited_is_kept_when_canvas_has_a_new_version(tmp_path):
    """Annotating the slides in a PDF app, then the teacher uploading a new
    version: the new one takes the file's place (the archive links to it), and
    your copy is kept beside it under a name that says so."""
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    course = layout.course_dir("ECON101", 7)
    slides = course / "files/Readings/Slides.pdf"
    slides.write_bytes(b"%PDF-slides + my notes")

    fake.files[0].update(size=20, md5="m70b", updated_at="2026-09-02T00:00:00Z")
    fake.file_bytes["70"] = b"%PDF-slides-v2-longer"
    summary = engine.run(course_ids=[7])

    assert slides.read_bytes() == b"%PDF-slides-v2-longer"
    mine = course / "files/Readings/Slides (my edits).pdf"
    assert mine.read_bytes() == b"%PDF-slides + my notes"
    assert not (course / "files/Readings/Slides.r1.pdf").exists()   # not kept twice
    kept = [c for c in summary.changes if c["kind"] == "keptEdits"]
    assert kept and "Slides (my edits).pdf" in kept[0]["title"]

    # A second edit, then another new version: the first kept copy isn't overwritten.
    slides.write_bytes(b"%PDF-v2 + more notes")
    fake.files[0].update(size=21, md5="m70c", updated_at="2026-09-03T00:00:00Z")
    fake.file_bytes["70"] = b"%PDF-slides-v3-longer!"
    engine.run(course_ids=[7])
    assert mine.read_bytes() == b"%PDF-slides + my notes"
    assert (course / "files/Readings/Slides (my edits 2).pdf").read_bytes() == b"%PDF-v2 + more notes"


def test_search_finds_words_inside_downloaded_documents(tmp_path, monkeypatch):
    import io
    import zipfile
    from canvasarchive import doctext
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr("ppt/slides/slide1.xml", "<p:sld><a:t>Marginal propensity to consume</a:t></p:sld>")
    fake, engine, layout, store, index = build(tmp_path)
    fake.files[0].update(display_name="Slides.pptx", filename="Slides.pptx", size=len(buf.getvalue()))
    fake.file_bytes["70"] = buf.getvalue()
    reads = []
    real = doctext.extract
    monkeypatch.setattr(doctext, "extract", lambda path: reads.append(path.name) or real(path))

    engine.run(course_ids=[7])
    hits = index.search("propensity")
    assert [h.kind for h in hits] == ["file"] and hits[0].path.endswith("Slides.pptx")

    engine.run(course_ids=[7])                       # unchanged files: not read again
    assert reads.count("Slides.pptx") == 1 and len(reads) == len(set(reads)), reads
    assert index.search("propensity")


def test_a_zip_a_teacher_uploads_is_unpacked_beside_it_safely(tmp_path):
    import io
    import zipfile
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr("Week 1/notes.txt", "hello")
        z.writestr("data.csv", "a,b\n1,2\n")
        z.writestr("../../escape.txt", "should never be written")
        z.writestr("/abs.txt", "nor this")
    fake, engine, layout, store, index = build(tmp_path)
    fake.files[0].update(display_name="Pack.zip", filename="pack.zip", size=len(buf.getvalue()))
    fake.file_bytes["70"] = buf.getvalue()
    engine.run(course_ids=[7])
    folder = layout.course_dir("ECON101", 7) / "files/Readings/Pack (unzipped)"
    assert (folder / "Week 1/notes.txt").read_text() == "hello"
    assert (folder / "data.csv").is_file()
    assert not any(p.name == "escape.txt" for p in layout.root.parent.rglob("escape.txt"))
    assert not (folder / "abs.txt").exists()          # absolute paths are skipped too
    assert (layout.course_dir("ECON101", 7) / "files/Readings/Pack.zip").is_file()


def test_files_over_the_size_limit_are_skipped_and_said_so(tmp_path):
    from canvasarchive.pipeline import MediaPreferences
    fake, engine, layout, store, index = build(tmp_path)
    engine.media = MediaPreferences(max_file_bytes=10)
    engine.run(course_ids=[7])
    course = layout.course_dir("ECON101", 7)
    assert not (course / "files/Readings/Slides.pdf").exists()       # Canvas says 11 bytes: over 10
    assert (course / "files/Readings/diagram.png").is_file()         # small enough
    slides = store.record(7, "file", "70")
    assert slides["local_path"] is None and "size limit" in (slides["extra"].get("skipped") or "")
    # Raising the limit later downloads it on the next sync.
    engine.media = MediaPreferences()
    engine.run(course_ids=[7])
    assert (course / "files/Readings/Slides.pdf").is_file()
