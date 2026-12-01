"""Incremental sync engine — port of Sync/IncrementalSyncEngine.swift.

Flow (same shape as the Swift engine):
  discover_courses -> plan (read-only diff) -> run:
    per course, on worker threads:  fetch graph -> localize bodies -> write
    section HTML -> download assets -> build a CourseResult (no store writes)
    on the calling thread:           apply each CourseResult to the store + index

Retention: Canvas removing an item is never a delete here — records are flagged
`orphaned` and the bytes stay on disk.
"""

from __future__ import annotations

import os
import re
import shutil
import threading
from contextlib import contextmanager
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Optional
from urllib.parse import quote, unquote

from . import html_scan as hs
from . import doctext, resume, syncdiff, unzip
from .client import CanvasClient, CanvasError, NotFoundError, SignedOutError, UnauthorizedError
from .content_hasher import hash_html, signature
from .fsutil import file_sha256, replace_with_retry
from .extras import ExtrasMixin, GroupsMixin, UserLevelMixin, conversation_html
from .layout import ArchiveLayout
from .lock import ArchiveLock, SyncInProgress  # noqa: F401  (re-exported)
from .pipeline import AssetPipeline, MediaPreferences
from .references import (
    DefaultPathPlanner, DiscoveredAssetRef, FileNameHint, Kind, sanitize_component,
)
from .search import SearchIndex
from .store import Store
from .textutil import iso, parse_iso, plain_text, redact

Progress = Callable[[str, Optional[int], int, int, str], None]


# --------------------------------------------------------------------------
# small value types
# --------------------------------------------------------------------------
# record kinds whose creation/update is worth telling the student about
NEWS_KINDS = frozenset({"syllabus", "page", "assignment", "quiz", "announcement", "discussion",
                        "file", "groupPage", "groupDiscussion", "conversation", "event",
                        "courseGrade", "person", "myFile"})

PLANNED_KINDS = frozenset({"syllabus", "page", "assignment", "quiz", "announcement",
                           "discussion", "module", "moduleItem", "file"})


class PlanRejected(Exception):
    pass


class InsufficientSpace(Exception):
    """Not enough free disk space for the planned download."""


class Cancellation:
    def __init__(self) -> None:
        self._event = threading.Event()

    def cancel(self) -> None:
        self._event.set()

    @property
    def is_cancelled(self) -> bool:
        return self._event.is_set()


@dataclass
class RunOptions:
    max_concurrent_courses: int = 3
    plan_max_age: float = 900.0
    fail_fast_threshold: Optional[int] = None


@dataclass
class PlannedItem:
    kind: str
    key: str
    action: str
    reason: str
    bytes_estimate: int = 0


@dataclass
class CoursePlan:
    course_id: int
    name: str
    items: list[PlannedItem] = field(default_factory=list)

    @property
    def download_estimate(self) -> int:
        return sum(i.bytes_estimate for i in self.items)

    @property
    def is_noop(self) -> bool:
        return all(i.action == syncdiff.UNCHANGED for i in self.items)

    def count(self, action: str) -> int:
        return sum(1 for i in self.items if i.action == action)


@dataclass
class SyncPlan:
    plans: list[CoursePlan]
    generated_at: datetime = field(default_factory=lambda: datetime.now(timezone.utc))

    @property
    def course_ids(self) -> list[int]:
        return [p.course_id for p in self.plans]

    @property
    def total_items(self) -> int:
        return sum(len(p.items) for p in self.plans)

    @property
    def download_estimate(self) -> int:
        return sum(p.download_estimate for p in self.plans)

    def items(self, action: str) -> int:
        return sum(p.count(action) for p in self.plans)

    def is_fresh(self, max_age: float = 900.0, now: Optional[datetime] = None) -> bool:
        now = now or datetime.now(timezone.utc)
        return (now - self.generated_at).total_seconds() <= max_age


@dataclass
class RunSummary:
    started_at: datetime
    finished_at: datetime
    course_ids: list[int]
    items_discovered: int = 0
    items_updated: int = 0
    bytes_downloaded: int = 0
    request_count: int = 0
    cancelled: bool = False
    failures: list[dict] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)
    changes: list[dict] = field(default_factory=list)


class _NullBatch:
    def __enter__(self):
        return None

    def __exit__(self, *a):
        return False


class FailureLedger:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.entries: list[dict] = []

    def record(self, kind: str, key: str, phase: str, error: object) -> None:
        with self._lock:
            self.entries.append({"kind": kind, "key": key, "phase": phase,
                                 "message": redact(str(error))})

    def extend(self, entries: list[dict]) -> None:
        with self._lock:
            self.entries.extend(entries)


_SECRET_PARAMS = re.compile(
    r"(?i)([?&](?:verifier|token|access_token|session|signature|x-amz-[a-z0-9-]+|"
    r"policy|key-pair-id|expires)=)[^&#]*")


def strip_secrets(url: Optional[str]) -> Optional[str]:
    """Canvas file URLs carry a verifier token; the archive database is a file
    people share, so it must not keep one."""
    if not url:
        return url
    cleaned = _SECRET_PARAMS.sub(lambda m: m.group(1) + "REDACTED", url)
    return cleaned


def _int(v: Any) -> Optional[int]:
    """Canvas is asked for string ids (`canvas-string-ids`); normalise."""
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def safe_stem(raw: str, fallback: str = "untitled") -> str:
    bad = '/\\?%*:|"<>\x00'
    cleaned = "".join("-" if (c in bad or ord(c) < 32) else c for c in raw).strip()
    cleaned = cleaned.replace("  ", " ")
    return cleaned[:120] if cleaned else fallback


def superseded_relative_path(live: str, revision: int) -> str:
    p = Path(live)
    name = f"{p.stem}.r{revision}{p.suffix}"
    return str(p.with_name(name)).replace("\\", "/")


def edited_copy_path(live: Path) -> Path:
    """Where the student's own edited copy goes: `Slides (my edits).pdf`, then
    `Slides (my edits 2).pdf` and on, never over an earlier one."""
    n = 1
    while True:
        label = "my edits" if n == 1 else f"my edits {n}"
        candidate = live.with_name(f"{live.stem} ({label}){live.suffix}")
        if not candidate.exists():
            return candidate
        n += 1


def _score_statistics(raw: Any) -> Optional[dict]:
    """The class's mean/min/max for an assignment, when the teacher shows them
    (`include[]=score_statistics`); numbers only."""
    if not isinstance(raw, dict):
        return None
    stats = {k: raw[k] for k in ("mean", "min", "max", "median", "lower_q", "upper_q")
             if isinstance(raw.get(k), (int, float)) and not isinstance(raw.get(k), bool)}
    return stats or None


def _dicts(value: Any) -> list[dict]:
    """The dict entries of a list Canvas sent; anything else (null, junk) is dropped."""
    return [x for x in value if isinstance(x, dict)] if isinstance(value, list) else []


def _attachments(raw: Any) -> list[dict]:
    """Canvas file objects on a topic / entry (`attachments`, or a single `attachment`)."""
    items = raw if isinstance(raw, list) else ([raw] if isinstance(raw, dict) else [])
    out = []
    for a in items:
        if not isinstance(a, dict) or _int(a.get("id")) is None:
            continue
        out.append({"id": _int(a["id"]),
                    "name": a.get("display_name") or a.get("filename") or str(a["id"]),
                    "url": a.get("url"), "size": a.get("size"),
                    "mime": a.get("content-type") or a.get("content_type")})
    return out


def attachment_path(topic_id: int, att: dict) -> str:
    """Course-relative home of a discussion attachment."""
    return f"discussions/attachments/{topic_id}/" + sanitize_component(f"{att['id']}-{att['name']}")


def _attachment_list_html(topic_id: int, atts: list[dict]) -> str:
    if not atts:
        return ""
    lis = []
    for a in atts:
        href = quote("attachments/" + f"{topic_id}/" + sanitize_component(f"{a['id']}-{a['name']}"),
                     safe="/")
        lis.append(f'<li><a href="{hs.encode_attribute(href)}">{hs.encode_text(a["name"])}</a></li>')
    return '<ul class="entry-attachments">' + "".join(lis) + "</ul>"


def _fmt(value: Any) -> str:
    return "" if value is None else str(value)


def quiz_html(q: dict) -> str:
    """The archived quiz page: description, settings, your attempts, questions."""
    e = hs.encode_text
    attempts_allowed = q.get("allowed_attempts")
    rows = [("Type", q.get("quiz_type")), ("Points", q.get("points")),
            ("Questions", q.get("question_count")), ("Time limit (min)", q.get("time_limit")),
            ("Allowed attempts", "unlimited" if attempts_allowed == -1 else attempts_allowed),
            ("Due", q.get("due_at")), ("Available from", q.get("unlock_at")),
            ("Available until", q.get("lock_at"))]
    meta = "".join("<tr><th>%s</th><td>%s</td></tr>" % (e(k), e(_fmt(v)))
                   for k, v in rows if v not in (None, ""))
    out = ["<h1>%s</h1>" % e(q.get("title") or "Quiz")]
    if q.get("description"):
        out.append('<div class="quiz-description">%s</div>' % q["description"])
    if meta:
        out.append('<table class="quiz-meta">%s</table>' % meta)

    attempts = q.get("attempts") or []
    if attempts:
        trs = "".join(
            "<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>" % (
                e(_fmt(a.get("attempt"))), e(_fmt(a.get("score"))), e(_fmt(a.get("kept_score"))),
                e(_fmt(a.get("finished_at"))), e(_fmt(a.get("workflow_state"))))
            for a in attempts)
        out.append('<h2>Your attempts</h2><table class="quiz-attempts"><tr><th>Attempt</th>'
                   "<th>Score</th><th>Kept</th><th>Finished</th><th>State</th></tr>" + trs +
                   "</table>")
        for a in attempts:
            if a.get("answers"):
                lis = "".join(
                    '<li><div class="qtext">%s</div><p class="your-answer"><em>Your answer:</em> %s</p></li>'
                    % (r.get("text") or e(r.get("name") or ""), e(_fmt(r.get("answer"))))
                    for r in a["answers"])
                out.append('<h3>Attempt %s — your answers</h3><ol class="quiz-answers">%s</ol>'
                           % (e(_fmt(a.get("attempt"))), lis))

    questions = q.get("questions") or []
    if questions:
        out.append('<h2>Questions</h2><ol class="quiz-questions">')
        for qu in questions:
            pts = ""
            if qu.get("points") is not None:
                pts = ' <span class="muted">(%s pts)</span>' % e(_fmt(qu["points"]))
            answers = []
            for a in qu.get("answers") or []:
                correct = bool(a.get("correct"))
                answers.append("<li%s>%s%s</li>" % (
                    ' class="correct"' if correct else "",
                    a.get("html") or e(a.get("text") or ""), " ✓" if correct else ""))
            answer_block = '<ul class="qanswers">%s</ul>' % "".join(answers) if answers else ""
            given = ""
            if qu.get("answer") not in (None, "", []):
                given = '<p class="your-answer"><em>Your answer:</em> %s</p>' % e(_fmt(qu["answer"]))
            out.append('<li><div class="qname"><strong>%s</strong>%s</div><div class="qtext">%s</div>'
                       "%s%s</li>" % (e(qu.get("name") or ""), pts, qu.get("text") or "",
                                      answer_block, given))
        out.append("</ol>")
    elif q.get("questions_unavailable"):
        out.append('<p class="muted">Canvas did not make this quiz\'s questions available '
                   "to your account.</p>")
    return "\n".join(out)


