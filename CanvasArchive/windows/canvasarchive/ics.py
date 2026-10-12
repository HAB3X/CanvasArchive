"""iCalendar (RFC 5545) export of assignment due / lock dates.

Port of App/ICSExporter.swift. Fixes one thing on the way: content-line folding
here keeps every physical line to 75 octets *including* the leading space of a
continuation line (the Swift version allowed 76 on continuations).
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Optional

from .store import Store
from .textutil import parse_iso

PRODID = "-//CanvasArchive//Due Dates//EN"


@dataclass
class Event:
    uid: str
    summary: str
    start: datetime
    end: datetime
    alarm_lead_minutes: Optional[int] = None
    description: Optional[str] = None


@dataclass
class DueItem:
    assignment_id: int
    course_code: str
    name: str
    due_at: Optional[datetime]
    lock_at: Optional[datetime] = None


def utc_timestamp(d: datetime) -> str:
    return d.astimezone(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def escape(raw: str) -> str:
    s = raw.replace("\\", "\\\\")
    s = s.replace("\r\n", "\\n").replace("\n", "\\n").replace("\r", "\\n")
    return s.replace(",", "\\,").replace(";", "\\;")


def fold(line: str, max_octets: int = 75) -> str:
    if len(line.encode("utf-8")) <= max_octets:
        return line
    pieces: list[str] = []
    current, used, limit = "", 0, max_octets
    for ch in line:
        size = len(ch.encode("utf-8"))
        if used + size > limit:
            pieces.append(current)
            current, used, limit = "", 0, max_octets - 1   # room for the leading space
        current += ch
        used += size
    pieces.append(current)
    return "\r\n ".join(pieces)


def calendar(events: list[Event], dtstamp: datetime) -> str:
    lines = ["BEGIN:VCALENDAR", "VERSION:2.0", f"PRODID:{escape(PRODID)}",
             "CALSCALE:GREGORIAN", "METHOD:PUBLISH"]
    stamp = utc_timestamp(dtstamp)
    for e in events:
        lines += ["BEGIN:VEVENT", f"UID:{escape(e.uid)}", f"DTSTAMP:{stamp}",
                  f"DTSTART:{utc_timestamp(e.start)}", f"DTEND:{utc_timestamp(e.end)}",
                  f"SUMMARY:{escape(e.summary)}"]
        if e.description:
            lines.append(f"DESCRIPTION:{escape(e.description)}")
        if e.alarm_lead_minutes is not None:
            lines += ["BEGIN:VALARM", "ACTION:DISPLAY", f"DESCRIPTION:{escape(e.summary)}",
                      f"TRIGGER:-PT{e.alarm_lead_minutes}M", "END:VALARM"]
        lines.append("END:VEVENT")
    lines.append("END:VCALENDAR")
    return "\r\n".join(fold(l) for l in lines) + "\r\n"


def calendar_for_items(items: list[DueItem], include_lock_dates: bool, dtstamp: datetime) -> str:
    events: list[Event] = []
    for it in items:
        if it.due_at:
            events.append(Event(f"canvasarchive-assignment-{it.assignment_id}-due",
                                f"{it.course_code} \u2014 {it.name}", it.due_at, it.due_at,
                                24 * 60, "Assignment due date (exported from CanvasArchive)."))
        if include_lock_dates and it.lock_at:
            events.append(Event(f"canvasarchive-assignment-{it.assignment_id}-lock",
                                f"Locks \u2014 {it.course_code} \u2014 {it.name}", it.lock_at,
                                it.lock_at, None,
                                "Assignment locks; no further submissions after this."))
    events.sort(key=lambda e: e.start)
    return calendar(events, dtstamp)


def calendar_for_store(store: Store, dtstamp: datetime) -> str:
    """Due/lock dates plus calendar events and planner notes."""
    base = calendar_for_items(due_items_from_store(store), True, dtstamp)
    extra: list[Event] = []
    for c in store.courses():
        for ev in store.records(c["canvas_id"], "event", include_orphans=False):
            start = parse_iso(ev["extra"].get("start_at"))
            if start:
                end = parse_iso(ev["extra"].get("end_at")) or start
                extra.append(Event(f"canvasarchive-event-{ev['key']}", f"{c['code']} \u2014 {ev['title']}",
                                   start, end, None, ev["extra"].get("description") or None))
    for ev in store.records(0, "userEvent", include_orphans=False):
        start = parse_iso(ev["extra"].get("start_at"))
        if start:
            extra.append(Event(f"canvasarchive-userevent-{ev['key']}", ev["title"], start,
                               parse_iso(ev["extra"].get("end_at")) or start, None, None))
    for n in store.records(0, "plannerNote", include_orphans=False):
        due = parse_iso(n.get("posted_at"))
        if due:
            extra.append(Event(f"canvasarchive-note-{n['key']}", f"To do \u2014 {n['title']}", due, due,
                               None, n["extra"].get("details") or None))
    if not extra:
        return base
    # merge: the Event objects from due dates were already rendered; render extras and splice
    tail = calendar(sorted(extra, key=lambda e: e.start), dtstamp)
    body = tail.split("BEGIN:VEVENT", 1)
    if len(body) < 2:
        return base
    events_text = "BEGIN:VEVENT" + body[1].rsplit("END:VCALENDAR", 1)[0]
    return base.rsplit("END:VCALENDAR", 1)[0] + events_text + "END:VCALENDAR\r\n"


def due_items_from_store(store: Store) -> list[DueItem]:
    items: list[DueItem] = []
    for c in store.courses():
        for a in store.records(c["canvas_id"], "assignment", include_orphans=False):
            e = a["extra"]
            due = parse_iso(e.get("due_at"))
            lock = parse_iso(a.get("lock_at"))
            if due or lock:
                items.append(DueItem(a.get("canvas_id") or 0, c["code"], a["title"], due, lock))
    return items
