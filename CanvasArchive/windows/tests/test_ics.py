from datetime import datetime, timezone

from canvasarchive import ics
from canvasarchive.exporter import StaticSiteExporter
from tests.test_engine import build

STAMP = datetime(2026, 8, 1, 12, 0, 0, tzinfo=timezone.utc)


def test_calendar_shape_and_escaping():
    item = ics.DueItem(5, "ECON101", "Essay, part 1; final\nsubmission",
                       datetime(2026, 9, 1, 0, 0, 0, tzinfo=timezone.utc))
    text = ics.calendar_for_items([item], False, STAMP)
    assert text.startswith("BEGIN:VCALENDAR\r\n") and text.endswith("END:VCALENDAR\r\n")
    assert "DTSTART:20260901T000000Z\r\n" in text
    assert "SUMMARY:ECON101 \u2014 Essay\\, part 1\; final\\nsubmission\r\n" in text
    assert "TRIGGER:-PT1440M" in text
    assert "UID:canvasarchive-assignment-5-due" in text


def test_lock_dates_only_when_requested_and_sorted():
    a = ics.DueItem(1, "X", "late", datetime(2026, 9, 5, tzinfo=timezone.utc),
                    datetime(2026, 9, 9, tzinfo=timezone.utc))
    b = ics.DueItem(2, "X", "early", datetime(2026, 9, 1, tzinfo=timezone.utc))
    without = ics.calendar_for_items([a, b], False, STAMP)
    with_lock = ics.calendar_for_items([a, b], True, STAMP)
    assert without.count("BEGIN:VEVENT") == 2 and with_lock.count("BEGIN:VEVENT") == 3
    assert without.index("early") < without.index("late")


def test_fold_never_exceeds_75_octets_and_never_splits_a_character():
    line = "SUMMARY:" + "é" * 120
    folded = ics.fold(line)
    parts = folded.split("\r\n")
    assert all(len(p.encode()) <= 75 for p in parts)
    assert all(p.startswith(" ") for p in parts[1:])
    assert "".join([parts[0]] + [p[1:] for p in parts[1:]]) == line
    assert ics.fold("short") == "short"


def test_from_synced_archive(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    items = ics.due_items_from_store(store)
    assert [(i.course_code, i.name) for i in items] == [("ECON101", "Assignment 1: Essay")]
    StaticSiteExporter(store, layout).export()
    cal = (layout.root / "calendar.ics").read_text(encoding="utf-8")
    assert "Assignment 1: Essay" in cal and "DTSTART:20260901T000000Z" in cal