# --------------------------------------------------------------------------
# course graph
# --------------------------------------------------------------------------
@dataclass
class CourseGraph:
    course_id: int
    name: str
    code: str
    term: Optional[str] = None
    default_view: Optional[str] = None
    start_at: Optional[str] = None
    end_at: Optional[str] = None
    updated_at: Optional[str] = None
    syllabus_body: Optional[str] = None
    image_url: Optional[str] = None
    apply_weights: bool = True
    tabs: list[dict] = field(default_factory=list)
    modules: list[dict] = field(default_factory=list)
    pages: list[dict] = field(default_factory=list)
    assignments: list[dict] = field(default_factory=list)
    assignment_groups: list[dict] = field(default_factory=list)
    quizzes: list[dict] = field(default_factory=list)
    topics: list[dict] = field(default_factory=list)
    folders: list[dict] = field(default_factory=list)
    files: list[dict] = field(default_factory=list)
    folder_names: dict[int, str] = field(default_factory=dict)


def _disk_name(f: dict) -> str:
    filename = f.get("filename") or ""
    ext = os.path.splitext(filename)[1]
    disk = f.get("display_name") or filename
    if ext and not disk.lower().endswith(ext.lower()):
        disk += ext
    return disk


def _file_obj(a: dict) -> dict:
    return {"id": _int(a.get("id")), "name": a.get("display_name") or a.get("filename"),
            "url": a.get("url"), "size": a.get("size"),
            "mime": a.get("content-type") or a.get("content_type")}


def _media_comment(m: Any) -> Optional[dict]:
    if not isinstance(m, dict) or not m.get("url"):
        return None
    return {"url": m["url"], "media_id": m.get("media_id"), "media_type": m.get("media_type"),
            "content_type": m.get("content-type") or m.get("content_type"),
            "name": m.get("display_name")}


def _submission_dict(s: Optional[dict], with_history: bool = True) -> Optional[dict]:
    if not s:
        return None
    d = {
        "workflow_state": s.get("workflow_state"), "score": s.get("score"), "grade": s.get("grade"),
        "submitted_at": s.get("submitted_at"), "graded_at": s.get("graded_at"),
        "late": bool(s.get("late")), "missing": bool(s.get("missing")),
        "excused": bool(s.get("excused")), "attempt": s.get("attempt"),
        "submission_type": s.get("submission_type"),
        "body": s.get("body"), "url": s.get("url"),
        "attachments": [_file_obj(a) for a in _dicts(s.get("attachments"))],
        "comments": [
            {"author": c.get("author_name"), "comment": c.get("comment"),
             "created_at": c.get("created_at"),
             "attachments": [_file_obj(a) for a in _dicts(c.get("attachments"))],
             "media": _media_comment(c.get("media_comment"))}
            for c in _dicts(s.get("submission_comments"))],
        "history": [],
    }
    if with_history:
        # earlier attempts (the top-level object is only the latest one)
        for v in _dicts(s.get("submission_history")):
            h = _submission_dict(v, with_history=False)
            if h and h.get("attempt") != s.get("attempt"):
                d["history"].append(h)
    return d


def feedback_path(assignment_id: int, att: dict, attempt: Optional[int] = None) -> str:
    """Course-relative home of a submitted / feedback file."""
    name = sanitize_component(f"{att['id']}-{att['name']}" if att.get("id") else att["name"])
    if attempt is not None:
        return f"submissions/{assignment_id}/attempt-{attempt}/{name}"
    return f"submissions/{assignment_id}/feedback/{name}"


def media_comment_path(assignment_id: int, m: dict) -> str:
    import hashlib as _h
    kind = (m.get("media_type") or "video").lower()
    ctype = (m.get("content_type") or "").lower()
    ext = "mp3" if (kind == "audio" or ctype.startswith("audio/")) else "mp4"
    if "/" in ctype and ctype.split("/")[1].isalnum() and len(ctype.split("/")[1]) <= 5 \
            and ctype.split("/")[0] in ("audio", "video"):
        ext = {"mpeg": "mp3", "quicktime": "mov"}.get(ctype.split("/")[1], ctype.split("/")[1])
    key = _h.sha256((m.get("media_id") or m["url"]).encode()).hexdigest()[:10]
    return f"submissions/{assignment_id}/feedback/media-{key}.{ext}"


def _href(rel: str) -> str:
    return hs.encode_attribute(quote("../" + rel, safe="/"))


def _date_utc(value: Optional[str]) -> str:
    d = parse_iso(value)
    return d.strftime("%Y-%m-%d %H:%M UTC") if d else ""


def new_quiz_html(quiz: Optional[dict]) -> str:
    """The note on a Canvas New Quiz's page, and its instructions when the
    New Quizzes service shares them with students."""
    if quiz is None:
        return ""
    out = ['<p class="canvas-archive-note"><strong>Canvas New Quiz.</strong> The questions and your answers stay '
           'in Canvas; this copy keeps the quiz details, your score and any feedback.</p>']
    instructions = (quiz.get("instructions") or "").strip()
    if instructions:
        out.append(f'<section class="quiz-instructions"><h2>Quiz instructions</h2>\n{instructions}</section>')
    return "\n".join(out) + "\n"


def submission_html(a: dict) -> str:
    """'Your submission' block appended to an assignment page: status, attempts,
    feedback (text, files, audio/video) and the rubric as marked."""
    sub = a.get("submission")
    rubric = a.get("rubric") or []
    if not sub and not rubric:
        return ""
    e = hs.encode_text
    out = ['<hr><section class="my-submission"><h2>Your submission</h2>']

    if sub:
        bits = []
        if sub.get("workflow_state"):
            bits.append(e(sub["workflow_state"]))
        if sub.get("score") is not None:
            pts = f" / {a['points']:g}" if isinstance(a.get("points"), (int, float)) else ""
            bits.append(f"score {e(_fmt(sub['score']))}{pts}")
        if sub.get("grade") and sub.get("grade") != _fmt(sub.get("score")):
            bits.append(f"grade {e(_fmt(sub['grade']))}")
        if sub.get("submitted_at"):
            bits.append("submitted " + e(_date_utc(sub["submitted_at"])))
        for flag in ("late", "missing", "excused"):
            if sub.get(flag):
                bits.append(flag)
        out.append("<p>" + " · ".join(bits) + "</p>")

        def attempt_block(v: dict, title: str, attempt_key: Optional[int]) -> None:
            lis = []
            for att in v.get("attachments", []):
                if att.get("id") and att.get("name"):
                    rel = (feedback_path(a["id"], att, attempt_key) if attempt_key is not None
                           else f"submissions/{a['id']}/" + sanitize_component(att["name"]))
                    lis.append(f'<li><a href="{_href(rel)}">{e(att["name"])}</a></li>')
            body = v.get("body")
            if not lis and not body and not v.get("url"):
                return
            out.append(f"<h3>{e(title)}</h3>")
            if v.get("submitted_at"):
                out.append(f'<p class="muted">{e(_date_utc(v["submitted_at"]))}'
                           + (f" · score {e(_fmt(v['score']))}" if v.get("score") is not None else "")
                           + "</p>")
            if lis:
                out.append("<ul>" + "".join(lis) + "</ul>")
            if v.get("url"):
                out.append(f'<p><a href="{hs.encode_attribute(v["url"])}" '
                           f'rel="noopener noreferrer">Submitted link</a></p>')
            if body:
                out.append(f'<div class="submission-body">{body}</div>')

        for h in sorted(sub.get("history") or [], key=lambda v: v.get("attempt") or 0):
            attempt_block(h, f"Attempt {h.get('attempt')}", h.get("attempt") or 0)
        attempt_block(sub, f"Attempt {sub.get('attempt')}" if sub.get("attempt") else "Latest attempt",
                      None)

        comments = sub.get("comments") or []
        if comments:
            out.append("<h3>Feedback</h3>")
            for c in comments:
                who = e(c.get("author") or "Instructor")
                when = e(_date_utc(c.get("created_at")))
                text = e(c.get("comment") or "").replace("\n", "<br>")
                parts = [f'<p><strong>{who}</strong> <span class="muted">{when}</span><br>{text}</p>']
                for att in c.get("attachments", []):
                    if att.get("id") and att.get("name"):
                        parts.append(f'<p>\U0001F4CE <a href="{_href(feedback_path(a["id"], att))}">'
                                     f'{e(att["name"])}</a></p>')
                m = c.get("media")
                if m:
                    rel = media_comment_path(a["id"], m)
                    tag = "audio" if rel.endswith(".mp3") else "video"
                    parts.append(f'<{tag} controls preload="metadata" src="{_href(rel)}"></{tag}>')
                out.append('<div class="feedback-comment">' + "".join(parts) + "</div>")

    if rubric:
        trs = []
        for r in rubric:
            earned = _fmt(r.get("earned_points"))
            trs.append(f"<tr><td>{e(r.get('description') or '')}</td>"
                       f"<td>{e(earned) or '—'} / {e(_fmt(r.get('points')))}</td>"
                       f"<td>{e(r.get('earned_comments') or '')}</td></tr>")
        out.append('<h3>Rubric</h3><table class="rubric"><tr><th>Criterion</th><th>Points</th>'
                   "<th>Comments</th></tr>" + "".join(trs) + "</table>")
    out.append("</section>")
    return "".join(out)


def _rubric(a: dict, assessment_source: Optional[dict]) -> list[dict]:
    out = []
    assessment = (assessment_source or {}).get("rubric_assessment")
    assessment = assessment if isinstance(assessment, dict) else {}
    for idx, crit in enumerate(_dicts(a.get("rubric"))):
        cid = str(crit.get("id"))
        scored = assessment.get(cid) if isinstance(assessment.get(cid), dict) else {}
        out.append({"id": cid, "description": crit.get("description") or "",
                    "long_description": crit.get("long_description"),
                    "points": crit.get("points") or 0, "earned_points": scored.get("points"),
                    "earned_comments": scored.get("comments"), "position": idx})
    return out


