"""Read a `cookies.txt` file (the Netscape format browser extensions such as
"Get cookies.txt LOCALLY" export) and keep one Canvas host's cookies: the
sign-in for schools whose sign-in page won't load in the app window.

Each line: domain, include-subdomains, path, secure, expiry (Unix seconds, 0
for a session cookie), name, value, separated by tabs. `#HttpOnly_` before the
domain marks an HttpOnly cookie; other `#` lines are comments. The Mac app's
CookiesFile.swift reads the same way.
"""

from __future__ import annotations

import time
from typing import Optional


def cookies_for(text: str, host: str, now: Optional[float] = None) -> dict[str, str]:
    """Name -> value of the unexpired cookies `host` would be sent; a later
    line with the same name wins."""
    now = time.time() if now is None else now
    host = host.lower()
    out: dict[str, str] = {}
    for line in text.splitlines():
        if line.startswith("#HttpOnly_"):
            line = line[len("#HttpOnly_"):]
        elif line.startswith("#") or not line.strip():
            continue
        f = line.split("\t")
        if len(f) < 7 or not f[5]:
            continue
        bare = f[0].lower().lstrip(".")
        if not (host == bare or host.endswith("." + bare)):
            continue
        try:
            expiry = float(f[4])
        except ValueError:
            expiry = 0
        if 0 < expiry < now:
            continue
        out.pop(f[5], None)
        out[f[5]] = "\t".join(f[6:]).strip("\r\n")
    return out
