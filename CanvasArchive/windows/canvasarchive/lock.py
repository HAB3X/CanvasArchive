"""One sync at a time per archive.

A scheduled sync, a manual `sync` and the web UI could otherwise run at once and
fight over the database and files. The lock is an OS-level exclusive lock on a
file inside the archive, so it is released automatically if a process crashes —
there is never a stale lock to clean up.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Optional


class SyncInProgress(Exception):
    pass


class ArchiveLock:
    def __init__(self, root: Path) -> None:
        self.path = Path(root) / ".sync.lock"
        self._fh: Optional[object] = None

    def acquire(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        fh = open(self.path, "a+b")
        try:
            if os.name == "nt":
                import msvcrt
                fh.seek(0)
                msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            fh.close()
            raise SyncInProgress(
                "Another CanvasArchive sync is already running for this archive. "
                "Wait for it to finish (or close it) and try again.") from None
        try:
            fh.seek(0)
            fh.truncate()
            fh.write(f"{os.getpid()}\n".encode())
            fh.flush()
        except OSError:
            pass
        self._fh = fh

    def release(self) -> None:
        fh, self._fh = self._fh, None
        if fh is None:
            return
        try:
            if os.name == "nt":
                import msvcrt
                fh.seek(0)  # type: ignore[attr-defined]
                msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)  # type: ignore[attr-defined]
            else:
                import fcntl
                fcntl.flock(fh.fileno(), fcntl.LOCK_UN)  # type: ignore[attr-defined]
        except OSError:
            pass
        finally:
            fh.close()  # type: ignore[attr-defined]

    def __enter__(self) -> "ArchiveLock":
        self.acquire()
        return self

    def __exit__(self, *exc: object) -> None:
        self.release()
