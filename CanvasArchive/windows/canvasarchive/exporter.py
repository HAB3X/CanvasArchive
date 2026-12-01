"""Static site export — port of Export/StaticSiteExporter.swift.

Renders the archive into a self-contained website that opens straight from
file:// (no server, no external fonts or CDNs). Reads from the metadata store.

  <root>/index.html                     course grid
  <root>/assets/style.css, nav.js
  <root>/courses/<dir>/course.html      sidebar + modules
  <root>/courses/<dir>/{syllabus,announcements,discussions,assignments,pages,files}.html
"""

from __future__ import annotations

from datetime import datetime, timezone
from html import escape as _escape
from urllib.parse import quote
from pathlib import Path
from typing import Optional

from . import grades, ics
from .fsutil import replace_with_retry
from .layout import ArchiveLayout
from .store import Store
from .textutil import parse_iso

_STATIC = Path(__file__).resolve().parent / "static"
MAX_TREE_DEPTH = 64


def esc(s: object) -> str:
    return _escape(str(s), quote=True).replace("&#x27;", "&#39;")


def safe_external_url(raw: str) -> Optional[str]:
    return raw if raw.lower().startswith(("http://", "https://", "mailto:")) else None


def _rel(depth: int) -> str:
    return "../" * max(0, depth)


def _u(path: str) -> str:
    """A filesystem path as an attribute-safe URL ('#', '%', '?', spaces encoded)."""
    return esc(quote(path, safe="/"))


def _date(value: Optional[str]) -> str:
    d = parse_iso(value)
    # Canvas timestamps are UTC; show them in the viewer's own time zone.
    return d.astimezone().strftime("%d %b %Y, %H:%M") if d else ""


def _byte_size(n: int) -> str:
    size = float(n)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if size < 1000 or unit == "TB":
            return f"{int(size)} B" if unit == "B" else f"{size:.1f} {unit}".replace(".0 ", " ")
        size /= 1000
    return f"{n} B"


def _trim(v: float) -> str:
    return str(int(v)) if float(v).is_integer() else str(v)


_KIND_LABELS = {"Page": "Page", "Assignment": "Assignment", "Quiz": "Quiz", "File": "File",
                "Discussion": "Discussion", "ExternalUrl": "Link", "ExternalTool": "Tool"}


def _document(title: str, depth: int, body: str, stamp: str) -> str:
    p = _rel(depth)
    return (
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
        "<meta name=\"color-scheme\" content=\"light dark\">\n"
        f"<title>{esc(title)}</title>\n"
        f"<link rel=\"stylesheet\" href=\"{esc(p)}assets/style.css\">\n</head>\n<body>\n"
        f"{body}\n<footer class=\"site-foot\">\n"
        f"  <span>Archived with CanvasArchive · generated {esc(stamp)}</span>\n</footer>\n"
        f"<script src=\"{esc(p)}assets/nav.js\" defer></script>\n</body>\n</html>\n"
    )


def arrange_modules(mods: list[dict], order: list) -> list[dict]:
    """The student's order first; modules Canvas added later follow by position,
    and ones it removed drop out. The Mac app's ModuleArrangement does the same."""
    by_key = {m["key"]: m for m in mods}
    mine = [by_key[k] for k in order if k in by_key]
    rest = sorted((m for m in mods if m["key"] not in set(order)), key=lambda r: (r.get("position") or 0))
    return mine + rest


