"""The incremental-sync decision table — port of Sync/SyncPlan.swift (SyncDiff).

Retention stance: Canvas removing an item is NEVER a delete here. The planner
emits `orphan`, the record's state flips to `orphaned`, and the bytes stay put.
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
from typing import Optional

CREATE = "create"
UPDATE_REVISION = "updateRevision"
UNCHANGED = "unchanged"
RELOCK = "relock"
ORPHAN = "orphan"
RETRY_FAILED = "retryFailed"


@dataclass
class Local:
    exists: bool
    state: str = "pending"
    canvas_updated_at: Optional[datetime] = None
    etag: Optional[str] = None
    content_hash: Optional[str] = None
    revision: int = 0
    locked_for_user: bool = False
    unlock_at: Optional[datetime] = None
    lock_at: Optional[datetime] = None


@dataclass
class Remote:
    updated_at: Optional[datetime] = None
    etag: Optional[str] = None
    content_hash: Optional[str] = None
    size_bytes: Optional[int] = None
    prior_size_bytes: Optional[int] = None
    locked_for_user: bool = False
    unlock_at: Optional[datetime] = None
    lock_at: Optional[datetime] = None


@dataclass
class Verdict:
    action: str
    reason: str


def _iso(d: datetime) -> str:
    return d.strftime("%Y-%m-%dT%H:%M:%SZ")


def lock_changed(local: Local, remote: Remote) -> bool:
    return (local.locked_for_user != remote.locked_for_user
            or local.unlock_at != remote.unlock_at
            or local.lock_at != remote.lock_at)


def decide(local: Local, remote: Remote) -> Verdict:
    if not local.exists:
        return Verdict(CREATE, "no local record")
    if local.state == "failed":
        return Verdict(RETRY_FAILED, "previous sync left it in .failed")

    moved = lock_changed(local, remote)

    def settled(why: str) -> Verdict:
        if moved:
            return Verdict(RELOCK, f"content unchanged ({why}); lock state moved")
        return Verdict(UNCHANGED, why)

    if remote.etag and remote.etag == local.etag:
        return settled("ETag match")
    if remote.content_hash and remote.content_hash == local.content_hash:
        return settled("content hash match")
    if local.canvas_updated_at and remote.updated_at and remote.updated_at <= local.canvas_updated_at:
        return settled(f"updated_at not newer ({_iso(remote.updated_at)} <= "
                       f"{_iso(local.canvas_updated_at)})")
    if remote.content_hash and local.content_hash and remote.content_hash != local.content_hash:
        return Verdict(UPDATE_REVISION, "content hash changed")
    if remote.updated_at:
        newer = remote.updated_at > local.canvas_updated_at if local.canvas_updated_at else True
        if newer:
            if (remote.size_bytes is not None and remote.prior_size_bytes is not None
                    and remote.size_bytes == remote.prior_size_bytes):
                return settled(f"updated_at newer but size unchanged ({remote.size_bytes} B)"
                               " - metadata touch")
            if remote.size_bytes is not None and remote.prior_size_bytes is not None:
                note = f"size {remote.prior_size_bytes} B -> {remote.size_bytes} B"
            else:
                note = "size unknown"
            return Verdict(UPDATE_REVISION, f"updated_at {_iso(remote.updated_at)} newer, {note}")
    return settled("no change signal")


def orphan_verdict() -> Verdict:
    return Verdict(ORPHAN, "absent from Canvas fetch - kept on disk, state -> orphaned")
