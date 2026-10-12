"""Archive integrity check — port of the Swift engine's verifyOnDisk, extended.

Compares what the database says was saved with what is actually on disk. With
`repair`, anything missing or damaged is flagged `failed`, which is exactly what
makes the next sync download or regenerate it.
"""

from __future__ import annotations

import hashlib
from dataclasses import dataclass, field
from pathlib import Path

from .layout import ArchiveLayout
from .store import Store

_FILE_KINDS = ("file", "myFile")
_HTML_KINDS = ("syllabus", "page", "pageRevision", "assignment", "quiz", "announcement",
               "discussion", "groupPage", "groupDiscussion", "conversation", "moduleItem")


@dataclass
class VerifyResult:
    checked: int = 0
    missing: list[str] = field(default_factory=list)
    corrupt: list[str] = field(default_factory=list)
    repaired: int = 0

    @property
    def ok(self) -> bool:
        return not self.missing and not self.corrupt


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def verify(store: Store, layout: ArchiveLayout, deep: bool = False,
           repair: bool = False) -> VerifyResult:
    res = VerifyResult()
    root = layout.root

    with store.batch():
        for a in store.assets(state="complete"):
            res.checked += 1
            p = root / a["relative_path"]
            problem = None
            if not p.is_file():
                res.missing.append(a["relative_path"])
                problem = "missing on disk"
            elif a.get("bytes") and p.stat().st_size != a["bytes"]:
                res.corrupt.append(a["relative_path"])
                problem = f"size {p.stat().st_size} != recorded {a['bytes']}"
            elif deep and a.get("sha256") and _sha256(p) != a["sha256"]:
                res.corrupt.append(a["relative_path"])
                problem = "checksum mismatch"
            if problem and repair:
                store.upsert_asset(a["relative_path"], state="failed", last_error=problem)
                res.repaired += 1

        for c in store.courses() + [{"canvas_id": 0}]:
            cid = c["canvas_id"]
            for kind in _FILE_KINDS + _HTML_KINDS:
                for r in store.records(cid, kind, include_orphans=False):
                    path = r.get("local_path")
                    if not path or r.get("state") == "failed":
                        continue
                    res.checked += 1
                    if not (root / path).is_file():
                        res.missing.append(path)
                        if repair:
                            store.upsert_record(cid, kind, r["key"], state="failed",
                                                last_error="missing on disk")
                            res.repaired += 1
    res.missing = sorted(set(res.missing))
    res.corrupt = sorted(set(res.corrupt))
    return res
