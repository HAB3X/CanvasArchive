import pytest

from canvasarchive import grades as g
from canvasarchive.exporter import StaticSiteExporter
from tests.test_engine import build


def test_weighted_percentage_matches_canvas():
    groups = [g.WeightedGroup(20, [g.ScoredItem(20, 18)]), g.WeightedGroup(80, [g.ScoredItem(100, 75)])]
    assert g.weighted_course_percentage(groups) == pytest.approx(78.0)


def test_ungraded_group_renormalises_and_unweighted_falls_back():
    groups = [g.WeightedGroup(50, [g.ScoredItem(10, 8)]), g.WeightedGroup(50, [g.ScoredItem(10, None)])]
    assert g.weighted_course_percentage(groups) == pytest.approx(80.0)
    flat = [g.WeightedGroup(0, [g.ScoredItem(10, 5), g.ScoredItem(10, 10)])]
    assert g.weighted_course_percentage(flat) == pytest.approx(75.0)
    assert g.weighted_course_percentage([g.WeightedGroup(0, [])]) is None


def test_excused_and_zero_point_items_are_ignored():
    items = [g.ScoredItem(10, 9), g.ScoredItem(10, 0, excused=True), g.ScoredItem(0, 5)]
    assert g.simple_percentage(items) == pytest.approx(90.0)


def test_bands_and_gpa():
    assert g.label(90, "australia") == "HD" and g.label(78, "australia") == "D"
    assert g.label(30, "australia") == "F" and g.gpa_points(90, "australia") == 7.0
    assert g.label(72, "unitedKingdom") == "First Class" and g.gpa_points(72, "unitedKingdom") is None
    assert g.label(88, "unitedStates") == "A-" and g.label(55, "newZealand") == "C"


def test_wam_and_gpa_rollup():
    marks = [g.CourseMark(1, 80), g.CourseMark(2, 60), g.CourseMark(3, 100, is_dropped=True),
             g.CourseMark(4, None)]
    assert g.wam(marks) == pytest.approx(70.0)
    assert g.cumulative_gpa(marks, "australia") == pytest.approx((6.0 + 4.0) / 2)
    assert g.cumulative_gpa(marks, "unitedKingdom") is None
    assert g.wam([]) is None


def test_required_score_solves_exactly_and_flags_impossible():
    groups = [g.WeightedGroup(50, [g.ScoredItem(100, 80)]), g.WeightedGroup(50, [g.ScoredItem(100, None)])]
    r = g.required_score(groups, 1, 0, 85)
    assert r.required_points == pytest.approx(90.0) and r.is_achievable
    groups[1].items[0].score = r.required_points
    assert g.weighted_course_percentage(groups) == pytest.approx(85.0)
    hard = [g.WeightedGroup(50, [g.ScoredItem(100, 40)]), g.WeightedGroup(50, [g.ScoredItem(100, None)])]
    r = g.required_score(hard, 1, 0, 95)
    assert not r.is_achievable and r.required_points > 100
    assert g.required_score(groups, 5, 0, 50) is None


def test_courses_needed_and_projection():
    cs = [g.CourseMark(1, 60), g.CourseMark(2, 60)]
    k = g.courses_needed(cs, 70, 90)
    assert g.project_wam(cs, k, 90)["projected_wam"] >= 70 - 1e-9
    assert g.courses_needed([g.CourseMark(1, 50)], 70, 65) is None
    assert g.courses_needed([g.CourseMark(1, 90)], 70, 95) == 0


def test_course_percentage_from_synced_archive(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    # 33 / 40 from the fake submission, in the single 40%-weight group
    assert g.course_percentage(store, 7) == pytest.approx(82.5)
    rows = g.course_groups(store, 7)
    assert rows[0][0] == "Essays" and rows[0][1].weight_percent == 40


def test_exporter_writes_a_grades_page(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    page = (layout.course_dir("ECON101", 7) / "grades.html").read_text(encoding="utf-8")
    assert "82.5%" in page and "33" in page and "Essays" in page and "HD" in page


def test_class_statistics_and_a_grades_spreadsheet(tmp_path):
    import csv
    fake, engine, layout, store, index = build(tmp_path)
    fake.assignments[0]["score_statistics"] = {"min": 12, "max": 39, "mean": 28.4}
    engine.run(course_ids=[7])
    # The request asked Canvas for the statistics:
    asked = [r for r in fake.requests if r.url.path.endswith("/courses/7/assignments")]
    assert "score_statistics" in str(asked[-1].url)
    StaticSiteExporter(store, layout).export()
    course = layout.course_dir("ECON101", 7)
    page = (course / "grades.html").read_text(encoding="utf-8")
    assert "class mean 28.4" in page and "low 12" in page and "high 39" in page
    assert 'href="grades.csv"' in page
    rows = list(csv.DictReader((course / "grades.csv").open(encoding="utf-8-sig", newline="")))
    essay = next(r for r in rows if r["Assignment"] == "Assignment 1: Essay")
    assert essay["Score"] == "33" and essay["Out of"] == "40" and essay["Percent"] == "82.5"
    assert essay["Class mean"] == "28.4" and essay["Due"].startswith("2026-09-01")


def test_a_deadlines_only_calendar(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    deadlines = (layout.root / "deadlines.ics").read_text(encoding="utf-8")
    everything = (layout.root / "calendar.ics").read_text(encoding="utf-8")
    assert "Assignment 1: Essay" in deadlines
    assert "Midterm review session" in everything and "Midterm review session" not in deadlines
    assert 'href="deadlines.ics"' in layout.index_html.read_text(encoding="utf-8")


def test_the_course_grading_scale_when_canvas_shows_it(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    fake.grading_standards = [{"id": 3, "title": "Griffith grades", "grading_scheme": [
        {"name": "HD", "value": 0.85}, {"name": "D", "value": 0.75}, {"name": "F", "value": 0}]}]
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    page = (layout.course_dir("ECON101", 7) / "grades.html").read_text(encoding="utf-8")
    assert "Griffith grades" in page and "<td>HD</td><td>85% and above</td>" in page
