"""`python -m canvasarchive` — with no arguments, open the local web UI."""

import sys

from .cli import main

if __name__ == "__main__":
    argv = sys.argv[1:] or ["serve"]
    raise SystemExit(main(argv))
