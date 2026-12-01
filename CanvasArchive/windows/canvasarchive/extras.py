"""Course-level extras beyond the core content: your official grade, calendar
events, teaching staff and sections, learning-outcome results.

Everything here is *optional detail*: Canvas hides much of it from students, so
a 401/403/404 is "not offered to you", never a failure.
"""

from __future__ import annotations

import json
from typing import Any, Callable, Optional

from . import html_scan as hs
from .content_hasher import signature
from .textutil import plain_text


def _dicts(value: Any) -> list[dict]:
    return [x for x in value if isinstance(x, dict)] if isinstance(value, list) else []


def _int(v: Any) -> Optional[int]:
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def _h(obj: Any) -> str:
    return signature([json.dumps(obj, sort_keys=True, default=str)])


class ExtrasMixin:
    """Mixed into SyncEngine; relies on its client, _silent and _list helpers."""

    _uid: Optional[int] = None

    def _user_id(self) -> Optional[int]:
        if self._uid is None:
            me = self._silent(lambda: self.client.get_json("users/self"))
            if isinstance(me, dict):
                self._uid = _int(me.get("id"))
        return self._uid

    # ------------------------------------------------------------------ course
    def _course_extras(self, course_id: int, mark: Callable[[str, str], None]
                       ) -> tuple[list[tuple[str, str, dict]], set[str]]:
        """((kind, key, fields) records, kinds whose listing did not succeed).

        A listing that failed must not make previously saved records look
        removed, so the caller skips orphan-marking for those kinds.
        """
        out: list[tuple[str, str, dict]] = []
        skip: set[str] = set()

        def add(kind: str, key: str, fields: dict) -> None:
            mark(kind, key)
            fields.setdefault("action", "scan")
            fields.setdefault("content_hash", _h(fields.get("extra") or fields.get("title")))
            out.append((kind, key, fields))

        # ---- your official grade
        enr = self._optional(lambda: self._list(f"courses/{course_id}/enrollments", {
            "user_id": "self", "type[]": ["StudentEnrollment"], "state[]": ["active", "completed"]}))
        if enr is None:
            skip.add("courseGrade")
        for e in _dicts(enr):
            g = e.get("grades") if isinstance(e.get("grades"), dict) else {}
            if g or e.get("computed_current_score") is not None:
                add("courseGrade", "enrollment", {"title": "Official grade", "extra": {
                    "current_score": g.get("current_score", e.get("computed_current_score")),
                    "final_score": g.get("final_score", e.get("computed_final_score")),
                    "current_grade": g.get("current_grade", e.get("computed_current_grade")),
                    "final_grade": g.get("final_grade", e.get("computed_final_grade")),
                    "unposted_current_score": g.get("unposted_current_score"),
                    "unposted_current_grade": g.get("unposted_current_grade"),
                    "html_url": g.get("html_url") or e.get("html_url")}})
                break

        # ---- teaching staff + sections
        users = self._optional(lambda: self._list(f"courses/{course_id}/users", {
            "enrollment_type[]": ["teacher", "ta", "designer"], "include[]": ["enrollments", "email"]}))
        if users is None:
            skip.add("person")
        for u in _dicts(users):
            uid = _int(u.get("id"))
            if uid is None:
                continue
            roles = sorted({str(en.get("type", "")).replace("Enrollment", "")
                            for en in _dicts(u.get("enrollments"))}) or ["Staff"]
            add("person", str(uid), {"title": u.get("name") or u.get("short_name") or str(uid),
                                     "canvas_id": uid,
                                     "extra": {"roles": roles, "email": u.get("email"),
                                               "short_name": u.get("short_name"),
                                               "login_id": u.get("login_id")}})
        secs = self._optional(lambda: self._list(f"courses/{course_id}/sections"))
        if secs is None:
            skip.add("section")
        for sec in _dicts(secs):
            sid = _int(sec.get("id"))
            if sid is not None:
                add("section", str(sid), {"title": sec.get("name") or str(sid), "canvas_id": sid,
                                          "extra": {"start_at": sec.get("start_at"),
                                                    "end_at": sec.get("end_at")}})

        # ---- calendar events
        events = self._optional(lambda: self._list("calendar_events", {
            "context_codes[]": [f"course_{course_id}"], "type": "event", "all_events": "true"}))
        if events is None:
            skip.add("event")
        for ev in _dicts(events):
            eid = _int(ev.get("id"))
            if eid is None:
                continue
            add("event", str(eid), {
                "title": ev.get("title") or "Event", "canvas_id": eid,
                "posted_at": ev.get("start_at"),
                "extra": {"start_at": ev.get("start_at"), "end_at": ev.get("end_at"),
                          "all_day": bool(ev.get("all_day")), "location": ev.get("location_name"),
                          "address": ev.get("location_address"), "html_url": ev.get("html_url"),
                          "description": plain_text(ev.get("description") or "")}})

        # ---- the course's grading scale (letter-grade bands), when students may see it
        scales = self._optional(lambda: self._list(f"courses/{course_id}/grading_standards"))
        if scales is None:
            skip.add("gradingScale")
        for sc in _dicts(scales):
            sid = _int(sc.get("id"))
            bands = [{"name": b.get("name"), "value": b.get("value")} for b in _dicts(sc.get("grading_scheme"))
                     if isinstance(b.get("value"), (int, float)) and b.get("name")]
            if sid is not None and bands:
                add("gradingScale", str(sid), {"title": sc.get("title") or "Grading scale", "canvas_id": sid,
                                               "extra": {"bands": bands}})

        # ---- learning outcomes (the student's own results)
        uid = self._user_id()
        if uid is not None:
            res = self._optional(lambda: self.client.get_json(
                f"courses/{course_id}/outcome_results",
                {"user_ids[]": [uid], "include[]": ["outcomes"]}))
            if res is None:
                skip.add("outcome")
            if isinstance(res, dict):
                titles = {_int(o.get("id")): o for o in _dicts((res.get("linked") or {}).get("outcomes"))}
                for r in _dicts(res.get("outcome_results")):
                    oid = _int(((r.get("links") or {}).get("learning_outcome")))
                    meta = titles.get(oid, {})
                    key = str(r.get("id") or f"{oid}-{r.get('submitted_or_assessed_at')}")
                    add("outcome", key, {
                        "title": meta.get("title") or f"Outcome {oid}",
                        "extra": {"score": r.get("score"), "possible": r.get("possible"),
                                  "percent": r.get("percent"), "mastery": r.get("mastery"),
                                  "assessed_at": r.get("submitted_or_assessed_at"),
                                  "mastery_points": meta.get("mastery_points")}})
        else:
            skip.add("outcome")
        return out, skip


