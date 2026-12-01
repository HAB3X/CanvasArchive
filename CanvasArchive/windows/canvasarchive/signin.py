"""Signing in to Canvas in a window, the way the person signs in to it in a browser.

The window shows the school's own Canvas login (single sign-on included). Once
it lands on a signed-in Canvas page we take the cookies Canvas set, check them
with one API call, and keep them in the OS credential store. Nothing here
shows a cookie to the person or writes one anywhere else.

This module is the logic only; `desktop.py` drives a real window with it.
"""

from __future__ import annotations

import logging
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Callable, Iterable, Optional
from urllib.parse import unquote, urlsplit

import httpx

from .client import (COOKIE_PREFIX, USER_AGENT, CanvasClient, CanvasError, SignedOutError, UnauthorizedError,
                     _tls_verify, cookie_secret_from)

log = logging.getLogger("canvasarchive")

# Canvas refuses a student token that lasts longer than this.
LONG_SIGN_IN_DAYS = 120
TOKEN_PURPOSE = "CanvasArchive (offline copy of your courses)"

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


def verify_with_canvas(base_url: str, secret: str,
                       transport: Optional[httpx.BaseTransport] = None) -> bool:
    """True when Canvas accepts the sign-in; False when it refuses it.
    Network errors propagate: they say nothing about the sign-in itself."""
    with CanvasClient(base_url, lambda: secret, max_retries=1, transport=transport) as client:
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


@dataclass(frozen=True)
class LongSignIn:
    token: str
    token_id: Optional[int]
    expires_at: Optional[str]


def request_long_sign_in(base_url: str, secret: str,
                         transport: Optional[httpx.BaseTransport] = None) -> Optional[LongSignIn]:
    """Swap a browser session (good for about a day) for a 120-day access token,
    the way the student could in Canvas under Account > Settings > New Access
    Token. None means keep the session: the school may not let students make
    tokens, or Canvas won't do it for a session restored from "remember me".
    Never raises: this is an upgrade, not a requirement."""
    if not secret.startswith(COOKIE_PREFIX):
        return None
    cookie_header = secret[len(COOKIE_PREFIX):]
    cookies = dict(p.strip().partition("=")[::2] for p in cookie_header.split(";") if "=" in p)
    # The cookie is percent-encoded; Canvas checks the decoded value, as its
    # own pages send it (decodeURIComponent).
    csrf = unquote(cookies.get("_csrf_token", ""))
    if not csrf:
        return None
    expires = (datetime.now(timezone.utc) + timedelta(days=LONG_SIGN_IN_DAYS)).strftime("%Y-%m-%dT%H:%M:%SZ")
    kwargs: dict = {"transport": transport} if transport is not None else {"verify": _tls_verify()}
    try:
        with httpx.Client(timeout=30, follow_redirects=False, **kwargs) as http:
            resp = http.post(f"{base_url}/api/v1/users/self/tokens",
                             data={"token[purpose]": TOKEN_PURPOSE, "token[expires_at]": expires},
                             headers={"Cookie": cookie_header, "X-CSRF-Token": csrf,
                                      "Accept": "application/json", "User-Agent": USER_AGENT})
            body = resp.json() if resp.status_code // 100 == 2 else {}
    except (httpx.HTTPError, ValueError) as e:
        log.info("no long sign-in (%s); keeping the browser session", type(e).__name__)
        return None
    token = body.get("visible_token") if isinstance(body, dict) else None
    if not token:
        log.info("no long sign-in (HTTP %s); keeping the browser session", resp.status_code)
        return None
    try:
        accepted = verify_with_canvas(base_url, token, transport)
    except (httpx.HTTPError, CanvasError):
        accepted = False
    if not accepted:
        log.info("Canvas made a token but won't accept it; keeping the browser session")
        return None
    return LongSignIn(token, body.get("id") if isinstance(body.get("id"), int) else None, body.get("expires_at"))



def revoke_long_sign_in(base_url: str, token: str, token_id: int,
                        transport: Optional[httpx.BaseTransport] = None) -> bool:
    """Remove the app's token from the student's Canvas account (Sign out).
    False when Canvas couldn't be asked; the token then simply runs out."""
    kwargs: dict = {"transport": transport} if transport is not None else {"verify": _tls_verify()}
    try:
        with httpx.Client(timeout=30, **kwargs) as http:
            resp = http.delete(f"{base_url}/api/v1/users/self/tokens/{token_id}",
                               headers={"Authorization": f"Bearer {token}", "User-Agent": USER_AGENT})
    except httpx.HTTPError as e:
        log.info("couldn't remove the long sign-in (%s)", type(e).__name__)
        return False
    return resp.status_code // 100 == 2 or resp.status_code == 404
