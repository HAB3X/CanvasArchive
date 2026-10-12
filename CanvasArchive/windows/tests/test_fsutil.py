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
