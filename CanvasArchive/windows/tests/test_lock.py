import multiprocessing
import threading

import pytest

from canvasarchive.lock import ArchiveLock, SyncInProgress
from tests.test_engine import build


def test_second_acquire_is_refused_until_release(tmp_path):
    a = ArchiveLock(tmp_path)
    a.acquire()
    b = ArchiveLock(tmp_path)
    with pytest.raises(SyncInProgress) as e:
        b.acquire()
    assert "already running" in str(e.value)
    a.release()
    b.acquire()
    b.release()


def _hold(path, ready, release):
    lock = ArchiveLock(path)
    lock.acquire()
    ready.set()
    release.wait(10)
    lock.release()


def test_lock_works_across_processes_and_is_freed_on_exit(tmp_path):
    ctx = multiprocessing.get_context("spawn")
    ready, release = ctx.Event(), ctx.Event()
    p = ctx.Process(target=_hold, args=(str(tmp_path), ready, release))
    p.start()
    assert ready.wait(20)
    with pytest.raises(SyncInProgress):
        ArchiveLock(tmp_path).acquire()
    p.terminate()                 # a crash, not a clean release
    p.join(10)
    ArchiveLock(tmp_path).acquire()   # no stale lock to clean up


def test_two_syncs_cannot_run_at_once(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    held = ArchiveLock(layout.root)
    held.acquire()
    with pytest.raises(SyncInProgress):
        engine.run(course_ids=[7])
    held.release()
    assert not engine.run(course_ids=[7]).failures


