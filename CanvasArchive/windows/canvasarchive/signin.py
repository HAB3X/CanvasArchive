"""Signing in to Canvas in a window, the way the person signs in to it in a browser.

The window shows the school's own Canvas login (single sign-on included). Once
it lands on a signed-in Canvas page we take the cookies Canvas set, check them
with one API call, and keep them in the OS credential store. Nothing here
shows a cookie to the person or writes one anywhere else.

This module is the logic only; `desktop.py` drives a real window with it.
"""

from __future__ import annotations

from typing import Callable, Iterable, Optional
from urllib.parse import urlsplit

from .client import CanvasClient, SignedOutError, UnauthorizedError, cookie_secret_from

SESSION_COOKIE = "canvas_session"

# Canvas pages that mean "not signed in yet": the login form and its steps.
_SIGNED_OUT_PREFIXES = ("/login", "/logout")


def domain_matches(cookie_domain: str, host: str) -> bool:
    """RFC 6265 domain match: `.school.edu` covers `canvas.school.edu`."""
    domain = cookie_domain.lower().lstrip(".")
    host = host.lower()
    return bool(domain) and (host == domain or host.endswith("." + domain))


def canvas_cookies(cookies: Iterable[tuple[str, str, str]], host: str) -> dict[str, str]:
    """The (name, value, domain) cookies a browser would send to `host`."""
    return {name: value for name, value, domain in cookies
            if value and domain_matches(domain or host, host)}


def is_signed_in_page(url: Optional[str], host: str) -> bool:
    if not url:
        return False
    parts = urlsplit(url)
    return ((parts.hostname or "").lower() == host.lower()
            and not parts.path.lower().startswith(_SIGNED_OUT_PREFIXES))


def verify_with_canvas(base_url: str, secret: str) -> bool:
    """True when Canvas accepts the sign-in; False when it refuses it.
    Network errors propagate: they say nothing about the sign-in itself."""
    with CanvasClient(base_url, lambda: secret, max_retries=1) as client:
        try:
            client.get_json("users/self")
        except (SignedOutError, UnauthorizedError):
            return False
    return True


class SignInWatcher:
    """Fed the window's current page and cookies on each tick; returns the
    credential to keep once Canvas has accepted it."""

    def __init__(self, base_url: str, verify: Callable[[str, str], bool] = verify_with_canvas) -> None:
        self.base_url = base_url
        self.host = (urlsplit(base_url).hostname or "").lower()
        self._verify = verify
        self._refused: Optional[str] = None   # don't re-ask Canvas about the same cookies

    @property
    def login_url(self) -> str:
        return self.base_url + "/login"

    def check(self, url: Optional[str], cookies: Iterable[tuple[str, str, str]]) -> Optional[str]:
        if not is_signed_in_page(url, self.host):
            return None
        jar = canvas_cookies(cookies, self.host)
        if SESSION_COOKIE not in jar:
            return None
        secret = cookie_secret_from(jar)
        if secret == self._refused:
            return None
        if self._verify(self.base_url, secret):
            return secret
        self._refused = secret
        return None
