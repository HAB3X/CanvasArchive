from canvasarchive.fsutil import atomic_write_bytes, long_path


def test_windows_long_path_prefixes():
    assert long_path("C:\\a\\b", windows=True).startswith("\\\\?\\C:")
    assert long_path("\\\\server\\share\\x", windows=True) == "\\\\?\\UNC\\server\\share\\x"
    assert long_path("\\\\?\\C:\\already", windows=True) == "\\\\?\\C:\\already"


def test_posix_unchanged(tmp_path):
    assert long_path(str(tmp_path), windows=False) == str(tmp_path)


def test_atomic_write(tmp_path):
    dest = tmp_path / "d" / "f.txt"
    atomic_write_bytes(dest, b"x")
    assert dest.read_bytes() == b"x"
    assert not list(dest.parent.glob("*.part"))


def test_replace_retries_through_a_sharing_violation(tmp_path, monkeypatch):
    import os
    from canvasarchive import fsutil
    src, dst = tmp_path / "a.part", tmp_path / "a"
    src.write_text("x")
    real, calls, slept = os.replace, {"n": 0}, []

    def flaky(a, b):
        calls["n"] += 1
        if calls["n"] < 3:
            raise PermissionError("being scanned")
        return real(a, b)

    monkeypatch.setattr(fsutil.os, "replace", flaky)
    fsutil.replace_with_retry(src, dst, sleeper=slept.append)
    assert dst.read_text() == "x" and calls["n"] == 3 and len(slept) == 2


def test_replace_gives_up_eventually(tmp_path, monkeypatch):
    import os
    import pytest
    from canvasarchive import fsutil
    monkeypatch.setattr(fsutil.os, "replace",
                        lambda a, b: (_ for _ in ()).throw(PermissionError("locked")))
    with pytest.raises(PermissionError):
        fsutil.replace_with_retry(tmp_path / "a", tmp_path / "b", attempts=3, sleeper=lambda s: None)
