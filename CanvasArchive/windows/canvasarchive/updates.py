"""Is there a newer CanvasArchive on the releases page?

Asks GitHub for the latest published release (drafts are never returned) and
compares its tag with this build's version. A private repository, no network
or an unknown version all answer "unknown" with the releases page to open;
nothing here ever fails the app.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Callable, Optional

import httpx

from . import __version__
from .client import USER_AGENT, _tls_verify

RELEASES_PAGE = "https://github.com/HAB3X/CanvasArchive/releases"
LATEST_API = "https://api.github.com/repos/HAB3X/CanvasArchive/releases/latest"


@dataclass(frozen=True)
class UpdateInfo:
    state: str              # "newer" | "current" | "unknown"
    latest: Optional[str]   # e.g. "0.4.0"
    url: str                # where to get it
    message: str


def parse_version(text: str) -> Optional[tuple[int, ...]]:
    m = re.fullmatch(r"v?(\d+(?:\.\d+)*)", (text or "").strip())
    return tuple(int(p) for p in m.group(1).split(".")) if m else None


def check(current: str = __version__, fetch: Optional[Callable[[], httpx.Response]] = None) -> UpdateInfo:
    def default_fetch() -> httpx.Response:
        with httpx.Client(timeout=10, verify=_tls_verify()) as http:
            return http.get(LATEST_API, headers={"Accept": "application/vnd.github+json",
                                                 "User-Agent": USER_AGENT})
    try:
        resp = (fetch or default_fetch)()
        body = resp.json() if resp.status_code == 200 else {}
    except (httpx.HTTPError, ValueError):
        return UpdateInfo("unknown", None, RELEASES_PAGE, "Couldn't check for updates (no connection).")
    tag = body.get("tag_name") if isinstance(body, dict) else None
    latest, mine = parse_version(tag or ""), parse_version(current)
    if latest is None:
        return UpdateInfo("unknown", None, RELEASES_PAGE,
                          "Couldn't check for updates here; the releases page has the latest version.")
    url = body.get("html_url") or RELEASES_PAGE
    shown = ".".join(map(str, latest))
    if mine is None:
        return UpdateInfo("unknown", shown, url, f"The latest version is {shown}.")
    if latest > mine:
        return UpdateInfo("newer", shown, url, f"CanvasArchive {shown} is available (you have {current}).")
    return UpdateInfo("current", shown, url, f"You have the latest version ({current}).")