# ---------------------------------------------------------------------------
# groups
# ---------------------------------------------------------------------------
class GroupsMixin:
    """Student groups of a course: their files, pages and discussions."""

    def _fetch_groups(self, course_id: int, cancel) -> tuple[list[dict], bool]:
        """(groups, complete). `complete` is False if any listing failed."""
        mine = self._optional(lambda: self._list("users/self/groups"))
        out: list[dict] = []
        complete = mine is not None
        for gr in _dicts(mine):
            if cancel.is_cancelled:
                break
            if _int(gr.get("course_id")) != course_id:
                continue
            gid = _int(gr.get("id"))
            if gid is None:
                continue
            raw_files = self._optional(lambda: self._list(f"groups/{gid}/files"))
            raw_folders = self._optional(lambda: self._list(f"groups/{gid}/folders"))
            raw_pages = self._optional(lambda: self._list(f"groups/{gid}/pages"))
            raw_topics = self._optional(lambda: self._list(f"groups/{gid}/discussion_topics"))
            complete = complete and None not in (raw_files, raw_folders, raw_pages, raw_topics)
            files, folders = _dicts(raw_files), _dicts(raw_folders)
            pages = []
            for p in _dicts(raw_pages):
                slug = p.get("url")
                full = self._silent(lambda: self.client.get_json(f"groups/{gid}/pages/{slug}"))
                pages.append({"slug": slug, "title": p.get("title") or slug,
                              "updated_at": p.get("updated_at"),
                              "body": full.get("body") if isinstance(full, dict) else None})
            topics = []
            for t in _dicts(raw_topics):
                tid = _int(t.get("id"))
                if tid is None:
                    continue
                view = self._silent(lambda: self.client.get_json(
                    f"groups/{gid}/discussion_topics/{tid}/view"))
                entries = self._flatten_entries(view.get("view") or [], 0, None) \
                    if isinstance(view, dict) else []
                topics.append({**self._topic_dict(t, bool(t.get("is_announcement"))),
                               "id": tid, "entries": entries})
            out.append({"id": gid, "name": gr.get("name") or f"Group {gid}",
                        "description": gr.get("description"),
                        "members": gr.get("members_count"),
                        "files": [self._file_dict(f) for f in files],
                        "folder_names": {_int(f.get("id")): f.get("full_name") or ""
                                         for f in folders},
                        "pages": pages, "topics": topics})
        return out, complete


