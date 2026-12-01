"""PyInstaller entry point (outside the package, so imports are absolute).

With no arguments the executable opens the app window; any argument runs the CLI.
"""

import sys

from canvasarchive.cli import main

if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:] or ["app"]))
