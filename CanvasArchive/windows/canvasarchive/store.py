"""SQLite metadata store (replaces the SwiftData models).

One generic `records` table holds every syncable Canvas object, keyed by
(course_id, kind, key); the kind-specific fields that nothing queries on live
in `extra` as JSON. That keeps the schema small and lets new Canvas object
kinds be added without a migration.

  kinds: syllabus page assignment announcement discussion module moduleItem
         file folder tab placeholder
"""

from __future__ import annotations

import json
import sqlite3
import threading
from pathlib import Path
from typing import Any, Iterable, Optional

SCHEMA_VERSION = 1

_SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS courses (
  canvas_id INTEGER PRIMARY KEY, name TEXT, code TEXT, term TEXT, default_view TEXT,
  start_at TEXT, end_at TEXT, canvas_updated_at TEXT, content_hash TEXT,
  banner_path TEXT, directory TEXT, last_synced_at TEXT
);
CREATE TABLE IF NOT EXISTS records (
  course_id INTEGER NOT NULL, kind TEXT NOT NULL, key TEXT NOT NULL,
  canvas_id INTEGER, title TEXT, local_path TEXT, content_hash TEXT,
  canvas_updated_at TEXT, etag TEXT, revision INTEGER NOT NULL DEFAULT 0,
  state TEXT NOT NULL DEFAULT 'pending', locked INTEGER NOT NULL DEFAULT 0,
  unlock_at TEXT, lock_at TEXT, lock_explanation TEXT, author TEXT, posted_at TEXT,
  size_bytes INTEGER, position INTEGER, parent_key TEXT, extra TEXT,
  last_fetched_at TEXT, last_error TEXT,
  PRIMARY KEY (course_id, kind, key)
);
CREATE INDEX IF NOT EXISTS records_kind ON records(kind);
CREATE TABLE IF NOT EXISTS entries (
  course_id INTEGER NOT NULL, topic_id INTEGER NOT NULL, canvas_id INTEGER NOT NULL,
  parent_id INTEGER, author TEXT, message_html TEXT, created_at TEXT, updated_at TEXT,
  depth INTEGER NOT NULL DEFAULT 0, attachments TEXT,
  PRIMARY KEY (course_id, topic_id, canvas_id)
);
CREATE TABLE IF NOT EXISTS assets (
  relative_path TEXT PRIMARY KEY, course_id INTEGER, source_url TEXT, canvas_file_id INTEGER,
  role TEXT, sha256 TEXT, etag TEXT, mime TEXT, bytes INTEGER DEFAULT 0,
  state TEXT NOT NULL DEFAULT 'planned', last_error TEXT, revision INTEGER DEFAULT 0,
  supersedes TEXT, last_downloaded_at TEXT
);
CREATE TABLE IF NOT EXISTS sync_runs (
  id INTEGER PRIMARY KEY AUTOINCREMENT, started_at TEXT, finished_at TEXT,
  courses TEXT, items_discovered INTEGER, items_updated INTEGER, bytes INTEGER,
  requests INTEGER, cancelled INTEGER, failures TEXT, changes TEXT
);
"""

_RECORD_COLUMNS = (
    "canvas_id", "title", "local_path", "content_hash", "canvas_updated_at", "etag", "revision",
    "state", "locked", "unlock_at", "lock_at", "lock_explanation", "author", "posted_at",
    "size_bytes", "position", "parent_key", "extra", "last_fetched_at", "last_error",
)


class Store:
    def __init__(self, path: Path | str) -> None:
        self.path = str(path)
        if self.path != ":memory:":
            Path(self.path).parent.mkdir(parents=True, exist_ok=True)
        self._db = sqlite3.connect(self.path, check_same_thread=False)
        self._db.row_factory = sqlite3.Row
        self._lock = threading.RLock()
        self._batching = False
        with self._lock:
            if self.path != ":memory:":
                self._db.execute("PRAGMA journal_mode=WAL")
            self._db.executescript(_SCHEMA)
            cols = {r[1] for r in self._db.execute("PRAGMA table_info(entries)")}
            if "attachments" not in cols:          # archives written before attachments existed
                self._db.execute("ALTER TABLE entries ADD COLUMN attachments TEXT")
            run_cols = {r[1] for r in self._db.execute("PRAGMA table_info(sync_runs)")}
            if "changes" not in run_cols:
                self._db.execute("ALTER TABLE sync_runs ADD COLUMN changes TEXT")
            self._db.execute("INSERT OR IGNORE INTO meta(key,value) VALUES('schema_version', ?)",
                             (str(SCHEMA_VERSION),))
            self._commit()

    def close(self) -> None:
        with self._lock:
            self._db.commit()
            self._db.close()

    def _commit(self) -> None:
        if not self._batching:
            self._db.commit()

    def batch(self):
        """Group many writes into one transaction (one fsync, not thousands)."""
        return _Batch(self)

    # ------------------------------------------------------------- generic
    def execute(self, sql: str, params: Iterable[Any] = ()) -> list[sqlite3.Row]:
        with self._lock:
            cur = self._db.execute(sql, tuple(params))
            rows = cur.fetchall()
            self._commit()
            return rows

    def transaction(self):
        return _Tx(self)

    # ------------------------------------------------------------- courses
    def upsert_course(self, canvas_id: int, **fields: Any) -> None:
        cols = ("name", "code", "term", "default_view", "start_at", "end_at",
                "canvas_updated_at", "content_hash", "banner_path", "directory", "last_synced_at")
        vals = [fields.get(c) for c in cols]
        with self._lock:
            self._db.execute(
                "INSERT INTO courses(canvas_id," + ",".join(cols) + ") VALUES (?," +
                ",".join("?" * len(cols)) + ") ON CONFLICT(canvas_id) DO UPDATE SET " +
                ",".join(f"{c}=excluded.{c}" for c in cols),
                [canvas_id, *vals])
            self._commit()

    def courses(self) -> list[dict]:
        return [dict(r) for r in self.execute("SELECT * FROM courses ORDER BY name COLLATE NOCASE")]

    # Kinds a course card counts as news: what a student reads.
    NEWS_KINDS = ("page", "assignment", "announcement", "discussion", "module", "quiz")

    def new_counts(self, viewed: dict) -> dict[int, int]:
        """Per course in `viewed` ({course id: ISO time it was last opened}),
        how many records a sync added or changed after that."""
        marks = ",".join("?" * len(self.NEWS_KINDS))
        out: dict[int, int] = {}
        for cid, since in viewed.items():
            rows = self.execute(f"SELECT COUNT(*) FROM records WHERE course_id=? AND state='updated' "
                                f"AND last_fetched_at > ? AND kind IN ({marks})",
                                (int(cid), str(since), *self.NEWS_KINDS))
            out[int(cid)] = int(rows[0][0])
        return out

    def course(self, canvas_id: int) -> Optional[dict]:
        rows = self.execute("SELECT * FROM courses WHERE canvas_id=?", (canvas_id,))
        return dict(rows[0]) if rows else None

    # ------------------------------------------------------------- records
    def upsert_record(self, course_id: int, kind: str, key: str, **fields: Any) -> None:
        values = dict(fields)
        if isinstance(values.get("extra"), (dict, list)):
            values["extra"] = json.dumps(values["extra"], ensure_ascii=False, sort_keys=True)
        for flag in ("locked",):
            if flag in values:
                values[flag] = 1 if values[flag] else 0
        cols = [c for c in _RECORD_COLUMNS if c in values]
        with self._lock:
            if not cols:
                self._db.execute(
                    "INSERT OR IGNORE INTO records(course_id,kind,key) VALUES (?,?,?)",
                    (course_id, kind, key))
            else:
                self._db.execute(
                    "INSERT INTO records(course_id,kind,key," + ",".join(cols) + ") VALUES (?,?,?," +
                    ",".join("?" * len(cols)) + ") ON CONFLICT(course_id,kind,key) DO UPDATE SET " +
                    ",".join(f"{c}=excluded.{c}" for c in cols),
                    [course_id, kind, key, *[values[c] for c in cols]])
            self._commit()

    def record(self, course_id: int, kind: str, key: str) -> Optional[dict]:
        rows = self.execute("SELECT * FROM records WHERE course_id=? AND kind=? AND key=?",
                            (course_id, kind, key))
        return _record(rows[0]) if rows else None

    def records(self, course_id: int, kind: str, *, include_orphans: bool = True) -> list[dict]:
        sql = "SELECT * FROM records WHERE course_id=? AND kind=?"
        if not include_orphans:
            sql += " AND state != 'orphaned'"
        sql += " ORDER BY COALESCE(position, 0), key"
        return [_record(r) for r in self.execute(sql, (course_id, kind))]

    def mark_orphans(self, course_id: int, kind: str, seen_keys: set[str]) -> int:
        """Records no longer returned by Canvas are flagged, never deleted."""
        n = 0
        for r in self.execute("SELECT key, state FROM records WHERE course_id=? AND kind=?",
                              (course_id, kind)):
            if r["key"] not in seen_keys and r["state"] != "orphaned":
                self.execute("UPDATE records SET state='orphaned' WHERE course_id=? AND kind=? AND key=?",
                             (course_id, kind, r["key"]))
                n += 1
        return n

    # ------------------------------------------------------------- entries
    def replace_entries(self, course_id: int, topic_id: int, entries: list[dict]) -> None:
        with self._lock:
            self._db.execute("DELETE FROM entries WHERE course_id=? AND topic_id=?",
                             (course_id, topic_id))
            self._db.executemany(
                "INSERT OR REPLACE INTO entries(course_id,topic_id,canvas_id,parent_id,author,"
                "message_html,created_at,updated_at,depth,attachments) VALUES (?,?,?,?,?,?,?,?,?,?)",
                [(course_id, topic_id, e["canvas_id"], e.get("parent_id"), e.get("author"),
                  e.get("message_html"), e.get("created_at"), e.get("updated_at"),
                  e.get("depth", 0), json.dumps(e.get("attachments") or [])) for e in entries])
            self._commit()

    def entries(self, course_id: int, topic_id: int) -> list[dict]:
        out = []
        for r in self.execute(
                "SELECT * FROM entries WHERE course_id=? AND topic_id=? ORDER BY created_at, canvas_id",
                (course_id, topic_id)):
            d = dict(r)
            d["attachments"] = json.loads(d.get("attachments") or "[]")
            out.append(d)
        return out

    # ------------------------------------------------------------- assets
    def upsert_asset(self, relative_path: str, **fields: Any) -> None:
        cols = ("course_id", "source_url", "canvas_file_id", "role", "sha256", "etag", "mime",
                "bytes", "state", "last_error", "revision", "supersedes", "last_downloaded_at")
        present = [c for c in cols if c in fields]
        with self._lock:
            self._db.execute(
                "INSERT INTO assets(relative_path," + ",".join(present) + ") VALUES (?," +
                ",".join("?" * len(present)) + ") ON CONFLICT(relative_path) DO UPDATE SET " +
                ",".join(f"{c}=excluded.{c}" for c in present),
                [relative_path, *[fields[c] for c in present]])
            self._commit()

    def asset(self, relative_path: str) -> Optional[dict]:
        rows = self.execute("SELECT * FROM assets WHERE relative_path=?", (relative_path,))
        return dict(rows[0]) if rows else None

    def assets(self, course_id: Optional[int] = None, state: Optional[str] = None) -> list[dict]:
        sql, params = "SELECT * FROM assets WHERE 1=1", []
        if course_id is not None:
            sql += " AND course_id=?"; params.append(course_id)
        if state is not None:
            sql += " AND state=?"; params.append(state)
        return [dict(r) for r in self.execute(sql + " ORDER BY relative_path", params)]

    # ------------------------------------------------------------- runs
    def add_run(self, **f: Any) -> int:
        with self._lock:
            cur = self._db.execute(
                "INSERT INTO sync_runs(started_at,finished_at,courses,items_discovered,items_updated,"
                "bytes,requests,cancelled,failures,changes) VALUES (?,?,?,?,?,?,?,?,?,?)",
                (f.get("started_at"), f.get("finished_at"), json.dumps(f.get("courses", [])),
                 f.get("items_discovered", 0), f.get("items_updated", 0), f.get("bytes", 0),
                 f.get("requests", 0), 1 if f.get("cancelled") else 0,
                 json.dumps(f.get("failures", [])), json.dumps(f.get("changes", []))))
            self._commit()
            return int(cur.lastrowid)

    def runs(self, limit: int = 20) -> list[dict]:
        out = []
        for r in self.execute("SELECT * FROM sync_runs ORDER BY id DESC LIMIT ?", (limit,)):
            d = dict(r)
            for k in ("courses", "failures", "changes"):
                try:
                    d[k] = json.loads(d.get(k) or "[]")
                except ValueError:
                    d[k] = []
            out.append(d)
        return out


def _record(row: sqlite3.Row) -> dict:
    d = dict(row)
    extra = d.get("extra")
    d["extra"] = json.loads(extra) if extra else {}
    d["locked"] = bool(d.get("locked"))
    return d


class _Tx:
    """Batch many writes under one lock hold (they still commit individually)."""

    def __init__(self, store: Store) -> None:
        self.store = store

    def __enter__(self) -> Store:
        self.store._lock.acquire()
        return self.store

    def __exit__(self, *exc: object) -> None:
        self.store._lock.release()


class _Batch:
    def __init__(self, store: Store) -> None:
        self.store = store

    def __enter__(self) -> Store:
        self.store._lock.acquire()
        self.store._batching = True
        return self.store

    def __exit__(self, exc_type, *rest) -> None:
        try:
            self.store._batching = False
            if exc_type is None:
                self.store._db.commit()
            else:
                self.store._db.rollback()
        finally:
            self.store._lock.release()