class SyncEngine(ExtrasMixin, GroupsMixin, UserLevelMixin):
    def __init__(self, client: CanvasClient, pipeline: AssetPipeline, layout: ArchiveLayout,
                 store: Store, index: Optional[SearchIndex] = None,
                 media: Optional[MediaPreferences] = None,
                 progress: Optional[Progress] = None,
                 vendor_source: Optional[Path] = None) -> None:
        self.client = client
        self.pipeline = pipeline
        self.layout = layout
        self.store = store
        self.index = index
        self.media = media or MediaPreferences()
        self._progress = progress
        self.vendor_source = vendor_source
        self._planner = DefaultPathPlanner()
        self._changes: list[dict] = []

    # ------------------------------------------------------------- helpers
    def _report(self, phase: str, course_id: Optional[int] = None, done: int = 0,
                total: int = 0, detail: str = "") -> None:
        if self._progress:
            try:
                self._progress(phase, course_id, done, total, detail)
            except Exception:    # a UI callback must never break a sync
                pass

    def _stop_if_signed_out(self, cancel: Cancellation) -> None:
        """Called before anything fetched is saved. Once Canvas has signed us out,
        every later answer was refused, and the many places that read a refusal
        as "hidden" or "nothing there" would save a course with most of it gone.
        Courses saved before the sign-out stay; nothing after it is saved."""
        if self.client.signed_out:
            cancel.cancel()
            raise SignedOutError()

    def _guard(self, kind: str, key: str, phase: str, ledger: FailureLedger, fn: Callable[[], Any]):
        try:
            return fn()
        except CanvasError as e:
            ledger.record(kind, key, phase, e)
        except Exception as e:   # noqa: BLE001 - one bad record must not stop the course
            ledger.record(kind, key, phase, e)
        return None

    @contextmanager
    def _section(self, ledger: FailureLedger, kind: str, key: str):
        """A malformed payload in one part of a course loses that part only."""
        try:
            yield
        except Exception as e:   # noqa: BLE001
            ledger.record(kind, key, "fetchingMetadata", e)

    def _guard_optional(self, kind: str, key: str, phase: str, ledger: FailureLedger,
                        fn: Callable[[], Any]):
        """Like _guard, but 401/403/404 mean "this course does not offer it" (a
        disabled Quizzes tab, say) and are not failures."""
        try:
            return fn()
        except (NotFoundError, UnauthorizedError):
            return None
        except Exception as e:   # noqa: BLE001
            ledger.record(kind, key, phase, e)
            return None

    @staticmethod
    def _optional(fn: Callable[[], Any]) -> Any:
        """[] when Canvas says "not offered to you" (401/403/404 — an empty,
        complete answer); None when the request failed for any other reason (so
        the caller knows it learned nothing and must not treat records as gone)."""
        try:
            return fn()
        except (NotFoundError, UnauthorizedError):
            return []
        except Exception:   # noqa: BLE001
            return None

    @staticmethod
    def _silent(fn: Callable[[], Any]) -> Any:
        """Optional detail: a 401/403/404 here is normal (the instructor hides it),
        so it is not a failure and never reaches the ledger."""
        try:
            return fn()
        except Exception:   # noqa: BLE001
            return None

    def _new_quiz(self, course_id: int, assignment_id: Optional[int]) -> dict:
        """A New Quiz's own details from the New Quizzes service (documented at
        /api/quiz/v1). Many schools don't let students read it; then the page
        only says it's a New Quiz. A refusal here is never taken as a sign-out:
        the next ordinary request would show one."""
        try:
            quiz = self.client.get_json(f"api/quiz/v1/courses/{course_id}/quizzes/{assignment_id}")
        except (CanvasError, ValueError):
            return {}
        if not isinstance(quiz, dict):
            return {}
        return {"instructions": quiz.get("instructions") if isinstance(quiz.get("instructions"), str) else ""}

    def _list(self, path: str, params: Optional[dict] = None) -> list:
        return list(self.client.paginate(path, params))

    # ------------------------------------------------------------- discover
    def discover_courses(self) -> list[dict]:
        self._report("discovering", detail="Listing courses")
        return self._list("courses", {"include[]": ["syllabus_body", "term"],
                                      "state[]": ["available", "completed"]})

    # ------------------------------------------------------------- graph
    def fetch_course_graph(self, course_id: int, with_page_bodies: bool,
                           ledger: FailureLedger, cancel: Cancellation) -> CourseGraph:
        key = str(course_id)
        g = CourseGraph(course_id, key, key)

        course = self._guard("course", key, "fetchingMetadata", ledger, lambda: self.client.get_json(
            f"courses/{course_id}", {"include[]": ["syllabus_body", "term", "course_image"]}))
        if isinstance(course, dict):
            g.name = course.get("name") or key
            g.code = course.get("course_code") or key
            g.term = (course.get("term") or {}).get("name")
            g.default_view = course.get("default_view")
            g.start_at, g.end_at = course.get("start_at"), course.get("end_at")
            g.updated_at = course.get("updated_at")
            g.syllabus_body = course.get("syllabus_body")
            g.image_url = course.get("image_download_url")
            g.apply_weights = bool(course.get("apply_assignment_group_weights", True))

        with self._section(ledger, "courseTab", key):
            tabs = self._guard("courseTab", key, "fetchingMetadata", ledger,
                               lambda: self._list(f"courses/{course_id}/tabs"))
            for t in _dicts(tabs):
                g.tabs.append({"id": str(t.get("id")), "label": t.get("label") or str(t.get("id")),
                               "position": t.get("position") or 0, "hidden": bool(t.get("hidden")),
                               "unused": (t.get("visibility") or "") == "none",
                               "url": t.get("url") or t.get("full_url")})

        with self._section(ledger, "module", key):
            # modules + items
            mods = self._guard("module", key, "fetchingMetadata", ledger, lambda: self._list(
                f"courses/{course_id}/modules", {"include[]": ["content_details"]}))
            for m in _dicts(mods):
                if cancel.is_cancelled:
                    break
                mid = _int(m.get("id"))
                items = _dicts(self._guard("moduleItem", str(mid), "fetchingMetadata", ledger,
                                           lambda: self._list(f"courses/{course_id}/modules/{mid}/items",
                                                              {"include[]": ["content_details"]})))
                g.modules.append({
                    "id": mid, "name": m.get("name") or "", "position": m.get("position") or 0,
                    "unlock_at": m.get("unlock_at"),
                    "require_sequential_progress": bool(m.get("require_sequential_progress")),
                    "published": m.get("published", True), "state": m.get("state"),
                    "updated_at": m.get("updated_at"),
                    "hash": signature([m.get("name"), str(m.get("position") or 0), m.get("state"),
                                       m.get("unlock_at")]),
                    "items": [{
                        "id": _int(it.get("id")), "title": it.get("title") or "",
                        "position": it.get("position") or 0, "indent": it.get("indent") or 0,
                        "type": it.get("type") or "", "content_id": _int(it.get("content_id")),
                        "page_url": it.get("page_url"), "external_url": it.get("external_url"),
                        "html_url": it.get("html_url"),
                        "completion_requirement": (it.get("completion_requirement") or {}).get("type"),
                        "completed": bool((it.get("completion_requirement") or {}).get("completed")),
                        "updated_at": it.get("updated_at"),
                        "hash": signature([it.get("title"), it.get("type"), it.get("page_url"),
                                           it.get("external_url"),
                                           (it.get("completion_requirement") or {}).get("type")]),
                        "locked": bool((it.get("content_details") or {}).get("locked_for_user")),
                        "unlock_at": (it.get("content_details") or {}).get("unlock_at"),
                        "lock_at": (it.get("content_details") or {}).get("lock_at"),
                        "lock_explanation": (it.get("content_details") or {}).get("lock_explanation"),
                    } for it in items]})

        with self._section(ledger, "page", key):
            # pages (+ a disabled-index fallback via module links)
            listing = self._guard("page", key, "fetchingMetadata", ledger,
                                  lambda: self._list(f"courses/{course_id}/pages")) or []
            for p in _dicts(listing):
                if cancel.is_cancelled:
                    break
                slug = p.get("url")
                body = None
                if with_page_bodies:
                    full = self._guard("page", slug, "fetchingMetadata", ledger,
                                       lambda: self.client.get_json(f"courses/{course_id}/pages/{slug}"))
                    body = full.get("body") if isinstance(full, dict) else p.get("body")
                pd = self._page_dict(p, body)
                if with_page_bodies:
                    pd["revisions"] = self._page_revisions(course_id, slug)
                g.pages.append(pd)
            seen_slugs = {p["slug"] for p in g.pages}
            linked = sorted({it["page_url"] for m in g.modules for it in m["items"]
                             if it.get("page_url")} - seen_slugs)
            for slug in linked:
                if cancel.is_cancelled:
                    break
                full = self._guard("page", slug, "fetchingMetadata", ledger,
                                   lambda: self.client.get_json(f"courses/{course_id}/pages/{slug}"))
                if isinstance(full, dict):
                    g.pages.append(self._page_dict(full, full.get("body") if with_page_bodies else None))

        with self._section(ledger, "assignment", key):
            # assignments (+ own submission, rubric)
            alist = self._guard("assignment", key, "fetchingMetadata", ledger, lambda: self._list(
                f"courses/{course_id}/assignments",
                {"include[]": ["submission", "submission_history", "all_dates",
                                   "rubric_assessment", "submission_comments", "score_statistics"]}))
            for a in _dicts(alist):
                if cancel.is_cancelled:
                    break
                aid = _int(a.get("id"))
                sub = a.get("submission")
                if not sub and (a.get("submission_types") or []):
                    fetched = self._guard("submission", str(aid), "fetchingMetadata", ledger,
                                          lambda: self.client.get_json(
                                              f"courses/{course_id}/assignments/{aid}/submissions/self",
                                              {"include[]": ["submission_comments", "rubric_assessment"]}))
                    if isinstance(fetched, dict):
                        sub = fetched
                rubric = _rubric(a, sub)
                new_quiz = self._new_quiz(course_id, aid) if a.get("is_quiz_lti_assignment") else None
                all_dates = _dicts(a.get("all_dates"))
                base = next((d for d in all_dates if d.get("base")), {})
                dues = [d.get("due_at") for d in all_dates if d.get("due_at")]
                locks = [d.get("lock_at") for d in all_dates if d.get("lock_at")]
                g.assignments.append({
                    "id": aid, "name": a.get("name") or "", "description": a.get("description"),
                    "updated_at": a.get("updated_at"),
                    "due_at": a.get("due_at") or base.get("due_at") or (min(dues) if dues else None),
                    "lock_at": a.get("lock_at") or base.get("lock_at") or (min(locks) if locks else None),
                    "unlock_at": a.get("unlock_at"), "points": a.get("points_possible"),
                    "submission_types": a.get("submission_types") or [], "html_url": a.get("html_url"),
                    "locked": bool(a.get("locked_for_user")), "lock_explanation": a.get("lock_explanation"),
                    "submission": _submission_dict(sub), "rubric": rubric,
                    "group_id": _int(a.get("assignment_group_id")),
                    "omit": bool(a.get("omit_from_final_grade")),
                    "stats": _score_statistics(a.get("score_statistics")),
                    "new_quiz": new_quiz,
                })

        with self._section(ledger, "assignmentGroup", key):
            groups = self._guard("assignmentGroup", key, "fetchingMetadata", ledger,
                                 lambda: self._list(f"courses/{course_id}/assignment_groups"))
            for gr in _dicts(groups):
                g.assignment_groups.append({"id": _int(gr.get("id")), "name": gr.get("name") or "",
                                            "weight": gr.get("group_weight") or 0,
                                            "position": gr.get("position") or 0})

        with self._section(ledger, "quiz", key):
            # quizzes (classic). Details need the questions endpoint, which is often
            # closed to students, so fall back to the attempt's own question list.
            qlist = self._guard_optional("quiz", key, "fetchingMetadata", ledger,
                                        lambda: self._list(f"courses/{course_id}/quizzes"))
            for q in _dicts(qlist):
                if cancel.is_cancelled:
                    break
                qid = _int(q.get("id"))
                d = {"id": qid, "title": q.get("title") or "", "description": q.get("description"),
                     "quiz_type": q.get("quiz_type"), "due_at": q.get("due_at"),
                     "lock_at": q.get("lock_at"), "unlock_at": q.get("unlock_at"),
                     "points": q.get("points_possible"), "question_count": q.get("question_count"),
                     "time_limit": q.get("time_limit"), "allowed_attempts": q.get("allowed_attempts"),
                     "locked": bool(q.get("locked_for_user")), "lock_explanation": q.get("lock_explanation"),
                     "html_url": q.get("html_url"), "published": q.get("published", True),
                     "updated_at": q.get("updated_at"), "attempts": [], "questions": [],
                     "questions_unavailable": False}
                if with_page_bodies:
                    subs = self._silent(lambda: self.client.get_json(
                        f"courses/{course_id}/quizzes/{qid}/submissions"))
                    attempts = (subs or {}).get("quiz_submissions") if isinstance(subs, dict) else None
                    d["attempts"] = [{k: a.get(k) for k in ("id", "attempt", "score", "kept_score",
                                                            "started_at", "finished_at", "time_spent",
                                                            "workflow_state", "quiz_points_possible")}
                                     for a in (attempts or [])]
                    for att in d["attempts"]:
                        if att.get("id") is None:
                            continue
                        sq = self._silent(lambda: self.client.get_json(
                            f"quiz_submissions/{att['id']}/questions"))
                        given = (sq or {}).get("quiz_submission_questions") \
                            if isinstance(sq, dict) else None
                        att["answers"] = [
                            {"name": r.get("question_name"), "text": r.get("question_text"),
                             "answer": r.get("answer"), "flagged": bool(r.get("flagged"))}
                            for r in _dicts(given)]
                    raw_q = self._silent(lambda: self._list(f"courses/{course_id}/quizzes/{qid}/questions"))
                    if not raw_q and d["attempts"]:
                        last = max(d["attempts"], key=lambda a: a.get("attempt") or 0)
                        sq = self._silent(lambda: self.client.get_json(
                            f"quiz_submissions/{last['id']}/questions"))
                        raw_q = (sq or {}).get("quiz_submission_questions") if isinstance(sq, dict) else None
                    for n, rq in enumerate(raw_q or []):
                        d["questions"].append({
                            "id": _int(rq.get("id")), "name": rq.get("question_name") or f"Question {n + 1}",
                            "text": rq.get("question_text"), "type": rq.get("question_type"),
                            "points": rq.get("points_possible"), "position": rq.get("position") or n,
                            "answers": [{"text": a.get("text"), "html": a.get("html"),
                                         "correct": bool(a.get("weight") and a.get("weight") > 0)}
                                        for a in (rq.get("answers") or []) if isinstance(a, dict)],
                            "answer": rq.get("answer")})
                    d["questions_unavailable"] = not d["questions"]
                g.quizzes.append(d)

        with self._section(ledger, "discussion", key):
            # discussions + announcements
            seen_topics: set[int] = set()
            topics = self._guard("discussion", key, "fetchingMetadata", ledger,
                                 lambda: self._list(f"courses/{course_id}/discussion_topics"))
            for t in _dicts(topics):
                tid = _int(t.get("id"))
                seen_topics.add(tid)
                g.topics.append(self._topic_dict(t, bool(t.get("is_announcement"))))
            anns = self._guard("announcement", key, "fetchingMetadata", ledger, lambda: self._list(
                f"courses/{course_id}/discussion_topics", {"only_announcements": "true"}))
            for t in _dicts(anns):
                if _int(t.get("id")) not in seen_topics:
                    g.topics.append(self._topic_dict(t, True))

        with self._section(ledger, "file", key):
            # folders + files (+ a restricted-browser fallback via module links)
            folders = self._guard("folder", key, "fetchingMetadata", ledger,
                                  lambda: self._list(f"courses/{course_id}/folders")) or []
            for f in _dicts(folders):
                fid = _int(f.get("id"))
                g.folder_names[fid] = f.get("full_name") or ""
                g.folders.append({"id": fid, "name": f.get("name") or "",
                                  "parent_id": _int(f.get("parent_folder_id")),
                                  "full_path": f.get("full_name") or "",
                                  "updated_at": f.get("updated_at"),
                                  "locked": bool(f.get("locked_for_user")),
                                  "hidden": bool(f.get("hidden_for_user"))})
            files = self._guard("file", key, "fetchingMetadata", ledger,
                                lambda: self._list(f"courses/{course_id}/files")) or []
            for f in _dicts(files):
                g.files.append(self._file_dict(f))
            have = {f["id"] for f in g.files}
            linked_files = sorted({it["content_id"] for m in g.modules for it in m["items"]
                                   if it["type"] == "File" and it.get("content_id")} - have)
            for fid in linked_files:
                if cancel.is_cancelled:
                    break
                f = self._guard("file", str(fid), "fetchingMetadata", ledger,
                                lambda: self.client.get_json(f"courses/{course_id}/files/{fid}"))
                if isinstance(f, dict):
                    g.files.append(self._file_dict(f))
        return g

    def _page_revisions(self, course_id: int, slug: str, limit: int = 25) -> list[dict]:
        """Earlier versions of a page. Needs the 'read revisions' permission,
        which students often lack, so any refusal just means none."""
        revs = self._silent(lambda: self._list(f"courses/{course_id}/pages/{slug}/revisions"))
        out = []
        for r in _dicts(revs)[:limit]:
            rid = _int(r.get("revision_id"))
            if rid is None or r.get("latest"):
                continue
            full = self._silent(lambda: self.client.get_json(
                f"courses/{course_id}/pages/{slug}/revisions/{rid}", {"summary": "false"}))
            if isinstance(full, dict) and full.get("body"):
                out.append({"id": rid, "updated_at": r.get("updated_at") or full.get("updated_at"),
                            "author": (r.get("edited_by") or {}).get("display_name"),
                            "title": full.get("title"), "body": full["body"]})
        return out

    @staticmethod
    def _page_dict(p: dict, body: Optional[str]) -> dict:
        return {"slug": p.get("url"), "id": _int(p.get("page_id")),
                "title": p.get("title") or p.get("url"), "body": body,
                "updated_at": p.get("updated_at"), "front_page": bool(p.get("front_page")),
                "locked": bool(p.get("locked_for_user")), "unlock_at": p.get("unlock_at"),
                "lock_at": None, "lock_explanation": p.get("lock_explanation"), "revisions": []}

    @staticmethod
    def _topic_dict(t: dict, announcement: bool) -> dict:
        author = (t.get("author") or {}).get("display_name") or t.get("user_name")
        return {"id": _int(t.get("id")), "title": t.get("title") or "", "message": t.get("message"),
                "updated_at": t.get("updated_at"), "posted_at": t.get("posted_at"),
                "announcement": announcement, "locked_for_user": bool(t.get("locked_for_user")),
                "locked": bool(t.get("locked")), "unlock_at": t.get("unlock_at"),
                "lock_at": t.get("lock_at"), "author": author, "html_url": t.get("html_url"),
                "attachments": _attachments(t.get("attachments"))}

    @staticmethod
    def _file_dict(f: dict) -> dict:
        return {"id": _int(f.get("id")), "name": _disk_name(f), "folder_id": _int(f.get("folder_id")),
                "content_type": f.get("content-type") or f.get("content_type"),
                "size": f.get("size") or 0, "url": f.get("url"),
                "updated_at": f.get("modified_at") or f.get("updated_at"),
                "locked": bool(f.get("locked_for_user")), "hidden": bool(f.get("hidden_for_user")),
                "unlock_at": f.get("unlock_at"), "lock_at": f.get("lock_at"), "md5": f.get("md5")}

    # ------------------------------------------------------------- priors
    @staticmethod
    def _local(rec: Optional[dict]) -> syncdiff.Local:
        if not rec:
            return syncdiff.Local(False)
        return syncdiff.Local(
            True, rec.get("state") or "pending", parse_iso(rec.get("canvas_updated_at")),
            rec.get("etag"), rec.get("content_hash"), rec.get("revision") or 0,
            bool(rec.get("locked")), parse_iso(rec.get("unlock_at")), parse_iso(rec.get("lock_at")))

    def _priors(self, course_id: int) -> dict[str, dict[str, dict]]:
        out: dict[str, dict[str, dict]] = {}
        for kind in ("syllabus", "page", "pageRevision", "assignment", "quiz", "announcement",
                     "discussion", "module", "moduleItem", "file", "person", "section", "event",
                     "outcome", "gradingScale", "courseGrade", "group", "groupPage", "groupDiscussion"):
            out[kind] = {r["key"]: r for r in self.store.records(course_id, kind)}
        return out

    # ------------------------------------------------------------- plan
    def plan(self, course_ids: list[int]) -> SyncPlan:
        plans: list[CoursePlan] = []
        ledger = FailureLedger()
        cancel = Cancellation()
        for cid in course_ids:
            self._report("fetchingMetadata", cid, detail=f"Planning course {cid}")
            g = self.fetch_course_graph(cid, False, ledger, cancel)
            if self.client.signed_out:   # a plan of refusals would show everything as removed
                raise SignedOutError()
            priors = self._priors(cid)
            items: list[PlannedItem] = []
            seen: dict[str, set[str]] = {}

            def add(kind: str, key: str, remote: syncdiff.Remote, size: int = 0) -> None:
                seen.setdefault(kind, set()).add(key)
                v = syncdiff.decide(self._local(priors.get(kind, {}).get(key)), remote)
                items.append(PlannedItem(kind, key, v.action, v.reason,
                                         size if v.action in (syncdiff.CREATE, syncdiff.UPDATE_REVISION,
                                                              syncdiff.RETRY_FAILED) else 0))

            if g.syllabus_body:
                add("syllabus", "syllabus", syncdiff.Remote(
                    updated_at=parse_iso(g.updated_at), content_hash=hash_html(g.syllabus_body)))
            for p in g.pages:
                add("page", p["slug"], syncdiff.Remote(
                    updated_at=parse_iso(p["updated_at"]), locked_for_user=p["locked"],
                    unlock_at=parse_iso(p["unlock_at"])))
            for a in g.assignments:
                add("assignment", str(a["id"]), syncdiff.Remote(
                    updated_at=parse_iso(a["updated_at"]), locked_for_user=a["locked"],
                    unlock_at=parse_iso(a["unlock_at"]), lock_at=parse_iso(a["lock_at"])))
            for q in g.quizzes:
                add("quiz", str(q["id"]), syncdiff.Remote(
                    updated_at=parse_iso(q["updated_at"]),
                    content_hash=signature([q["title"], q["due_at"], q["lock_at"], q["unlock_at"],
                                            str(q["points"]), str(q["question_count"]),
                                            q["description"]]),
                    locked_for_user=q["locked"], unlock_at=parse_iso(q["unlock_at"]),
                    lock_at=parse_iso(q["lock_at"])))
            for t in g.topics:
                add("announcement" if t["announcement"] else "discussion", str(t["id"]),
                    syncdiff.Remote(updated_at=parse_iso(t["updated_at"]),
                                    locked_for_user=t["locked_for_user"],
                                    unlock_at=parse_iso(t["unlock_at"]), lock_at=parse_iso(t["lock_at"])))
            for m in g.modules:
                add("module", str(m["id"]), syncdiff.Remote(content_hash=m["hash"]))
                for it in m["items"]:
                    add("moduleItem", str(it["id"]), syncdiff.Remote(content_hash=it["hash"]))
            for f in g.files:
                prior = priors["file"].get(str(f["id"]))
                add("file", str(f["id"]), syncdiff.Remote(
                    updated_at=parse_iso(f["updated_at"]), content_hash=f["md5"], size_bytes=f["size"],
                    prior_size_bytes=(prior or {}).get("size_bytes"), locked_for_user=f["locked"],
                    unlock_at=parse_iso(f["unlock_at"]), lock_at=parse_iso(f["lock_at"])), f["size"])
            for kind, prior_map in priors.items():
                if kind not in PLANNED_KINDS:      # extras aren't enumerated by plan()
                    continue
                for key, rec in prior_map.items():
                    if kind == "file" and not key.isdigit():
                        continue                   # group files (g<group>-<id>) aren't planned
                    if key not in seen.get(kind, set()) and rec.get("state") != "orphaned":
                        items.append(PlannedItem(kind, key, syncdiff.ORPHAN,
                                                 syncdiff.orphan_verdict().reason))
            plans.append(CoursePlan(cid, g.name, items))
        return SyncPlan(plans)

    # ------------------------------------------------------------- run
    def run(self, plan: Optional[SyncPlan] = None, course_ids: Optional[list[int]] = None,
            cancel: Optional[Cancellation] = None,
            options: Optional[RunOptions] = None) -> RunSummary:
        options = options or RunOptions()
        cancel = cancel or Cancellation()
        with ArchiveLock(self.layout.root):
            return self._run_locked(plan, course_ids, cancel, options)

    def _run_locked(self, plan: Optional[SyncPlan], course_ids: Optional[list[int]],
                    cancel: Cancellation, options: RunOptions) -> RunSummary:
        if plan is None:
            if course_ids is None:
                raise ValueError("run() needs a plan or course_ids")
            plan = self.plan(course_ids)
        if not plan.is_fresh(options.plan_max_age):
            raise PlanRejected("the plan is stale; generate a new one")

        try:
            free = shutil.disk_usage(self.layout.root if self.layout.root.exists()
                                     else self.layout.root.parent).free
        except OSError:
            free = None
        need = plan.download_estimate
        if free is not None and need and free < need * 1.05 + 200_000_000:
            raise InsufficientSpace(
                f"About {need / 1e9:.1f} GB needs downloading but only {free / 1e9:.1f} GB is free "
                f"on the archive's drive. Free some space or choose another archive folder.")
        started = datetime.now(timezone.utc)
        self._changes = []
        ledger = FailureLedger()
        warnings: list[str] = []
        requests_before = self.client.request_count
        # Partials that can be continued (a version tag beside them) are kept
        # for resume.download; the rest of an interrupted download is cleared.
        for stale in resume.unresumable_partials(self.layout.root):
            try:
                stale.unlink()
            except OSError:
                pass
        self.layout.ensure_directories()
        if not self.vendor_source:
            warnings.append("The KaTeX/MathJax files were not found, so equations will show "
                            "as plain LaTeX. Set CANVASARCHIVE_VENDOR or build from a checkout.")
        if self.vendor_source:
            try:
                self.layout.install_vendor_assets(self.vendor_source)
            except Exception as e:   # math won't render offline, but the sync can proceed
                ledger.record("vendor", "install", "exporting", e)

        discovered = updated = nbytes = 0
        priors = {cid: self._priors(cid) for cid in plan.course_ids}
        with ThreadPoolExecutor(max_workers=max(1, options.max_concurrent_courses)) as pool:
            futures = {pool.submit(self._sync_course, cid, priors[cid], ledger, cancel): cid
                       for cid in plan.course_ids}
            for fut in as_completed(futures):
                cid = futures[fut]
                try:
                    result = fut.result()
                except Exception as e:   # noqa: BLE001
                    ledger.record("course", str(cid), "fetchingMetadata", e)
                    continue
                self._stop_if_signed_out(cancel)
                with self.store.batch(), (self.index.batch() if self.index else _NullBatch()):
                    d, u = self._apply(result)
                discovered += d
                updated += u
                nbytes += result["bytes"]
                if (options.fail_fast_threshold is not None
                        and len(ledger.entries) > options.fail_fast_threshold):
                    cancel.cancel()

        if not cancel.is_cancelled:
            try:
                self._report("fetchingMetadata", detail="Inbox, notes and personal files")
                ur = self._sync_user_level(ledger, cancel)
                self._stop_if_signed_out(cancel)
                with self.store.batch(), (self.index.batch() if self.index else _NullBatch()):
                    d, u = self._apply(ur)
                discovered += d
                updated += u
                nbytes += ur["bytes"]
            except SignedOutError:
                raise
            except Exception as e:   # noqa: BLE001 - the courses are already saved
                ledger.record("userLevel", "all", "fetchingMetadata", e)

        self._report("exporting", detail="Writing site")
        finished = datetime.now(timezone.utc)
        summary = RunSummary(started, finished, plan.course_ids, discovered, updated, nbytes,
                             self.client.request_count - requests_before, cancel.is_cancelled,
                             ledger.entries, warnings, list(self._changes))
        self.store.add_run(started_at=iso(started), finished_at=iso(finished),
                           courses=plan.course_ids, items_discovered=discovered,
                           items_updated=updated, bytes=nbytes, requests=summary.request_count,
                           cancelled=cancel.is_cancelled, failures=ledger.entries,
                           changes=self._changes)
        self._report("done", detail=f"{updated} updated, {len(ledger.entries)} failure(s)")
        return summary

    # ------------------------------------------------------------- per course
    def _localize_section(self, kind: str, key: str, title: str, raw_body: Optional[str],
                          section: str, stem: str, course_id: int, course_dir: Path,
                          prior: Optional[dict], updated_at: Optional[str], locked: bool,
                          unlock_at: Optional[str], lock_at: Optional[str],
                          file_index: dict[int, FileNameHint], ledger: FailureLedger,
                          html_dir: Optional[Path] = None):
        """Localize one body and write its HTML. Returns (write-dict, refs, outcomes)."""
        base = {"title": title, "canvas_updated_at": updated_at, "locked": locked,
                "unlock_at": unlock_at, "lock_at": lock_at}
        if not raw_body or not raw_body.strip():
            return {**base, "local_path": (prior or {}).get("local_path"),
                    "action": "unchanged", "wrote": False, "plain": ""}, [], []

        content_hash = hash_html(raw_body)
        verdict = syncdiff.decide(
            self._local(prior),
            syncdiff.Remote(updated_at=parse_iso(updated_at), content_hash=content_hash,
                            locked_for_user=locked, unlock_at=parse_iso(unlock_at),
                            lock_at=parse_iso(lock_at)))
        html_dir = html_dir or self.layout.html_dir(course_dir, section)
        target = html_dir / f"{stem}.html"
        prior_path = (prior or {}).get("local_path")
        on_disk = bool(prior_path) and (self.layout.root / prior_path).is_file()

        if verdict.action in (syncdiff.UNCHANGED, syncdiff.RELOCK) and on_disk:
            return {**base, "local_path": prior_path, "content_hash": content_hash,
                    "action": verdict.action, "reason": verdict.reason, "wrote": False,
                    "plain": plain_text(raw_body)}, [], []

        try:
            res = self.pipeline.localize(raw_body, course_id, html_dir, self.media, file_index)
        except Exception as e:   # noqa: BLE001
            ledger.record(kind, key, "localizingHTML", e)
            return {**base, "local_path": prior_path, "content_hash": content_hash,
                    "action": "failed", "reason": redact(str(e)), "wrote": False,
                    "plain": plain_text(raw_body)}, [], []
        try:
            target.parent.mkdir(parents=True, exist_ok=True)
            tmp = target.with_name(target.name + ".part")
            tmp.write_text(res.html, encoding="utf-8", newline="")
            replace_with_retry(tmp, target)
        except OSError as e:
            ledger.record(kind, key, "localizingHTML", e)
            return {**base, "local_path": prior_path, "content_hash": content_hash,
                    "action": "failed", "reason": redact(str(e)), "wrote": False,
                    "plain": plain_text(res.html)}, res.asset_refs, res.media_outcomes
        return {**base, "local_path": self.layout.relative_path(target), "content_hash": content_hash,
                "action": verdict.action, "reason": verdict.reason, "wrote": True,
                "plain": plain_text(res.html)}, res.asset_refs, res.media_outcomes

    def _planned_file_path(self, f: dict, folder_names: dict[int, str]) -> str:
        """Course-relative. Uses the same planner the body-link resolver uses so
        a link in a page and the file on disk can never disagree."""
        return self._planner.file(f["id"], f["name"], folder_names.get(f.get("folder_id") or -1))

    def _sync_course(self, course_id: int, prior: dict, ledger: FailureLedger,
                     cancel: Cancellation) -> dict:
        self._report("fetchingMetadata", course_id, detail=f"Fetching course {course_id}")
        g = self.fetch_course_graph(course_id, True, ledger, cancel)
        code = g.code or f"course-{course_id}"
        # A renamed course code must not fork the archive into a second folder:
        # keep using the directory this course already has.
        known = self.store.course(course_id)
        if known and known.get("directory") and (self.layout.root / known["directory"]).is_dir():
            course_dir = self.layout.ensure_course_directories_at(self.layout.root / known["directory"])
        else:
            course_dir = self.layout.ensure_course_directories(code, course_id)

        writes: list[tuple[str, str, dict]] = []
        entries: dict[int, list[dict]] = {}
        refs: list[DiscoveredAssetRef] = []
        outcomes: list = []
        seen: dict[str, set[str]] = {}

        def mark(kind: str, key: str) -> None:
            seen.setdefault(kind, set()).add(key)

        # Windows and macOS file systems are case-insensitive: two files whose names
        # differ only by case (or that are literally identical) in one folder would
        # overwrite each other. Disambiguate with the Canvas id, before any link is
        # planned, so links and files still agree.
        taken: set[tuple] = set()
        for f in sorted(g.files, key=lambda x: x["id"] or 0):
            folder = g.folder_names.get(f.get("folder_id") or -1, "").lower()
            k = (folder, sanitize_component(f["name"]).lower())
            if k in taken:
                stem, ext = os.path.splitext(f["name"])
                f["name"] = f"{stem} ({f['id']}){ext}"
                k = (folder, sanitize_component(f["name"]).lower())
            taken.add(k)
        file_index = {f["id"]: FileNameHint(f["name"], g.folder_names.get(f.get("folder_id") or -1))
                      for f in g.files}

        # banner
        banner_rel = None
        if g.image_url:
            def get_banner():
                raw, headers = self.client.get_bytes(g.image_url)
                ctype = (headers.get("content-type") or "").lower()
                ext = next((e for k, e in (("png", "png"), ("jpeg", "jpg"), ("jpg", "jpg"),
                                           ("gif", "gif"), ("webp", "webp")) if k in ctype), "jpg")
                dest = course_dir / f"banner.{ext}"
                dest.write_bytes(raw)
                return self.layout.relative_path(dest)
            banner_rel = self._guard("courseBanner", "banner", "downloadingAssets", ledger, get_banner)

        self._report("localizingHTML", course_id, detail=g.name)

        def section(kind: str, key: str, title: str, body: Optional[str], sec: str, stem: str,
                    updated_at, locked=False, unlock_at=None, lock_at=None, extra=None, **more):
            w, r, mo = self._localize_section(
                kind, key, title, body, sec, stem, course_id, course_dir,
                prior.get(kind, {}).get(key), updated_at, locked, unlock_at, lock_at,
                file_index, ledger)
            refs.extend(r)
            outcomes.extend(mo)
            w["extra"] = extra or {}
            w.update(more)
            writes.append((kind, key, w))
            return w

        course_hash = None
        if g.syllabus_body:
            w = section("syllabus", "syllabus", "Syllabus", g.syllabus_body, "syllabus", "syllabus",
                        g.updated_at)
            course_hash = w.get("content_hash")
            mark("syllabus", "syllabus")

        for p in g.pages:
            if cancel.is_cancelled:
                break
            mark("page", p["slug"])
            # the stem must equal what DefaultPathPlanner.page() links to
            stem = sanitize_component(unquote(p["slug"]))
            body = p["body"]
            if body and p["revisions"]:
                items = "".join(
                    '<li><a href="%s">%s</a>%s</li>' % (
                        hs.encode_attribute(quote(f"{stem}.revisions/{r['id']}.html", safe="/")),
                        hs.encode_text(_date_utc(r["updated_at"]) or f"Revision {r['id']}"),
                        hs.encode_text(f" — {r['author']}" if r.get("author") else ""))
                    for r in p["revisions"])
                body += ('<hr><aside class="page-revisions"><h2>Earlier versions</h2><ul>'
                         + items + "</ul></aside>")
            section("page", p["slug"], p["title"], body, "pages", stem, p["updated_at"],
                    p["locked"], p["unlock_at"], p["lock_at"],
                    extra={"front_page": p["front_page"], "page_id": p["id"],
                           "lock_explanation": p["lock_explanation"],
                           "revisions": [{"id": r["id"], "updated_at": r["updated_at"],
                                          "author": r["author"]} for r in p["revisions"]]},
                    canvas_id=p["id"])
            rev_dir = self.layout.html_dir(course_dir, "pages") / f"{stem}.revisions"
            for r in p["revisions"]:
                mark("pageRevision", f"{p['slug']}@{r['id']}")
                w, rr, mo = self._localize_section(
                    "pageRevision", f"{p['slug']}@{r['id']}", r.get("title") or p["title"], r["body"],
                    "pages", str(r["id"]), course_id, course_dir,
                    prior.get("pageRevision", {}).get(f"{p['slug']}@{r['id']}"),
                    r["updated_at"], False, None, None, file_index, ledger, html_dir=rev_dir)
                refs.extend(rr)
                outcomes.extend(mo)
                w["extra"] = {"page": p["slug"], "author": r.get("author")}
                writes.append(("pageRevision", f"{p['slug']}@{r['id']}", w))

        for a in g.assignments:
            if cancel.is_cancelled:
                break
            mark("assignment", str(a["id"]))
            sub = a.get("submission") or {}
            for att in sub.get("attachments", []):
                if att.get("id"):
                    name = sanitize_component(att.get("name") or str(att["id"]))
                    planned = f"submissions/{a['id']}/{name}"
                    if self._have_asset(course_dir, planned):
                        continue      # a submitted file never changes; don't refetch it
                    refs.append(DiscoveredAssetRef(Kind.FILE, att.get("url") or "", att["id"], planned))

            def add_file(att: dict, planned: str) -> None:
                if att.get("id") and att.get("name") and not self._have_asset(course_dir, planned):
                    refs.append(DiscoveredAssetRef(Kind.FILE, att.get("url") or "", att["id"], planned))

            for h in sub.get("history", []):                      # earlier attempts
                for att in h.get("attachments", []):
                    add_file(att, feedback_path(a["id"], att, h.get("attempt") or 0))
            for c in sub.get("comments", []):                     # feedback files + audio/video
                for att in c.get("attachments", []):
                    add_file(att, feedback_path(a["id"], att))
                m = c.get("media")
                if m and m.get("url"):
                    planned = media_comment_path(a["id"], m)
                    if not self._have_asset(course_dir, planned):
                        refs.append(DiscoveredAssetRef(Kind.MEDIA, m["url"], None, planned))
            body_html = new_quiz_html(a.get("new_quiz")) + (a["description"] or "") + submission_html(a)
            section("assignment", str(a["id"]), a["name"], body_html or None, "assignments",
                    str(a["id"]), a["updated_at"], a["locked"], a["unlock_at"], a["lock_at"],
                    extra={"due_at": a["due_at"], "points": a["points"],
                           "submission_types": a["submission_types"], "html_url": a["html_url"],
                           "submission": a["submission"], "rubric": a["rubric"],
                           "group_id": a["group_id"], "lock_explanation": a["lock_explanation"],
                           "omit_from_final_grade": a["omit"], "score_statistics": a["stats"]},
                    canvas_id=a["id"])

        for q in g.quizzes:
            if cancel.is_cancelled:
                break
            mark("quiz", str(q["id"]))
            qdoc = quiz_html(q)
            section("quiz", str(q["id"]), q["title"], qdoc, "quizzes", str(q["id"]),
                    q["updated_at"], q["locked"], q["unlock_at"], q["lock_at"],
                    extra={"points": q["points"], "question_count": q["question_count"],
                           "due_at": q["due_at"], "quiz_type": q["quiz_type"],
                           "attempts": q["attempts"], "html_url": q["html_url"],
                           "questions_available": bool(q["questions"]),
                           "lock_explanation": q["lock_explanation"]},
                    canvas_id=q["id"])

        for t in g.topics:
            if cancel.is_cancelled:
                break
            tid = t["id"]
            if t["announcement"]:
                mark("announcement", str(tid))
                section("announcement", str(tid), t["title"], t["message"], "announcements", str(tid),
                        t["updated_at"], t["locked_for_user"], t["unlock_at"], t["lock_at"],
                        extra={"html_url": t["html_url"]}, canvas_id=tid,
                        author=t["author"], posted_at=t["posted_at"])
                continue
            mark("discussion", str(tid))
            flat: list[dict] = []
            view = self._guard("discussion", str(tid), "fetchingMetadata", ledger,
                               lambda: self.client.get_json(
                                   f"courses/{course_id}/discussion_topics/{tid}/view"))
            if isinstance(view, dict):
                flat = self._flatten_entries(view.get("view") or [], 0, None)
            doc = (t["message"] or "") + _attachment_list_html(tid, t["attachments"])
            for att in t["attachments"] + [a for e in flat for a in e["attachments"]]:
                planned = attachment_path(tid, att)
                if self._have_asset(course_dir, planned):
                    continue      # an attachment never changes; don't refetch it
                refs.append(DiscoveredAssetRef(Kind.FILE, att.get("url") or "", att["id"], planned))
            for e in flat:
                who = e.get("author") or ""
                doc += (f'\n<article class="discussion-entry" data-depth="{e["depth"]}" '
                        f'data-entry-id="{e["canvas_id"]}">')
                if who:
                    doc += f'<p class="discussion-entry-author">{hs.encode_text(who)}</p>'
                doc += e.get("message_html") or ""
                doc += _attachment_list_html(tid, e["attachments"])
                doc += "</article>"
            section("discussion", str(tid), t["title"], doc or None, "discussions", str(tid),
                    t["updated_at"], t["locked_for_user"], t["unlock_at"], t["lock_at"],
                    extra={"locked": t["locked"], "html_url": t["html_url"],
                           "reply_count": len(flat),
                           "attachments": t["attachments"]},
                    canvas_id=tid, author=t["author"], posted_at=t["posted_at"])
            entries[tid] = flat

        # modules, items, external-tool placeholders
        placeholders: list[tuple[str, dict]] = []
        for m in g.modules:
            mark("module", str(m["id"]))
            writes.append(("module", str(m["id"]), {
                "title": m["name"], "position": m["position"], "canvas_id": m["id"],
                "content_hash": m["hash"], "canvas_updated_at": m["updated_at"],
                "extra": {"published": m["published"], "state": m["state"],
                          "unlock_at": m["unlock_at"],
                          "sequential": m["require_sequential_progress"]},
                "action": "scan"}))
            for it in m["items"]:
                mark("moduleItem", str(it["id"]))
                writes.append(("moduleItem", str(it["id"]), {
                    "title": it["title"], "position": it["position"], "canvas_id": it["id"],
                    "parent_key": str(m["id"]), "content_hash": it["hash"],
                    "canvas_updated_at": it["updated_at"], "locked": it["locked"],
                    "unlock_at": it["unlock_at"], "lock_at": it["lock_at"],
                    "extra": {k: it[k] for k in ("indent", "type", "content_id", "page_url",
                                                 "external_url", "html_url", "completed",
                                                 "completion_requirement", "lock_explanation")},
                    "action": "scan"}))
                if it["type"] in ("ExternalTool", "ExternalUrl") and it.get("external_url"):
                    placeholders.append((f"module_item_{it['id']}", {
                        "title": it["title"], "extra": {"launch_url": it["external_url"],
                                                        "module": m["name"], "source": "module"}}))
                stub = self._write_module_item_stub(course_dir, it, g, file_index)
                writes[-1][2]["local_path"] = stub

        # student groups: their pages and discussions are archived here; their files
        # join the course files below (shown under "Groups/<name>")
        group_files: list[dict] = []
        groups_list, groups_complete = (self._fetch_groups(course_id, cancel)
                                        if not cancel.is_cancelled else ([], True))
        for grp in groups_list:
            gid = grp["id"]
            gdir = course_dir / "groups" / str(gid)
            mark("group", str(gid))
            writes.append(("group", str(gid), {
                "title": grp["name"], "canvas_id": gid, "action": "scan",
                "content_hash": signature([grp["name"], grp["description"], str(grp["members"])]),
                "extra": {"description": plain_text(grp["description"] or ""),
                          "members": grp["members"]}}))
            for pg in grp["pages"]:
                key = f"{gid}:{pg['slug']}"
                mark("groupPage", key)
                w, rr, mo = self._localize_section(
                    "groupPage", key, pg["title"], pg["body"], "pages",
                    sanitize_component(unquote(pg["slug"] or "page")), course_id, course_dir,
                    prior.get("groupPage", {}).get(key), pg["updated_at"], False, None, None,
                    file_index, ledger, html_dir=gdir / "pages")
                refs.extend(rr)
                outcomes.extend(mo)
                w["extra"] = {"group_id": gid, "group": grp["name"]}
                writes.append(("groupPage", key, w))
            for t in grp["topics"]:
                tid = t["id"]
                key = f"{gid}:{tid}"
                mark("groupDiscussion", key)
                base = f"groups/{gid}/discussions/attachments/{tid}/"
                doc = (t["message"] or "") + _attachment_list_html(tid, t["attachments"])
                for att in t["attachments"] + [a for e in t["entries"] for a in e["attachments"]]:
                    planned = base + sanitize_component(f"{att['id']}-{att['name']}")
                    if not self._have_asset(course_dir, planned):
                        refs.append(DiscoveredAssetRef(Kind.FILE, att.get("url") or "", att["id"],
                                                       planned))
                for e in t["entries"]:
                    doc += (f'\n<article class="discussion-entry" data-depth="{e["depth"]}" '
                            f'data-entry-id="{e["canvas_id"]}">')
                    if e.get("author"):
                        doc += f'<p class="discussion-entry-author">{hs.encode_text(e["author"])}</p>'
                    doc += (e.get("message_html") or "") + _attachment_list_html(tid, e["attachments"])
                    doc += "</article>"
                w, rr, mo = self._localize_section(
                    "groupDiscussion", key, t["title"], doc or None, "discussions", str(tid),
                    course_id, course_dir, prior.get("groupDiscussion", {}).get(key),
                    t["updated_at"], t["locked_for_user"], t["unlock_at"], t["lock_at"],
                    file_index, ledger, html_dir=gdir / "discussions")
                refs.extend(rr)
                outcomes.extend(mo)
                w.update(extra={"group_id": gid, "group": grp["name"], "reply_count": len(t["entries"])},
                         canvas_id=tid, author=t["author"], posted_at=t["posted_at"])
                writes.append(("groupDiscussion", key, w))
                entries[tid] = t["entries"]
            for f in grp["files"]:
                if f["id"] is None:
                    continue
                folder = grp["folder_names"].get(f.get("folder_id") or -1, "")
                parts = [p for p in folder.split("/") if p]
                if parts and parts[0].lower() == "files":
                    parts = parts[1:]
                f = dict(f)
                f["_key"] = f"g{gid}-{f['id']}"
                f["_planned"] = "/".join(["groups", str(gid), "files"]
                                         + [sanitize_component(p) for p in parts]
                                         + [sanitize_component(f["name"])])
                f["_full"] = "/".join(["Groups", grp["name"]] + parts + [f["name"]])
                group_files.append(f)

        # files
        files_written: list[tuple[str, dict]] = []
        superseded: dict[str, str] = {}
        too_big: set = set()   # files over the size limit: not fetched through page links either
        for f in [dict(x, _key=str(x["id"])) for x in g.files] + group_files:
            if cancel.is_cancelled:
                break
            fkey = f["_key"]
            mark("file", fkey)
            planned = f.get("_planned") or self._planned_file_path(f, g.folder_names)
            rel_root = self.layout.relative_path(course_dir / planned)
            ep = prior.get("file", {}).get(fkey)
            v = syncdiff.decide(
                self._local(ep),
                syncdiff.Remote(updated_at=parse_iso(f["updated_at"]),
                                etag=(ep or {}).get("etag"), content_hash=f["md5"],
                                size_bytes=f["size"], prior_size_bytes=(ep or {}).get("size_bytes"),
                                locked_for_user=f["locked"], unlock_at=parse_iso(f["unlock_at"]),
                                lock_at=parse_iso(f["lock_at"])))
            limit = self.media.max_file_bytes
            skipped = None
            if (limit and (f.get("size") or 0) > limit
                    and v.action in (syncdiff.CREATE, syncdiff.UPDATE_REVISION, syncdiff.RETRY_FAILED)):
                skipped = (f"not downloaded: {f['size'] / 1e6:.0f} MB is over your size limit "
                           f"of {limit / 1e6:.0f} MB")
                too_big.add(f["id"])
            if skipped is None and v.action in (syncdiff.CREATE, syncdiff.UPDATE_REVISION,
                                                syncdiff.RETRY_FAILED):
                edited = (v.action == syncdiff.UPDATE_REVISION and ep and ep.get("local_path")
                          and self._edited_by_student(ep["local_path"]))
                if edited:
                    src = self.layout.root / ep["local_path"]
                    kept = edited_copy_path(src)
                    shutil.copy2(src, kept)
                    self._changes.append({"course_id": course_id, "kind": "keptEdits", "key": fkey,
                                          "title": f"{f['name']} has a new version; your edited copy "
                                                   f"is kept as {kept.name}",
                                          "path": self.layout.relative_path(kept), "new": False})
                elif (v.action == syncdiff.UPDATE_REVISION and self.media_keep_superseded
                        and ep and ep.get("local_path")):
                    src = self.layout.root / ep["local_path"]
                    sp = superseded_relative_path(ep["local_path"], ep.get("revision") or 0)
                    if src.is_file():
                        dst = self.layout.root / sp
                        dst.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(src, dst)
                        superseded[rel_root] = sp
                refs.append(DiscoveredAssetRef(Kind.FILE, f["url"] or "", f["id"], planned))
            fullpath = f.get("_full") or (
                (g.folder_names.get(f.get("folder_id") or -1, "") + "/"
                 if g.folder_names.get(f.get("folder_id") or -1) else "") + f["name"])
            saved_before = bool(ep and ep.get("local_path") and (self.layout.root / ep["local_path"]).is_file())
            files_written.append((fkey, {
                "title": f["name"], "canvas_id": f["id"],
                # Skipped and never saved: no path, so nothing links to a missing file
                # and the next sync (with a higher limit) downloads it.
                "local_path": None if skipped and not saved_before else rel_root,
                # A skipped file keeps no date, size or hash, so the next sync sees it
                # as not yet downloaded (and fetches it once the limit allows).
                "content_hash": None if skipped else f["md5"],
                "canvas_updated_at": None if skipped else f["updated_at"], "etag": None,
                "size_bytes": None if skipped else f["size"], "locked": f["locked"], "unlock_at": f["unlock_at"],
                "lock_at": f["lock_at"], "parent_key": str(f.get("folder_id") or ""),
                "extra": {"full_path": fullpath, "content_type": f["content_type"],
                          "hidden": f["hidden"], "url": strip_secrets(f["url"]),
                          **({"skipped": skipped} if skipped else {})},
                "action": v.action, "reason": skipped or v.reason, "planned": planned}))

        # extras: official grade, staff, sections, events, outcomes
        no_orphan: set[str] = set()
        if not cancel.is_cancelled:
            extra_records, skipped = self._course_extras(course_id, mark)
            no_orphan |= skipped
            for kind, key, fields in extra_records:
                writes.append((kind, key, fields))
        if not groups_complete:
            no_orphan |= {"group", "groupPage", "groupDiscussion", "file"}

        # download
        asset_outcomes: list[dict] = []
        nbytes = 0
        batch_failures: list[dict] = []
        if refs and not cancel.is_cancelled:
            deduped, seen_ref = [], set()
            for r in refs:
                k = f"id:{r.canvas_file_id}" if r.canvas_file_id is not None else f"url:{r.original_url}"
                if r.canvas_file_id in too_big:
                    continue
                if k not in seen_ref:
                    seen_ref.add(k)
                    deduped.append(r)
            self._report("downloadingAssets", course_id, 0, len(deduped), f"{len(deduped)} asset(s)")
            by_original = {r.original_url: r for r in deduped}
            by_planned = {r.planned_relative_path: r for r in deduped}
            results = self.pipeline.fetch_assets(deduped, course_dir)
            for key, res in results.items():
                ref = by_original.get(key) or by_planned.get(key)
                if isinstance(res, Exception):
                    planned_rel = (self.layout.relative_path(course_dir / ref.planned_relative_path)
                                   if ref else key)
                    msg = redact(str(res))
                    batch_failures.append({"kind": "asset", "key": key,
                                           "phase": "downloadingAssets", "message": msg})
                    asset_outcomes.append({
                        "relative_path": planned_rel, "source_url": ref.original_url if ref else key,
                        "canvas_file_id": ref.canvas_file_id if ref else None,
                        "role": _role(ref.kind if ref else None), "state": "failed",
                        "last_error": msg, "bytes": 0})
                else:
                    rel = self.layout.relative_path(res.path)
                    nbytes += max(0, res.size)
                    asset_outcomes.append({
                        "relative_path": rel, "source_url": ref.original_url if ref else key,
                        "canvas_file_id": ref.canvas_file_id if ref else None,
                        "role": _role(ref.kind if ref else None), "sha256": res.sha256,
                        "etag": res.etag, "bytes": res.size, "state": "complete",
                        "supersedes": superseded.get(rel)})

        # media accounting
        if outcomes:
            self._report("localizingVideos", course_id, detail=f"{len(outcomes)} media outcome(s)")
        for i, mo in enumerate(outcomes):
            if mo.kind == "failed":
                batch_failures.append({"kind": "media", "key": f"{course_id}#{i}",
                                       "phase": "localizingVideos", "message": mo.detail or ""})
            elif mo.kind == "placeholderCard":
                placeholders.append((f"media_{course_id}_{i}", {
                    "title": mo.detail or "external content",
                    "extra": {"vendor": mo.detail, "shortcut": mo.relative_path, "source": "embed"},
                    "local_path": (self.layout.relative_path(course_dir / mo.relative_path)
                                   if mo.relative_path else None)}))
        if batch_failures:
            ledger.extend(batch_failures)

        # file states depend on how the downloads went
        failed_paths = {a["relative_path"] for a in asset_outcomes if a["state"] == "failed"}
        for key, w in files_written:
            if w["local_path"] in failed_paths:
                w["action"] = "failed"
                w["reason"] = next((a["last_error"] for a in asset_outcomes
                                    if a["relative_path"] == w["local_path"]), "download failed")

        return {
            "course_id": course_id,
            "course": {"name": g.name, "code": code, "term": g.term, "default_view": g.default_view,
                       "start_at": g.start_at, "end_at": g.end_at, "canvas_updated_at": g.updated_at,
                       "content_hash": course_hash, "banner_path": banner_rel,
                       "directory": self.layout.relative_path(course_dir)},
            "settings": {"apply_weights": g.apply_weights}, "no_orphan": no_orphan,
            "writes": writes, "files": files_written, "entries": entries, "tabs": g.tabs,
            "groups": g.assignment_groups, "folders": g.folders, "placeholders": placeholders,
            "assets": asset_outcomes, "seen": seen, "bytes": nbytes, "failures": batch_failures,
            "folder_names": g.folder_names,
        }

    def _have_asset(self, course_dir: Path, planned: str) -> bool:
        done = self.store.asset(self.layout.relative_path(course_dir / planned))
        return bool(done and done.get("state") == "complete" and (course_dir / planned).is_file())

    def _unpack_zip(self, rel: str) -> None:
        """A downloaded zip, unpacked beside it once per version (unzip.py)."""
        rec, path = self.store.asset(rel), self.layout.root / rel
        if rec and rec.get("sha256") and path.is_file():
            unzip.unpack(path, rec["sha256"])

    def _document_text(self, index: SearchIndex, rel: str) -> str:
        """The words in a downloaded PDF, Word or PowerPoint file, read once per
        version of the file (cached by its SHA-256)."""
        if not doctext.can_read(Path(rel)):
            return ""
        rec, path = self.store.asset(rel), self.layout.root / rel
        sha = (rec or {}).get("sha256")
        if not sha or not path.is_file():
            return ""
        text = index.cached_text(sha)
        if text is None:
            text = doctext.extract(path)
            index.keep_text(sha, text)
        return text

    def _edited_by_student(self, rel: str) -> bool:
        """The saved file no longer has the bytes this app downloaded: the
        student annotated or changed it, so a new version must not replace it."""
        path, rec = self.layout.root / rel, self.store.asset(rel)
        if not (rec and rec.get("sha256") and path.is_file()):
            return False
        return file_sha256(path) != rec["sha256"]

    @property
    def media_keep_superseded(self) -> bool:
        return True

    @staticmethod
    def _flatten_entries(nodes: list[dict], depth: int, parent: Optional[int]) -> list[dict]:
        out: list[dict] = []
        for n in nodes:
            nid = _int(n.get("id"))
            out.append({"canvas_id": nid, "parent_id": parent, "author": n.get("user_name"),
                        "message_html": ("<p><em>[deleted]</em></p>" if n.get("deleted")
                                         else n.get("message")),
                        "created_at": n.get("created_at"), "updated_at": n.get("updated_at"),
                        "depth": depth,
                        "attachments": _attachments(n.get("attachments") or n.get("attachment"))})
            kids = n.get("replies") or []
            if kids:
                out += SyncEngine._flatten_entries(kids, depth + 1, nid)
        return out

    # ------------------------------------------------------------- user level
    def _sync_user_level(self, ledger: FailureLedger, cancel: Cancellation) -> dict:
        data = self._fetch_user_level(ledger, cancel)
        root = self.layout.root
        prior = {k: {r["key"]: r for r in self.store.records(0, k)}
                 for k in ("conversation", "plannerNote", "userEvent", "myFile")}
        writes: list[tuple[str, str, dict]] = []
        refs: list[DiscoveredAssetRef] = []
        seen: dict[str, set[str]] = {}

        def mark(kind: str, key: str) -> None:
            seen.setdefault(kind, set()).add(key)

        # inbox
        for cid, summary in data["conversation_index"].items():
            if cancel.is_cancelled:
                break
            key = str(cid)
            mark("conversation", key)
            sig = signature([str(summary.get("last_message_at")), str(summary.get("message_count"))])
            pr = prior["conversation"].get(key)
            page = root / "inbox" / f"{cid}.html"
            if pr and pr.get("content_hash") == sig and page.is_file():
                continue
            conv = self._fetch_conversation(cid, ledger)
            if conv is None:
                continue
            base = f"inbox/attachments/{cid}/"

            def href(a: dict, base: str = base) -> str:
                name = sanitize_component(f"{a.get('id')}-{a.get('display_name') or a.get('filename')}")
                return hs.encode_attribute(quote("attachments/" + f"{cid}/" + name, safe="/"))

            html = conversation_html(conv, href)
            page.parent.mkdir(parents=True, exist_ok=True)
            tmp = page.with_name(page.name + ".part")
            tmp.write_text(html, encoding="utf-8", newline="")
            replace_with_retry(tmp, page)
            for m in conv.get("messages") or []:
                for a in (m.get("attachments") or []) if isinstance(m, dict) else []:
                    if isinstance(a, dict) and _int(a.get("id")) is not None:
                        planned = base + sanitize_component(
                            f"{a['id']}-{a.get('display_name') or a.get('filename')}")
                        if not self._have_asset(root, planned):
                            refs.append(DiscoveredAssetRef(Kind.FILE, a.get("url") or "",
                                                           _int(a["id"]), planned))
            parts = [p.get("name") for p in (conv.get("participants") or []) if isinstance(p, dict)]
            writes.append(("conversation", key, {
                "title": conv.get("subject") or "(no subject)", "canvas_id": cid,
                "local_path": self.layout.relative_path(page), "content_hash": sig,
                "posted_at": summary.get("last_message_at"), "action": "scan",
                "plain": plain_text(html), "wrote": True,
                "extra": {"participants": parts, "message_count": summary.get("message_count"),
                          "workflow_state": summary.get("workflow_state")}}))

        # planner notes and personal events
        for n in data["notes"]:
            mark("plannerNote", str(n["id"]))
            writes.append(("plannerNote", str(n["id"]), {
                "title": n["title"], "canvas_id": n["id"], "posted_at": n["todo_date"],
                "action": "scan", "content_hash": signature([n["title"], n["details"], n["todo_date"]]),
                "extra": {"details": n["details"], "course_id": n["course_id"]}}))
        for ev in data["events"]:
            eid = str(_int(ev.get("id")))
            mark("userEvent", eid)
            writes.append(("userEvent", eid, {
                "title": ev.get("title") or "Event", "canvas_id": _int(ev.get("id")),
                "posted_at": ev.get("start_at"), "action": "scan",
                "content_hash": signature([ev.get("title"), ev.get("start_at"), ev.get("end_at")]),
                "extra": {"start_at": ev.get("start_at"), "end_at": ev.get("end_at"),
                          "location": ev.get("location_name"),
                          "description": plain_text(ev.get("description") or "")}}))

        # personal files -> my-files/<folder>/<name>
        file_writes: list[tuple[str, dict]] = []
        for f in data["files"]:
            if f["id"] is None or cancel.is_cancelled:
                continue
            folder = data["folder_names"].get(f.get("folder_id") or -1, "")
            parts = [p for p in folder.split("/") if p]
            if parts and parts[0].lower() in ("my files",):
                parts = parts[1:]
            planned = "/".join(["my-files"] + [sanitize_component(p) for p in parts]
                               + [sanitize_component(f["name"])])
            key = str(f["id"])
            mark("myFile", key)
            ep = prior["myFile"].get(key)
            v = syncdiff.decide(
                self._local(ep),
                syncdiff.Remote(updated_at=parse_iso(f["updated_at"]), content_hash=f["md5"],
                                size_bytes=f["size"], prior_size_bytes=(ep or {}).get("size_bytes")))
            if v.action in (syncdiff.CREATE, syncdiff.UPDATE_REVISION, syncdiff.RETRY_FAILED):
                refs.append(DiscoveredAssetRef(Kind.FILE, f["url"] or "", f["id"], planned))
            file_writes.append((key, {
                "title": f["name"], "canvas_id": f["id"], "local_path": planned,
                "content_hash": f["md5"], "canvas_updated_at": f["updated_at"],
                "size_bytes": f["size"], "action": v.action, "reason": v.reason,
                "extra": {"full_path": "/".join(["My files"] + parts + [f["name"]]),
                          "content_type": f["content_type"]}}))

        asset_outcomes: list[dict] = []
        nbytes = 0
        failures: list[dict] = []
        if refs and not cancel.is_cancelled:
            by_original = {r.original_url: r for r in refs}
            for key, res in self.pipeline.fetch_assets(refs, root).items():
                ref = by_original.get(key)
                if isinstance(res, Exception):
                    msg = redact(str(res))
                    failures.append({"kind": "asset", "key": key, "phase": "downloadingAssets",
                                     "message": msg})
                    asset_outcomes.append({
                        "relative_path": ref.planned_relative_path if ref else key,
                        "source_url": ref.original_url if ref else key,
                        "canvas_file_id": ref.canvas_file_id if ref else None,
                        "role": "courseFile", "state": "failed", "last_error": msg, "bytes": 0})
                else:
                    nbytes += res.size
                    asset_outcomes.append({
                        "relative_path": self.layout.relative_path(res.path),
                        "source_url": ref.original_url if ref else key,
                        "canvas_file_id": ref.canvas_file_id if ref else None,
                        "role": "courseFile", "sha256": res.sha256, "etag": res.etag,
                        "bytes": res.size, "state": "complete"})
            ledger.extend(failures)
            failed = {a["relative_path"] for a in asset_outcomes if a["state"] == "failed"}
            for key, w in file_writes:
                if w["local_path"] in failed:
                    w["action"], w["reason"] = "failed", "download failed"

        return {"course_id": 0, "course": None, "writes": writes, "files": file_writes,
                "file_kind": "myFile", "no_orphan": data.get("no_orphan", set()), "assets": asset_outcomes, "seen": seen, "bytes": nbytes,
                "failures": failures}

    # ------------------------------------------------------------- module-item stubs
    def _write_module_item_stub(self, course_dir: Path, it: dict, g: CourseGraph,
                                file_index: dict[int, FileNameHint]) -> Optional[str]:
        """`modules/items/<id>.html` — the path body links to module items are
        rewritten to. A tiny redirect page to wherever that item was archived (or
        to its external URL); without it those links dangle."""
        t, cid = it["type"], it.get("content_id")
        target: Optional[str] = None       # relative to <course>/modules/items/
        external: Optional[str] = None
        if t == "Page" and it.get("page_url"):
            target = "../../" + self._planner.page(it["page_url"])
        elif t == "Assignment" and cid:
            target = "../../" + self._planner.assignment(cid)
        elif t == "Discussion" and cid:
            target = "../../" + self._planner.discussion(cid)
        elif t == "Quiz" and cid:
            target = "../../" + self._planner.quiz(cid)
        elif t == "File" and cid:
            hint = file_index.get(cid)
            target = "../../" + self._planner.file(cid, hint.display_name if hint else None,
                                                   hint.folder_path if hint else None)
        elif t in ("ExternalUrl", "ExternalTool") and it.get("external_url"):
            external = it["external_url"]
        title = hs.encode_text(it["title"] or "Module item")
        canvas = it.get("html_url")
        if target:
            href = hs.encode_attribute(quote(target, safe="/%:@!$&'()*+,;=-._~"))
            head = f'<meta http-equiv="refresh" content="0; url={href}">'
            body = f'<p>Opening <a href="{href}">{title}</a>…</p>'
        elif external and external.lower().startswith(("http://", "https://")):
            href = hs.encode_attribute(external)
            head = ""
            body = (f'<p><strong>{title}</strong> is an external link and is not part of the '
                    f'offline archive.</p><p><a href="{href}" rel="noopener noreferrer">Open in '
                    f'browser ↗</a></p>')
        else:
            head = ""
            link = (f'<p><a href="{hs.encode_attribute(canvas)}" rel="noopener noreferrer">'
                    f"Open in Canvas ↗</a></p>") if canvas else ""
            body = (f"<p><strong>{title}</strong> ({hs.encode_text(t or 'item')}) was not saved "
                    f"in this archive.</p>{link}")
        html = (f'<!DOCTYPE html><html><head><meta charset="utf-8"><title>{title}</title>'
                f"{head}</head><body>{body}</body></html>")
        dest = course_dir / "modules" / "items" / f"{it['id']}.html"
        try:
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(html, encoding="utf-8", newline="")
        except OSError:
            return None
        return self.layout.relative_path(dest)

    # ------------------------------------------------------------- apply
    def _apply(self, r: dict) -> tuple[int, int]:
        cid = r["course_id"]
        store, index = self.store, self.index
        now = iso(datetime.now(timezone.utc))
        discovered = updated = 0
        if r.get("course"):
            store.upsert_course(cid, last_synced_at=now, **r["course"])

        def write_record(kind: str, key: str, w: dict) -> None:
            nonlocal discovered, updated
            action = w.get("action", "scan")
            prior = store.record(cid, kind, key)
            revision = (prior or {}).get("revision") or 0
            if action in (syncdiff.CREATE, syncdiff.RETRY_FAILED):
                state, revision = "updated", max(1, revision)
            elif action == syncdiff.UPDATE_REVISION:
                state, revision = "updated", revision + 1
            elif action in (syncdiff.UNCHANGED, syncdiff.RELOCK):
                state = "fresh"
            elif action == "failed":
                state = "failed"
            else:   # "scan": metadata-only records (modules, items)
                same = prior and prior.get("content_hash") == w.get("content_hash")
                state = "fresh" if same else "updated"
                revision = revision if same else revision + 1
            discovered += 1
            if state == "updated":
                updated += 1
                if kind in NEWS_KINDS:
                    change = {"course_id": cid, "kind": kind, "key": key,
                              "title": w.get("title") or key, "path": w.get("local_path"),
                              "new": prior is None}
                    if kind == "courseGrade":
                        e = w.get("extra") or {}
                        change["title"] = "Official grade: " + (
                            f"{e['current_score']:.1f}%" if isinstance(e.get("current_score"),
                                                                       (int, float)) else "updated")
                    self._changes.append(change)
            fields = {k: v for k, v in w.items()
                      if k in ("canvas_id", "title", "local_path", "content_hash",
                               "canvas_updated_at", "etag", "locked", "unlock_at", "lock_at",
                               "author", "posted_at", "size_bytes", "position", "parent_key",
                               "extra")}
            fields.update(state=state, revision=revision, last_fetched_at=now,
                          last_error=w.get("reason") if state == "failed" else None)
            if action == syncdiff.RELOCK and prior:
                fields.pop("content_hash", None)
            store.upsert_record(cid, kind, key, **fields)

        for kind, key, w in r["writes"]:
            write_record(kind, key, w)
            if index and kind in ("syllabus", "page", "assignment", "quiz", "announcement",
                                  "discussion", "groupPage", "groupDiscussion", "conversation"):
                if w.get("plain") is not None and w.get("local_path"):
                    if w.get("wrote") or w.get("action") in (syncdiff.UNCHANGED, syncdiff.RELOCK):
                        index.upsert(cid, kind, key, w.get("title") or key, w.get("plain", ""),
                                     w["local_path"])
        # Downloads first: indexing a file reads its text by the download's SHA-256.
        for a in r["assets"]:
            store.upsert_asset(
                a["relative_path"], course_id=cid, source_url=strip_secrets(a.get("source_url")),
                canvas_file_id=a.get("canvas_file_id"), role=a.get("role"), sha256=a.get("sha256"),
                etag=a.get("etag"), bytes=a.get("bytes", 0), state=a["state"],
                last_error=a.get("last_error"), supersedes=a.get("supersedes"),
                last_downloaded_at=now if a["state"] == "complete" else None)
        for key, w in r.get("files", []):
            write_record(r.get("file_kind", "file"), key, w)
            if (w.get("local_path") or "").lower().endswith(".zip"):
                self._unpack_zip(w["local_path"])
            if index and w.get("title"):
                body = w["extra"].get("full_path", "")
                if w.get("local_path"):
                    body += "\n" + self._document_text(index, w["local_path"])
                index.upsert(cid, "file", key, w["title"], body, w.get("local_path") or "")
        if r.get("settings"):
            store.upsert_record(cid, "courseSettings", "course", state="fresh", extra=r["settings"])
        for f in r.get("folders", []):
            store.upsert_record(cid, "folder", str(f["id"]), canvas_id=f["id"], title=f["name"],
                                parent_key=str(f["parent_id"] or ""), locked=f["locked"],
                                canvas_updated_at=f["updated_at"], state="fresh",
                                extra={"full_path": f["full_path"], "hidden": f["hidden"]})
        for pos, t in enumerate(r.get("tabs", [])):
            store.upsert_record(cid, "tab", t["id"], title=t["label"], position=t["position"],
                                state="fresh", extra={"hidden": t["hidden"], "unused": t["unused"],
                                                      "url": t["url"]})
        for g in r.get("groups", []):
            store.upsert_record(cid, "assignmentGroup", str(g["id"]), canvas_id=g["id"],
                                title=g["name"], position=g["position"], state="fresh",
                                extra={"weight": g["weight"]})
        for key, w in r.get("placeholders", []):
            store.upsert_record(cid, "placeholder", key, state="fresh", **w)
        for topic_id, ents in r.get("entries", {}).items():
            store.replace_entries(cid, topic_id, ents)
        skip_orphans = set(r.get("no_orphan") or ())
        for kind, seen_keys in r["seen"].items():
            if kind not in skip_orphans:
                store.mark_orphans(cid, kind, seen_keys)
        if cid == 0:        # user-level records have their own kinds
            for kind in ("conversation", "plannerNote", "userEvent", "myFile"):
                if kind not in skip_orphans:
                    store.mark_orphans(0, kind, r["seen"].get(kind, set()))
            return discovered, updated
        # kinds that exist locally but were not seen at all this run
        for kind in ("syllabus", "page", "pageRevision", "assignment", "quiz", "announcement",
                     "discussion", "module", "moduleItem", "file", "person", "section", "event",
                     "outcome", "gradingScale", "courseGrade", "group", "groupPage", "groupDiscussion"):
            if kind not in r["seen"] and kind not in skip_orphans:
                store.mark_orphans(cid, kind, set())
        return discovered, updated


def _role(kind: Optional[Kind]) -> str:
    return {Kind.IMAGE: "embeddedImage", Kind.FILE: "courseFile", Kind.MEDIA: "localizedVideo",
            Kind.STYLESHEET: "viewerAsset", Kind.SCRIPT: "viewerAsset"}.get(kind, "embeddedImage")


def find_vendor_dir() -> Optional[Path]:
    """The bundled KaTeX/MathJax payload: env override, packaged copy, or the
    Swift project's Resources/vendor in a source checkout."""
    candidates = []
    if os.environ.get("CANVASARCHIVE_VENDOR"):
        candidates.append(Path(os.environ["CANVASARCHIVE_VENDOR"]))
    here = Path(__file__).resolve().parent
    candidates.append(here / "vendor")
    for parent in here.parents:
        p = parent / "Sources" / "CanvasArchiveCore" / "Resources" / "vendor"
        candidates.append(p)
        if len(candidates) > 8:
            break
    for c in candidates:
        if c.is_dir() and (c / "katex").is_dir():
            return c
    return None