class StaticSiteExporter:
    def __init__(self, store: Store, layout: ArchiveLayout, title: str = "Canvas Archive",
                 canvas_base_url: str = "", markdown_copies: bool = False,
                 now: Optional[datetime] = None, course_groups: Optional[dict] = None,
                 module_arrangements: Optional[dict] = None) -> None:
        self.store, self.layout = store, layout
        self.now = now   # fixed in tests; otherwise the time of the export
        # {canvas course id: group name} the student chose; others group by term
        self.course_groups = {int(k): v for k, v in (course_groups or {}).items() if str(v).strip()}
        self.title, self.base_url = title, canvas_base_url
        self.markdown_copies = markdown_copies
        self.module_arrangements = {str(k): v for k, v in (module_arrangements or {}).items()}

    # ------------------------------------------------------------------ entry
    def export(self) -> list[Path]:
        written: list[Path] = []
        stamp = datetime.now(timezone.utc).astimezone().strftime("%d %b %Y, %H:%M")
        assets = self.layout.shared_assets_dir
        assets.mkdir(parents=True, exist_ok=True)
        for name in ("style.css", "nav.js", "search.js"):
            (assets / name).write_text((_STATIC / name).read_text(encoding="utf-8"),
                                       encoding="utf-8", newline="")
        courses = self.store.courses()
        written.append(self._write(self.layout.index_html, self._index(courses, stamp)))
        cal = ics.calendar_for_store(self.store, datetime.now(timezone.utc))
        written.append(self._write(self.layout.root / "calendar.ics", cal))
        deadlines = ics.calendar_for_items(ics.due_items_from_store(self.store), False,
                                           datetime.now(timezone.utc))
        written.append(self._write(self.layout.root / "deadlines.ics", deadlines))
        written += self._root_pages(stamp)
        written += self._search_site(stamp)
        written.append(self._write(self.layout.root / "timeline.html",
                                   _document("Timeline", 0, self._timeline(), stamp)))
        written.append(self._write(self.layout.root / "manifest.csv", self._manifest()))
        if self.markdown_copies:
            written += self._markdown_copies()
        for c in courses:
            written += self._export_course(c, stamp)
        return written

    @staticmethod
    def _write(path: Path, text: str) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(path.name + ".part")
        tmp.write_text(text, encoding="utf-8", newline="")
        replace_with_retry(tmp, path)
        return path

    # ------------------------------------------------------------------ offline search
    def _search_site(self, stamp: str, budget_chars: int = 25_000_000,
                     per_doc: int = 4000) -> list[Path]:
        """`search.html` + `assets/search-data.js`: full-text search that works when the
        archive is opened from a folder or USB stick, with no server and no app."""
        import json
        import sqlite3
        db_path = self.layout.search_index
        if not db_path.is_file():
            return []
        names = {c["canvas_id"]: c["name"] for c in self.store.courses()}
        docs, used = [], 0
        # A plain path, like the search index itself uses. A "file:" URI breaks on
        # Windows (backslashes, the \\?\ long-path prefix) and on "#" in a name.
        con = sqlite3.connect(str(db_path))
        try:
            rows = con.execute("SELECT title, body, course_id, kind, path FROM docs").fetchall()
        except sqlite3.DatabaseError:
            return []
        finally:
            con.close()
        for title, body, cid, kind, path in rows:
            if not path:
                continue
            body = (body or "")[:per_doc]
            if used + len(body) > budget_chars:
                body = ""                      # keep titles searchable once the budget is spent
            used += len(body)
            docs.append({"t": title or "", "k": kind, "c": names.get(cid, ""), "p": path, "b": body})
        data = "window.CANVAS_ARCHIVE_SEARCH=" + json.dumps(docs, ensure_ascii=False,
                                                            separators=(",", ":")) + ";"
        data = data.replace("</", "<\\/")      # never let indexed text end a <script>
        out = [self._write(self.layout.shared_assets_dir / "search-data.js", data)]
        body_html = ('<main class="content"><header class="page-head"><h1>Search</h1>'
                     '<p><a href="index.html">← All courses</a></p></header>'
                     '<p><input id="q" type="search" placeholder="Search every course…" '
                     'style="width:100%;max-width:36rem;padding:.5rem .7rem;font:inherit"></p>'
                     '<p id="count" class="muted small"></p><ul class="rows" id="hits"></ul></main>'
                     '<script src="assets/search-data.js"></script>')
        doc = _document("Search", 0, body_html, stamp).replace(
            '<script src="assets/nav.js" defer></script>',
            '<script src="assets/nav.js" defer></script>\n<script src="assets/search.js"></script>')
        out.append(self._write(self.layout.root / "search.html", doc))
        return out

    # ------------------------------------------------------------------ report
    def _report_page(self, stamp: str) -> str:
        runs = self.store.runs(10)
        names = {c["canvas_id"]: c["name"] for c in self.store.courses()}
        kinds = {"keptEdits": "Your edits kept", "syllabus": "Syllabus", "page": "Page", "assignment": "Assignment", "quiz": "Quiz",
                 "announcement": "Announcement", "discussion": "Discussion", "file": "File",
                 "groupPage": "Group page", "groupDiscussion": "Group discussion",
                 "conversation": "Message", "event": "Event", "courseGrade": "Grade",
                 "person": "Staff", "myFile": "My file"}
        out = ['<main class="content"><header class="page-head"><h1>Sync report</h1>'
               '<p><a href="index.html">← All courses</a></p></header>']
        if not runs:
            out.append('<p class="muted">No sync has run yet.</p></main>')
            return _document("Sync report", 0, "".join(out), stamp)
        last = runs[0]
        when = _date(last["finished_at"])
        out.append(f'<p>Last sync finished <strong>{esc(when)}</strong>: '
                   f'{last["items_updated"]} new or changed, {len(last["failures"])} problem(s), '
                   f'{last["requests"]} requests'
                   + (", cancelled" if last["cancelled"] else "") + ".</p>")

        # ---- needs attention
        failed = self.store.assets(state="failed")
        problems = last["failures"]
        out.append("<h2>Needs attention</h2>")
        if not failed and not problems:
            out.append('<p class="muted">Nothing — everything that could be saved was saved.</p>')
        if failed:
            lis = "".join(f'<li>{esc(a["relative_path"])}<span class="row-sub muted">'
                          f'{esc(a.get("last_error") or "download failed")}</span></li>'
                          for a in failed[:200])
            out.append(f'<h3>{len(failed)} file(s) that could not be downloaded</h3>'
                       f'<p class="muted small">They are retried on the next sync.</p>'
                       f'<ul class="rows">{lis}</ul>')
        other = [p for p in problems if p.get("kind") != "asset"]
        if other:
            lis = "".join(f'<li>{esc(p.get("kind", ""))} {esc(p.get("key", ""))}'
                          f'<span class="row-sub muted">{esc(p.get("message", ""))}</span></li>'
                          for p in other[:200])
            out.append(f'<h3>{len(other)} item(s) that could not be fetched</h3>'
                       f'<ul class="rows">{lis}</ul>')

        # ---- what changed
        out.append("<h2>What changed in the last sync</h2>")
        changes = last["changes"]
        if not changes:
            out.append('<p class="muted">Nothing new.</p>')
        by_course: dict = {}
        for ch in changes:
            by_course.setdefault(ch["course_id"], []).append(ch)
        for cid, items in by_course.items():
            title = names.get(cid) or ("Inbox, files and calendar" if cid == 0 else f"Course {cid}")
            lis = []
            for ch in items[:300]:
                label = kinds.get(ch["kind"], ch["kind"])
                tag = "new" if ch.get("new") else "updated"
                text = esc(ch["title"])
                if ch.get("path") and (self.layout.root / ch["path"]).is_file():
                    text = f'<a href="{_u(ch["path"])}">{text}</a>'
                lis.append(f'<li>{text} <span class="chip">{esc(label)}</span> '
                           f'<span class="chip {"done" if tag == "new" else "progress"}">{tag}</span></li>')
            more = f'<li class="muted">…and {len(items) - 300} more</li>' if len(items) > 300 else ""
            out.append(f"<h3>{esc(title)}</h3><ul class=\"rows\">{''.join(lis)}{more}</ul>")

        # ---- history
        if len(runs) > 1:
            lis = "".join(
                f'<li>{esc(_date(r["finished_at"]))}<span class="row-sub muted">'
                f'{r["items_updated"]} changed, {len(r["failures"])} problem(s)</span></li>'
                for r in runs[1:])
            out.append(f'<h2>Earlier syncs</h2><ul class="rows">{lis}</ul>')
        out.append("</main>")
        return _document("Sync report", 0, "".join(out), stamp)

    # ------------------------------------------------------------------ root pages
    def _root_pages(self, stamp: str) -> list[Path]:
        out: list[Path] = [self._write(self.layout.root / "whats-new.html", self._report_page(stamp)),
                           self._write(self.layout.root / "not-saved.csv", self._not_saved())]
        convs = self.store.records(0, "conversation", include_orphans=False)
        convs.sort(key=lambda r: r.get("posted_at") or "", reverse=True)
        if convs:
            rows = [(r["title"], " · ".join(x for x in (
                _date(r.get("posted_at")), ", ".join(r["extra"].get("participants") or [])) if x),
                r.get("local_path")) for r in convs]
            body = (f'<main class="content"><header class="page-head"><h1>Inbox</h1>'
                    f'<p><a href="index.html">← All courses</a></p></header>'
                    f'{self._list(rows, 0, "No messages.")}</main>')
            out.append(self._write(self.layout.root / "inbox.html", _document("Inbox", 0, body, stamp)))
        mine = self.store.records(0, "myFile", include_orphans=False)
        if mine:
            tree: dict = {}
            for f in mine:
                parts = [p for p in (f["extra"].get("full_path") or f["title"]).split("/") if p]
                node = tree
                for p in parts[1:-1]:
                    node = node.setdefault(p, {})
                node.setdefault("\0files", []).append(f)
            body = (f'<main class="content"><header class="page-head"><h1>My files</h1>'
                    f'<p><a href="index.html">← All courses</a></p></header>'
                    f'<ul class="tree">{self._tree_nodes(tree, 0, 0)}</ul></main>')
            out.append(self._write(self.layout.root / "my-files.html",
                                   _document("My files", 0, body, stamp)))
        return out

    # ------------------------------------------------------------------ index
    def _grouped(self, courses: list[dict], cards: list[str]) -> str:
        """Course cards under headings: the student's own groups first (A-Z),
        then each term, then courses with neither."""
        sections: dict[str, list[str]] = {}
        own, terms = [], []
        for c, card in zip(courses, cards):
            name = self.course_groups.get(int(c["canvas_id"]))
            key = name or c.get("term") or "Other courses"
            (own if name else terms).append(key)
            sections.setdefault(key, []).append(card)
        order = sorted(set(own), key=str.lower) + [k for k in dict.fromkeys(terms) if k not in own]
        return "\n".join(f'  <h2>{esc(k)}</h2>\n  <section class="grid">\n{chr(10).join(sections[k])}\n  </section>'
                         for k in order)

    def _index(self, courses: list[dict], stamp: str) -> str:
        cards = []
        for c in courses:
            n_mod = len(self.store.records(c["canvas_id"], "module", include_orphans=False))
            n_pg = len(self.store.records(c["canvas_id"], "page", include_orphans=False))
            n_as = len(self.store.records(c["canvas_id"], "assignment", include_orphans=False))
            href = _u(f"{c['directory']}/course.html")
            term = f'<p class="muted">{esc(c["term"])}</p>' if c.get("term") else ""
            cards.append(
                f'<a class="card" href="{href}">\n  <h2>{esc(c["name"])}</h2>\n'
                f'  <p class="code">{esc(c["code"])}</p>\n  {term}\n'
                f'  <p class="muted small">{n_mod} modules · {n_pg} pages · {n_as} assignments</p>\n</a>')
        grid = self._grouped(courses, cards) if cards else '<p class="muted">No courses in this archive.</p>'
        extras = []
        if self.store.records(0, "conversation", include_orphans=False):
            extras.append('<a href="inbox.html">Inbox</a>')
        if self.store.records(0, "myFile", include_orphans=False):
            extras.append('<a href="my-files.html">My files</a>')
        extras.append('<a href="search.html">Search</a>')
        extras.append('<a href="timeline.html">Timeline</a>')
        extras.append('<a href="whats-new.html">Sync report</a>')
        extras.append('<a href="calendar.ics">Calendar (.ics)</a>')
        extras.append('<a href="deadlines.ics">Deadlines only (.ics)</a>')
        body = (f'<main class="content home">\n  <header class="page-head">\n'
                f'    <h1>{esc(self.title)}</h1>\n    <p class="muted">{esc(self.base_url)}</p>\n'
                f'    <p>{" · ".join(extras)}</p>\n'
                f'  </header>\n{grid}\n</main>')
        return _document(self.title, 0, body, stamp)

    # ------------------------------------------------------------------ course
    def _export_course(self, c: dict, stamp: str) -> list[Path]:
        cid = c["canvas_id"]
        course_dir = self.layout.root / c["directory"]
        depth = len(c["directory"].split("/"))
        syllabus = self.store.record(cid, "syllabus", "syllabus")
        has_syllabus = bool(syllabus and syllabus.get("local_path"))
        out: list[Path] = []

        def page(active: str, heading: str, inner: str, filename: str) -> None:
            body = (f'<div class="layout">\n{self._sidebar(c, depth, active, has_syllabus)}\n'
                    f'  <main class="content">\n{self._header(c)}\n    <h2>{esc(heading)}</h2>\n'
                    f'{inner}\n  </main>\n</div>')
            out.append(self._write(course_dir / filename,
                                   _document(f"{heading} · {c['name']}", depth, body, stamp)))

        # course.html — modules
        body = (f'<div class="layout">\n{self._sidebar(c, depth, "modules", has_syllabus)}\n'
                f'  <main class="content">\n{self._header(c)}\n    <h2 id="modules">Modules</h2>\n'
                f'{self._modules(cid, depth)}\n  </main>\n</div>')
        out.append(self._write(course_dir / "course.html", _document(c["name"], depth, body, stamp)))

        if has_syllabus:
            link = _rel(depth) + _u(syllabus["local_path"])
            page("syllabus", "Syllabus",
                 f'<p><a class="open" href="{link}">Open the syllabus</a></p>', "syllabus.html")

        anns = self.store.records(cid, "announcement", include_orphans=False)
        page("announcements", "Announcements", self._list(
            [(r["title"], _date(r.get("posted_at")), r.get("local_path")) for r in anns],
            depth, "No announcements."), "announcements.html")

        disc = self.store.records(cid, "discussion", include_orphans=False)
        page("discussions", "Discussions", self._list(
            [(r["title"], " · ".join(x for x in (
                "Locked" if r["extra"].get("locked") or r["locked"] else "",
                _date(r.get("posted_at"))) if x), r.get("local_path")) for r in disc],
            depth, "No discussions."), "discussions.html")

        asg = self.store.records(cid, "assignment", include_orphans=False)
        rows = []
        for r in asg:
            e = r["extra"]
            sub = " · ".join(x for x in (
                f"Due {_date(e.get('due_at'))}" if e.get("due_at") else "",
                f"{_trim(e['points'])} pts" if e.get("points") is not None else "") if x)
            rows.append((r["title"], sub, r.get("local_path")))
        page("assignments", "Assignments", self._list(rows, depth, "No assignments."),
             "assignments.html")

        quizzes = self.store.records(cid, "quiz", include_orphans=False)
        rows = []
        for r in quizzes:
            e = r["extra"]
            best = max((a.get("kept_score") if a.get("kept_score") is not None else a.get("score")
                        for a in e.get("attempts") or [] if a.get("score") is not None), default=None)
            sub = " · ".join(x for x in (
                f"Due {_date(e.get('due_at'))}" if e.get("due_at") else "",
                f"{_trim(best)} / {_trim(e['points'])} pts" if best is not None and e.get("points")
                else f"{_trim(e['points'])} pts" if e.get("points") else "",
                "" if e.get("questions_available") else "questions not available") if x)
            rows.append((r["title"], sub, r.get("local_path")))
        page("quizzes", "Quizzes", self._list(rows, depth, "No quizzes."), "quizzes.html")

        page("grades", "Grades", self._grades(cid), "grades.html")
        page("links", "Outside links", self._outside_links(cid, course_dir), "links.html")
        out.append(self._write(course_dir / "grades.csv", self._grades_csv(cid)))

        evs = self.store.records(cid, "event", include_orphans=False)
        evs.sort(key=lambda r: r.get("posted_at") or "")
        page("events", "Events", self._list(
            [(r["title"], " · ".join(x for x in (
                _date(r["extra"].get("start_at")), r["extra"].get("location") or "") if x), None)
              for r in evs], depth, "No calendar events."), "events.html")

        page("people", "People", self._people(cid), "people.html")

        groups = self.store.records(cid, "group", include_orphans=False)
        if groups:
            page("groups", "Groups", self._groups(cid, groups, depth), "groups.html")

        pages = self.store.records(cid, "page", include_orphans=False)
        pages.sort(key=lambda r: (0 if r["extra"].get("front_page") else 1, r["title"].lower()))
        page("pages", "Pages", self._list(
            [(r["title"] + ("  (front page)" if r["extra"].get("front_page") else ""), "",
              r.get("local_path")) for r in pages], depth, "No pages."), "pages.html")

        page("files", "Files", self._file_tree(cid, depth), "files.html")
        return out

    def _header(self, c: dict) -> str:
        term = f" · {esc(c['term'])}" if c.get("term") else ""
        return (f'    <header class="page-head">\n      <h1>{esc(c["name"])}</h1>\n'
                f'      <p class="muted">{esc(c["code"])}{term}</p>\n    </header>')

    def _sidebar(self, c: dict, depth: int, active: str, has_syllabus: bool) -> str:
        links = [("modules", "Modules", "course.html"), ("syllabus", "Syllabus", "syllabus.html"),
                 ("announcements", "Announcements", "announcements.html"),
                 ("discussions", "Discussions", "discussions.html"),
                 ("assignments", "Assignments", "assignments.html"),
                 ("quizzes", "Quizzes", "quizzes.html"),
                 ("grades", "Grades", "grades.html"),
                 ("events", "Events", "events.html"),
                 ("people", "People", "people.html"),
                 ("groups", "Groups", "groups.html"),
                 ("pages", "Pages", "pages.html"), ("files", "Files", "files.html"),
                 ("links", "Outside links", "links.html")]
        current = ' aria-current="page"'
        items = "\n".join(
            f'<li><a href="{esc(f)}"{current if k == active else ""}>{esc(lbl)}</a></li>'
            for k, lbl, f in links
            if (k != "syllabus" or has_syllabus)
            and (k != "groups" or self.store.records(c["canvas_id"], "group", include_orphans=False)))
        return (f'  <nav class="sidebar" aria-label="Course sections">\n'
                f'    <a class="home-link" href="{esc(_rel(depth))}index.html">← All courses</a>\n'
                f'    <p class="sidebar-title">{esc(c["code"])}</p>\n'
                f'    <button class="menu-toggle" type="button" aria-expanded="false">Sections</button>\n'
                f'    <ul>\n{items}\n    </ul>\n  </nav>')

    # ------------------------------------------------------------------ modules
    def _modules(self, cid: int, depth: int) -> str:
        mods = self.store.records(cid, "module", include_orphans=False)
        if not mods:
            return '<p class="muted">No modules.</p>'
        items_all = self.store.records(cid, "moduleItem", include_orphans=False)
        now = datetime.now(timezone.utc)
        blocks = []
        mine = self.module_arrangements.get(str(cid)) or {}
        names = mine.get("names") or {}
        for m in arrange_modules(mods, mine.get("order") or []):
            e = m["extra"]
            state = e.get("state")
            badge = {"completed": '<span class="chip done">Completed</span>',
                     "started": '<span class="chip progress">In progress</span>',
                     "locked": '<span class="chip locked">Locked</span>'}.get(state, "")
            unlock = parse_iso(e.get("unlock_at"))
            lock = ""
            if unlock and unlock > now:
                lock = f'<span class="chip locked">Unlocks {esc(_date(e.get("unlock_at")))}</span>'
            draft = "" if e.get("published", True) else '<span class="chip draft">Unpublished</span>'
            items = [i for i in items_all if i.get("parent_key") == m["key"]]
            items.sort(key=lambda i: (i["extra"].get("indent", 0), i.get("position") or 0, i["key"]))
            li = "\n".join(self._module_item(i, depth) for i in items) \
                or '<li class="muted">No items.</li>'
            blocks.append(
                f'<details class="module" open>\n  <summary>\n'
                f'    <span class="module-name">{esc(names.get(m["key"]) or m["title"])}</span>\n    {badge}{lock}{draft}\n'
                f'  </summary>\n  <ul class="module-items">\n{li}\n  </ul>\n</details>')
        return "\n".join(blocks)

    @staticmethod
    def _module_item(i: dict, depth: int) -> str:
        e = i["extra"]
        indent = e.get("indent", 0)
        style = f' style="margin-left:{min(indent, 6)}rem"' if indent > 0 else ""
        kind = e.get("type", "")
        if kind == "SubHeader":
            return f'<li class="item subheader"{style}>{esc(i["title"])}</li>'
        mark = '<span class="check" title="Completed">✓</span> ' if e.get("completed") else ""
        lock = ' <span class="chip locked">Locked</span>' if i["locked"] else ""
        chip = f'<span class="chip kind">{esc(_KIND_LABELS.get(kind, kind))}</span>'
        ext = safe_external_url(e.get("external_url") or "")
        if i.get("local_path"):
            inner = f'<a href="{_rel(depth)}{_u(i["local_path"])}">{esc(i["title"])}</a>'
        elif ext:
            inner = (f'<a href="{esc(ext)}" rel="noopener noreferrer">{esc(i["title"])}</a> '
                     '<span class="chip ext">external</span>')
        else:
            inner = f'<span class="unlinked">{esc(i["title"])}</span>'
        return f'<li class="item"{style}>{mark}{inner} {chip}{lock}</li>'

    # ------------------------------------------------------------------ lists
    @staticmethod
    def _list(rows: list[tuple], depth: int, empty: str) -> str:
        if not rows:
            return f'<p class="muted">{esc(empty)}</p>'
        out = []
        for title, sub, path in rows:
            s = f'<span class="row-sub muted">{esc(sub)}</span>' if sub else ""
            if path:
                out.append(f'<li><a href="{_rel(depth)}{_u(path)}">{esc(title)}</a>{s}</li>')
            else:
                out.append(f'<li><span class="unlinked">{esc(title)}</span> '
                           f'<span class="chip">not saved</span>{s}</li>')
        return '<ul class="rows">\n' + "\n".join(out) + "\n</ul>"

    # ------------------------------------------------------------------ people / groups
    def _people(self, cid: int) -> str:
        staff = self.store.records(cid, "person", include_orphans=False)
        secs = self.store.records(cid, "section", include_orphans=False)
        if not staff and not secs:
            return '<p class="muted">The teaching team was not available to your account.</p>'
        out = []
        if staff:
            lis = []
            for p in sorted(staff, key=lambda r: r["title"].lower()):
                e = p["extra"]
                mail = (f' · <a href="mailto:{esc(e["email"])}">{esc(e["email"])}</a>'
                        if e.get("email") and "@" in e["email"] else "")
                lis.append(f'<li>{esc(p["title"])} <span class="chip">'
                           f'{esc(", ".join(e.get("roles") or []))}</span>{mail}</li>')
            out.append('<h3>Teaching team</h3><ul class="rows">' + "".join(lis) + "</ul>")
        if secs:
            out.append('<h3>Sections</h3><ul class="rows">'
                       + "".join(f'<li>{esc(s["title"])}</li>' for s in secs) + "</ul>")
        return "\n".join(out)

    def _groups(self, cid: int, groups: list[dict], depth: int) -> str:
        out = []
        pages = self.store.records(cid, "groupPage", include_orphans=False)
        discs = self.store.records(cid, "groupDiscussion", include_orphans=False)
        for g in groups:
            gid = str(g["canvas_id"])
            rows = [(r["title"], "page", r.get("local_path")) for r in pages
                    if str(r["extra"].get("group_id")) == gid]
            rows += [(r["title"], "discussion", r.get("local_path")) for r in discs
                     if str(r["extra"].get("group_id")) == gid]
            desc = g["extra"].get("description") or ""
            out.append(f'<h3>{esc(g["title"])}</h3>'
                       + (f'<p class="muted">{esc(desc)}</p>' if desc else "")
                       + self._list(rows, depth, "Nothing saved for this group yet.")
                       + '<p class="muted small">Group files are in the Files section under '
                         f'Groups / {esc(g["title"])}.</p>')
        return "\n".join(out)

    # ------------------------------------------------------------------ timeline
    def _timeline(self) -> str:
        """Every deadline across every course in date order: overdue, this
        week, later, and past ones done or closed."""
        from datetime import timedelta
        now = self.now or datetime.now(timezone.utc)
        groups: dict[str, list[str]] = {"Overdue": [], "This week": [], "Later": [], "Past": []}
        rows = []
        for c in self.store.courses():
            for a in self.store.records(c["canvas_id"], "assignment", include_orphans=False):
                due = parse_iso(a["extra"].get("due_at"))
                if due:
                    rows.append((due, c, a))
        for due, c, a in sorted(rows, key=lambda t: t[0]):
            sub = a["extra"].get("submission") or {}
            score, pts = sub.get("score"), a["extra"].get("points")
            if score is not None and pts is not None:
                status = f"graded {_trim(score)} / {_trim(pts)}"
            elif sub.get("excused"):
                status = "excused"
            elif sub.get("submitted_at") or sub.get("workflow_state") in ("submitted", "pending_review"):
                status = "submitted"
            elif sub.get("missing"):
                status = "missing"
            else:
                status = ""
            done = bool(status) and status != "missing"
            if due < now:
                key = "Past" if done else "Overdue"
            else:
                key = "This week" if due < now + timedelta(days=7) else "Later"
            link = a.get("local_path")
            title = (f'<a href="{_u(link)}">{esc(a["title"])}</a>' if link else esc(a["title"]))
            groups[key].append(f'<li>{title} <span class="chip">{esc(c["code"])}</span>'
                               f'<span class="row-sub muted">{esc(_date(due.isoformat()))}'
                               f'{esc(" · " + status if status else "")}</span></li>')
        if not rows:
            return '<main class="content"><h1>Timeline</h1><p class="muted">No deadlines saved yet.</p></main>'
        parts = [f'<h2>{esc(k)}</h2><ul class="rows">{"".join(v)}</ul>' for k, v in groups.items() if v]
        return ('<main class="content"><p><a href="index.html">← All courses</a></p><h1>Timeline</h1>'
                + "".join(parts) + "</main>")

    # ------------------------------------------------------------------ links and manifest
    _LINK_KINDS = ("syllabus", "page", "assignment", "announcement", "discussion")

    def _outside_links(self, cid: int, course_dir: Path) -> str:
        """Every link that leaves Canvas: module items to other sites, and links
        inside the course's pages, each with where it appears."""
        from urllib.parse import urlsplit
        from . import html_scan as hs
        canvas = (urlsplit(self.base_url).hostname or "").lower()
        found: dict[str, tuple[str, list[str]]] = {}

        def add(url: str, label: str, where: str) -> None:
            host = (urlsplit(url).hostname or "").lower()
            if not url.startswith(("http://", "https://")) or not host or host == canvas:
                return
            entry = found.setdefault(url, (label, []))
            if where not in entry[1]:
                entry[1].append(where)

        for it in self.store.records(cid, "moduleItem", include_orphans=False):
            e = it["extra"]
            if e.get("type") in ("ExternalUrl", "ExternalTool") and e.get("external_url"):
                add(e["external_url"], it["title"], "Modules")
        for kind in self._LINK_KINDS:
            for r in self.store.records(cid, kind, include_orphans=False):
                path = self.layout.root / r["local_path"] if r.get("local_path") else None
                if not path or not path.is_file():
                    continue
                for tag in hs.scan_tags(path.read_text(encoding="utf-8", errors="replace")):
                    href = tag.attr("href") if tag.name == "a" else None
                    if href:
                        add(hs.decode_entities(href), "", r["title"] or kind)
        if not found:
            return '<p class="muted">This course links to no outside websites.</p>'
        lis = "".join(
            f'<li><a href="{esc(url)}" rel="noopener noreferrer">{esc(label or url)}</a>'
            f'<span class="row-sub muted">{esc(url if label else "")}{" · " if label else ""}'
            f'on {esc(", ".join(where[:5]))}</span></li>'
            for url, (label, where) in sorted(found.items(), key=lambda kv: (kv[1][0] or kv[0]).lower()))
        return (f'<p class="muted">{len(found)} link(s) to other websites. They need the internet '
                f'and may have changed since.</p><ul class="rows">{lis}</ul>')

    def _markdown_copies(self) -> list[Path]:
        """Each saved page, assignment, announcement, discussion and syllabus as
        Markdown too: `courses/<course>/markdown/<section>/<name>.md`."""
        from . import markdown
        out = []
        for c in self.store.courses():
            course_root = self.layout.root / c["directory"]
            for kind in self._LINK_KINDS:
                for r in self.store.records(c["canvas_id"], kind, include_orphans=False):
                    html = self.layout.root / r["local_path"] if r.get("local_path") else None
                    if not html or not html.is_file() or course_root not in html.parents:
                        continue
                    rel = html.relative_to(course_root).with_suffix(".md")
                    text = markdown.from_html(html.read_text(encoding="utf-8", errors="replace"), r["title"] or "")
                    out.append(self._write(course_root / "markdown" / rel, text))
        return out

    def _not_saved(self) -> str:
        """What the last sync couldn't save, and why, as a spreadsheet (same
        columns as the Mac app's)."""
        import csv
        import io
        buf = io.StringIO()
        w = csv.writer(buf)
        w.writerow(["Outcome", "Kind", "Canvas id", "Reason"])
        runs = self.store.runs(1)
        for f in (runs[0]["failures"] if runs else []):
            w.writerow(["Failed", f.get("kind", ""), f.get("key", ""), f.get("message", "")])
        return "\ufeff" + buf.getvalue()

    def _manifest(self) -> str:
        """Every saved file with its size and SHA-256, to check the archive later
        (or a copy of it) is complete and unchanged."""
        import csv
        import io
        buf = io.StringIO()
        w = csv.writer(buf)
        w.writerow(["Path", "Bytes", "SHA-256", "Saved"])
        for a in sorted(self.store.assets(state="complete"), key=lambda a: a["relative_path"]):
            w.writerow([a["relative_path"], a.get("bytes") or 0, a.get("sha256") or "",
                        a.get("last_downloaded_at") or ""])
        return "\ufeff" + buf.getvalue()

    # ------------------------------------------------------------------ grades
    def _grades_csv(self, cid: int) -> str:
        """Every assignment's mark, as a spreadsheet (UTF-8 with a BOM, so Excel
        reads the accents right)."""
        import csv
        import io
        buf = io.StringIO()
        w = csv.writer(buf)
        w.writerow(["Assignment", "Group", "Score", "Out of", "Percent", "Status",
                    "Class mean", "Class low", "Class high", "Due"])
        for name, _, rows in grades.course_groups(self.store, cid):
            for a in rows:
                e = a["extra"]
                sub, st = e.get("submission") or {}, e.get("score_statistics") or {}
                score, pts = sub.get("score"), e.get("points")
                pct = f"{100 * score / pts:.1f}" if score is not None and pts else ""
                status = ("excused" if sub.get("excused") else "missing" if sub.get("missing")
                          else "late" if sub.get("late") else "")
                w.writerow([a["title"], name, _trim(score) if score is not None else "",
                            _trim(pts) if pts is not None else "", pct, status,
                            *(_trim(round(st[k], 1)) if k in st else "" for k in ("mean", "min", "max")),
                            e.get("due_at") or ""])
        return "\ufeff" + buf.getvalue()

    def _grades(self, cid: int) -> str:
        official = self.store.record(cid, "courseGrade", "enrollment")
        outcomes = self.store.records(cid, "outcome", include_orphans=False)
        groups = grades.course_groups(self.store, cid)
        if not groups and not official and not outcomes:
            return '<p class="muted">No graded work yet.</p>'
        overall = grades.weighted_course_percentage([g for _, g, _ in groups])
        head = '<p class="muted">Nothing has been graded yet.</p>'
        if overall is not None:
            head = (f'<p><strong>Current mark: {overall:.1f}%</strong> '
                    f'<span class="chip">{esc(grades.label(overall, "australia"))}</span> '
                    f'<span class="muted small">(Australian HD/D/C/P bands; weights as set in Canvas)'
                    f'</span></p>')
        out = []
        if official:
            o = official["extra"]
            cur, fin = o.get("current_score"), o.get("final_score")
            bits = []
            if cur is not None:
                bits.append(f"current <strong>{cur:.1f}%</strong>"
                            + (f" ({esc(o['current_grade'])})" if o.get("current_grade") else ""))
            if fin is not None:
                bits.append(f"final (ungraded counted as zero) {fin:.1f}%"
                            + (f" ({esc(o['final_grade'])})" if o.get("final_grade") else ""))
            if bits:
                out.append('<p><strong>Canvas reports:</strong> ' + " · ".join(bits) + "</p>")
        out.append(head)
        if groups:
            out.append('<p><a href="grades.csv">Download as a spreadsheet (.csv)</a></p>')
        for name, group, rows in groups:
            p = group.percent
            weight = f" · {_trim(group.weight_percent)}% of grade" if group.weight_percent else ""
            pct = f" · {p:.1f}%" if p is not None else ""
            lis = []
            for a in rows:
                sub = a["extra"].get("submission") or {}
                score = sub.get("score")
                pts = a["extra"].get("points")
                mark = (f"{_trim(score)} / {_trim(pts)}" if score is not None and pts is not None
                        else "not graded" if pts is not None else "")
                state = " · missing" if sub.get("missing") else " · late" if sub.get("late") else ""
                st = a["extra"].get("score_statistics") or {}
                stats = " · ".join(f"{label} {_trim(round(st[k], 1))}" for k, label in
                                   (("mean", "class mean"), ("min", "low"), ("max", "high")) if k in st)
                lis.append(f'<li>{esc(a["title"])}<span class="row-sub muted">{esc(mark)}'
                           f'{esc(state)}{esc(" · " + stats if stats else "")}</span></li>')
            out.append(f'<h3>{esc(name)}<span class="muted small">{esc(weight + pct)}</span></h3>'
                       f'<ul class="rows">{"".join(lis)}</ul>')
        for scale in self.store.records(cid, "gradingScale", include_orphans=False):
            bands = scale["extra"].get("bands") or []
            rows = "".join(f"<tr><td>{esc(b['name'])}</td><td>{_trim(round(b['value'] * 100, 1))}% and above</td></tr>"
                           for b in bands)
            out.append(f'<h3>{esc(scale["title"])}</h3><table class="grading-scale">{rows}</table>')
        if outcomes:
            lis = []
            for o in outcomes:
                e = o["extra"]
                score = (f"{_trim(e['score'])} / {_trim(e['possible'])}"
                         if e.get("score") is not None and e.get("possible") is not None else "")
                state = " · mastered" if e.get("mastery") else ""
                lis.append(f'<li>{esc(o["title"])}<span class="row-sub muted">{esc(score)}'
                           f'{esc(state)}</span></li>')
            out.append('<h3>Learning outcomes</h3><ul class="rows">' + "".join(lis) + "</ul>")
        return "\n".join(out)

    # ------------------------------------------------------------------ files
    def _file_tree(self, cid: int, depth: int) -> str:
        files = self.store.records(cid, "file", include_orphans=False)
        if not files:
            return '<p class="muted">No files.</p>'
        tree: dict = {}
        for f in files:
            full = f["extra"].get("full_path") or f["title"]
            parts = [p for p in full.split("/") if p]
            if parts and parts[0].lower() == "course files":
                parts = parts[1:]
            node = tree
            for p in parts[:-1]:
                node = node.setdefault(p, {})
            node.setdefault("\0files", []).append(f)
        return '<ul class="tree">\n' + self._tree_nodes(tree, depth, 0) + "\n</ul>"

    def _tree_nodes(self, node: dict, depth: int, level: int) -> str:
        if level >= MAX_TREE_DEPTH:
            return '<li class="muted">…</li>'
        out = []
        folders = sorted((k for k in node if k != "\0files"), key=str.lower)
        for name in folders:
            kids = self._tree_nodes(node[name], depth, level + 1) or '<li class="muted">Empty</li>'
            out.append(f'<li class="folder">\n  <details{" open" if level == 0 else ""}>\n'
                       f'    <summary>{esc(name)}</summary>\n    <ul>\n{kids}\n    </ul>\n'
                       f'  </details>\n</li>')
        for f in sorted(node.get("\0files", []), key=lambda r: r["title"].lower()):
            size = f' <span class="row-sub muted">{_byte_size(f["size_bytes"])}</span>' \
                if f.get("size_bytes") else ""
            lock = ' <span class="chip locked">Locked</span>' if f["locked"] else ""
            path = f.get("local_path")
            on_disk = path and (self.layout.root / path).is_file()
            if on_disk:
                out.append(f'<li class="file"><a href="{_rel(depth)}{_u(path)}">{esc(f["title"])}</a>'
                           f"{size}{lock}</li>")
            else:
                out.append(f'<li class="file"><span class="unlinked">{esc(f["title"])}</span> '
                           f'<span class="chip">not downloaded</span>{size}{lock}</li>')
        return "\n".join(out)
