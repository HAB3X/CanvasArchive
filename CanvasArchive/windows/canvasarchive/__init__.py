"""Cross-platform port of the CanvasArchive Swift engine (see ../README.md)."""

try:   # written by packaging/build.py from the release tag
    from ._release import VERSION as __version__
except ImportError:
    __version__ = "dev"