# ---------------------------------------------------------------------------
# things that belong to you, not to a course
# ---------------------------------------------------------------------------
class UserLevelMixin:
    """Inbox, planner notes, personal calendar events and personal files."""

    def _fetch_user_level(self, ledger, cancel) -> dict:
        data: dict = {"conversations": [], "notes": [], "events": [], "files": [],
                      "folder_names": {}}
        # ---- inbox: every scope, de-duplicated
        seen: dict[int, dict] = {}
        failures_before = len(ledger.entries)
        for scope in ("inbox", "sent", "archived"):
            if cancel.is_cancelled:
                break
            lst = self._guard_optional("conversation", scope, "fetchingMetadata", ledger,
                                       lambda: self._list("conversations", {"scope": scope}))
            for c in _dicts(lst):
                cid = _int(c.get("id"))
                if cid is not None and cid not in seen:
                    seen[cid] = c
        data["conversation_index"] = seen
        data["no_orphan"] = {"conversation"} if len(ledger.entries) > failures_before else set()

        # ---- planner notes + personal calendar events
        notes = self._optional(lambda: self._list("planner_notes"))
        data["notes"] = [{"id": _int(n.get("id")), "title": n.get("title") or "Note",
                          "details": n.get("details"), "todo_date": n.get("todo_date"),
                          "course_id": _int(n.get("course_id"))}
                         for n in _dicts(notes) if _int(n.get("id")) is not None]
        uid = self._user_id()
        if uid is not None:
            ev = self._silent(lambda: self._list("calendar_events", {
                "context_codes[]": [f"user_{uid}"], "type": "event", "all_events": "true"}))
            data["events"] = [e for e in _dicts(ev) if _int(e.get("id")) is not None]

        # ---- personal files (outside any course)
        folders = self._optional(lambda: self._list("users/self/folders"))
        data["folder_names"] = {_int(f.get("id")): f.get("full_name") or ""
                                for f in _dicts(folders)}
        files = self._optional(lambda: self._list("users/self/files"))
        data["files"] = [self._file_dict(f) for f in _dicts(files)]
        return data

    def _fetch_conversation(self, cid: int, ledger) -> Optional[dict]:
        full = self._guard_optional("conversation", str(cid), "fetchingMetadata", ledger,
                                    lambda: self.client.get_json(f"conversations/{cid}"))
        return full if isinstance(full, dict) else None


def conversation_html(conv: dict, attachment_href: Callable[[dict], str]) -> str:
    """An inbox thread as a standalone page. Message bodies are plain text."""
    e = hs.encode_text
    people = {_int(p.get("id")): p.get("name") or p.get("full_name") or str(p.get("id"))
              for p in _dicts(conv.get("participants"))}
    subject = conv.get("subject") or "(no subject)"
    out = [f"<h1>{e(subject)}</h1>"]
    if people:
        out.append('<p class="muted">With: ' + e(", ".join(sorted(people.values()))) + "</p>")
    msgs = sorted(_dicts(conv.get("messages")), key=lambda m: m.get("created_at") or "")
    for m in msgs:
        who = people.get(_int(m.get("author_id")), "Unknown")
        body = e(m.get("body") or "").replace("\n", "<br>")
        out.append(f'<article class="message"><p><strong>{e(who)}</strong> '
                   f'<span class="muted">{e(m.get("created_at") or "")}</span></p><p>{body}</p>')
        for a in _dicts(m.get("attachments")):
            name = a.get("display_name") or a.get("filename") or str(a.get("id"))
            out.append(f'<p>\U0001F4CE <a href="{attachment_href(a)}">{e(name)}</a></p>')
        out.append("</article>")
    return ("<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
            f"<title>{e(subject)}</title></head><body>" + "\n".join(out) + "</body></html>")
