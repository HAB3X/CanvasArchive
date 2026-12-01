"""Full-text search over the archive (SQLite FTS5) — port of Search/FTS5Index.swift."""

from __future__ import annotations

import hashlib
import re
import sqlite3
import threading
from dataclasses import dataclass
from pathlib import Path
from typing import Optional


@dataclass
class SearchHit:
    course_id: int
    kind: str
    key: str
    title: str
    path: str
    snippet: str      # plain text with <b>…</b> around matched terms
    score: float


def _fts_query(raw: str) -> str:
    """User text -> a safe FTS5 query: every term quoted, the last one a prefix."""
    terms = [t for t in re.findall(r"[\w'-]+", raw, flags=re.UNICODE) if t]
    if not terms:
        return ""
    quoted = [f'"{t.replace(chr(34), "")}"' for t in terms]
    quoted[-1] += "*"
    return " ".join(quoted)


class SearchIndex:
    def __init__(self, path: Path | str) -> None:
        self.path = str(path)
        if self.path != ":memory:":
            Path(self.path).parent.mkdir(parents=True, exist_ok=True)
        self._db = sqlite3.connect(self.path, check_same_thread=False)
        self._lock = threading.RLock()
        self._batching = False
        with self._lock:
            self._db.execute(
                "CREATE VIRTUAL TABLE IF NOT EXISTS docs USING fts5("
                "title, body, course_id UNINDEXED, kind UNINDEXED, key UNINDEXED, path UNINDEXED,"
                " tokenize='unicode61 remove_diacritics 2')")
            # (course, kind, key) -> rowid + content hash. Deleting from an FTS5 table
            # by an UNINDEXED column is a full scan, which made a big sync quadratic;
            # this side table makes upsert O(1) and lets unchanged docs be skipped.
            self._db.execute(
                "CREATE TABLE IF NOT EXISTS doc_keys(course_id INTEGER, kind TEXT, key TEXT, "
                "docid INTEGER, digest TEXT, PRIMARY KEY(course_id, kind, key))")
            # Text read out of downloaded documents, by file SHA-256, so a sync
            # reads only new or changed files (doctext.py).
            self._db.execute("CREATE TABLE IF NOT EXISTS doc_text(sha256 TEXT PRIMARY KEY, text TEXT)")
            self._commit()

    def close(self) -> None:
        with self._lock:
            self._db.commit()
            self._db.close()

    def _commit(self) -> None:
        if not self._batching:
            self._db.commit()

    def batch(self):
        """One transaction for many upserts."""
        idx = self

        class _B:
            def __enter__(self_inner):
                idx._lock.acquire()
                idx._batching = True
                return idx

            def __exit__(self_inner, exc_type, *rest):
                try:
                    idx._batching = False
                    idx._db.rollback() if exc_type else idx._db.commit()
                finally:
                    idx._lock.release()
        return _B()

    def cached_text(self, sha256: str) -> str | None:
        with self._lock:
            row = self._db.execute("SELECT text FROM doc_text WHERE sha256=?", (sha256,)).fetchone()
        return row[0] if row else None

    def keep_text(self, sha256: str, text: str) -> None:
        with self._lock:
            self._db.execute("INSERT OR REPLACE INTO doc_text(sha256, text) VALUES (?,?)", (sha256, text))
            self._commit()

    def upsert(self, course_id: int, kind: str, key: str, title: str, body: str, path: str) -> None:
        digest = hashlib.sha1(f"{title}\x00{path}\x00{body}".encode("utf-8")).hexdigest()
        with self._lock:
            row = self._db.execute(
                "SELECT docid, digest FROM doc_keys WHERE course_id=? AND kind=? AND key=?",
                (course_id, kind, key)).fetchone()
            if row and row[1] == digest:
                return                        # unchanged: nothing to re-index
            if row:
                self._db.execute("DELETE FROM docs WHERE rowid=?", (row[0],))
            cur = self._db.execute(
                "INSERT INTO docs(title, body, course_id, kind, key, path) VALUES (?,?,?,?,?,?)",
                (title, body, course_id, kind, key, path))
            self._db.execute(
                "INSERT OR REPLACE INTO doc_keys(course_id, kind, key, docid, digest) "
                "VALUES (?,?,?,?,?)", (course_id, kind, key, cur.lastrowid, digest))
            self._commit()

    def remove(self, course_id: int, kind: str, key: str) -> None:
        with self._lock:
            row = self._db.execute(
                "SELECT docid FROM doc_keys WHERE course_id=? AND kind=? AND key=?",
                (course_id, kind, key)).fetchone()
            if row:
                self._db.execute("DELETE FROM docs WHERE rowid=?", (row[0],))
                self._db.execute("DELETE FROM doc_keys WHERE course_id=? AND kind=? AND key=?",
                                 (course_id, kind, key))
            self._commit()

    def count(self) -> int:
        with self._lock:
            return self._db.execute("SELECT count(*) FROM docs").fetchone()[0]

    def search(self, query: str, limit: int = 25, course_id: Optional[int] = None,
               mark: tuple[str, str] = ("<b>", "</b>")) -> list[SearchHit]:
        q = _fts_query(query)
        if not q:
            return []
        sql = ("SELECT course_id, kind, key, title, path, "
               "snippet(docs, 1, ?, ?, '…', 12), bm25(docs, 5.0, 1.0) "
               "FROM docs WHERE docs MATCH ?")
        params: list = [mark[0], mark[1], q]
        if course_id is not None:
            sql += " AND course_id = ?"
            params.append(course_id)
        sql += " ORDER BY bm25(docs, 5.0, 1.0) LIMIT ?"
        params.append(limit)
        with self._lock:
            try:
                rows = self._db.execute(sql, params).fetchall()
            except sqlite3.OperationalError:
                return []
        return [SearchHit(int(r[0]), r[1], r[2], r[3], r[4], r[5], float(r[6])) for r in rows]
