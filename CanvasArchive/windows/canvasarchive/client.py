"""Canvas API client — port of Networking/CanvasAPIClient + RedirectStripper.

Behaviour that matters (and is tested):
  * pagination driven only by the `Link: rel="next"` header
  * Authorization / Cookie are dropped on a redirect to a non-Canvas host
    (presigned S3 / CloudFront / inst-fs hops must not receive the Canvas token)
  * 429 / rate-limit 403 / 5xx / transport errors retry with backoff
  * downloads stream to `<name>.part`, hash as they go, then atomically rename
"""

from __future__ import annotations

import hashlib
import ipaddress
import socket
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterator, Mapping
from urllib.parse import urljoin, urlparse, urlsplit

import httpx

from . import link_header
from .fsutil import replace_with_retry
from .ratelimit import RateLimiter, is_rate_limit_response, parse_retry_after

KNOWN_STORAGE_SUFFIXES = (
    "amazonaws.com",
    "cloudfront.net",
    "inscloudgate.net",
    "instructuremedia.com",
    "r2.cloudflarestorage.com",
    "cloudflarestorage.com",
    "googleapis.com",
    "blob.core.windows.net",
)
_INSTRUCTURE = ".instructure.com"
MAX_REDIRECTS = 10
USER_AGENT = "CanvasArchive/0.1 (personal offline archive of my own courses)"


def _tls_verify():
    """Verify TLS against the operating system's trust store when `truststore` is
    available (Windows/macOS/Linux), so a university or corporate proxy whose
    root certificate is installed in the OS just works. Falls back to certifi."""
    try:
        import ssl
        import truststore
        return truststore.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    except Exception:   # noqa: BLE001 - optional dependency / unsupported platform
        return True


class CanvasError(Exception):
    pass


class UnauthorizedError(CanvasError):
    """401, or a 403 that is not a rate-limit response."""


class NotFoundError(CanvasError):
    pass


class SignedOutError(CanvasError):
    """Canvas no longer accepts the stored sign-in (an expired session, a revoked
    token). Not an UnauthorizedError: callers that read "unauthorized" as "this
    area is hidden from students" must never see it, or an expired session looks
    like a course where everything was removed."""

    def __init__(self, url: str = "") -> None:
        super().__init__("Canvas has signed you out" + (f" ({url})" if url else ""))


class BlockedAddressError(CanvasError):
    """A link outside Canvas points at a private address (a home router, a
    printer, this computer). Fetching it would reach the student's own network
    from somebody else's page, so it is refused."""


def lookup_addresses(host: str) -> list[str]:
    return [info[4][0] for info in socket.getaddrinfo(host, None)]


def non_public_address(host: str, lookup: Callable[[str], list[str]] = lookup_addresses) -> str | None:
    """The first address of `host` that isn't on the public internet, if any.
    A name that doesn't resolve returns None: the request itself fails and says so."""
    try:
        addresses = lookup(host)
    except (OSError, UnicodeError):
        return None
    for raw in addresses:
        ip = ipaddress.ip_address(raw.split("%", 1)[0])   # drop an IPv6 zone index
        if not ip.is_global:
            return str(ip)
    return None


def says_signed_out(status: int, body: bytes) -> bool:
    """Canvas answers 401 both when the sign-in is no good and when an area is
    hidden from this user; only the body tells them apart."""
    if status != 401:
        return False
    text = body[:4000].decode("utf-8", "replace").lower()
    return "unauthenticated" in text or "access token" in text


class HTTPStatusError(CanvasError):
    def __init__(self, status: int, url: str) -> None:
        super().__init__(f"HTTP {status} for {url}")
        self.status, self.url = status, url


COOKIE_PREFIX = "cookies "


def cookie_secret(canvas_session: str, csrf_token: str) -> str:
    """The stored form of a browser sign-in, for institutions (Griffith) that
    don't let students make access tokens."""
    return cookie_secret_from({"canvas_session": canvas_session, "_csrf_token": csrf_token})


def cookie_secret_from(cookies: Mapping[str, str]) -> str:
    """Every cookie a Canvas sign-in left (some schools add load-balancer or
    firewall cookies Canvas also needs), in the stored form."""
    return COOKIE_PREFIX + "; ".join(f"{k}={v}" for k, v in cookies.items())


def auth_headers(secret: str) -> dict[str, str]:
    """Headers that sign a Canvas request in: a bearer token, or a browser
    session's cookies with its CSRF token echoed back, as the Swift app sends."""
    if not secret.startswith(COOKIE_PREFIX):
        return {"Authorization": f"Bearer {secret}"}
    cookies = secret[len(COOKIE_PREFIX):]
    headers = {"Cookie": cookies}
    for part in cookies.split(";"):
        name, _, value = part.strip().partition("=")
        if name == "_csrf_token" and value:
            headers["X-CSRF-Token"] = value
    return headers


def is_canvas_origin(host: str, canvas_host: str) -> bool:
    host, canvas_host = host.lower(), canvas_host.lower()
    if not canvas_host:
        return False
    if host == canvas_host:
        return True
    if host.endswith(_INSTRUCTURE) and canvas_host.endswith(_INSTRUCTURE):
        a = host[: -len(_INSTRUCTURE)].split(".")[0]
        b = canvas_host[: -len(_INSTRUCTURE)].split(".")[0]
        return a == b
    return False


def is_known_storage_host(host: str) -> bool:
    host = host.lower()
    return any(host == s or host.endswith("." + s) for s in KNOWN_STORAGE_SUFFIXES)


@dataclass
class Download:
    path: Path
    size: int
    sha256: str
    etag: str | None
    not_modified: bool = False


class CanvasClient:
    def __init__(
        self,
        base_url: str,
        token_provider: Callable[[], str],
        *,
        rate_limiter: RateLimiter | None = None,
        transport: httpx.BaseTransport | None = None,
        per_page: int = 100,
        max_retries: int = 5,
        timeout: float = 30.0,
        sleeper: Callable[[float], None] = time.sleep,
        address_lookup: Callable[[str], list[str]] | None = None,
    ) -> None:
        parsed = urlparse(base_url)
        if parsed.scheme not in ("http", "https") or not parsed.hostname:
            raise ValueError(f"not a usable Canvas URL: {base_url!r}")
        self.base_url = f"{parsed.scheme}://{parsed.netloc}"
        self.canvas_host = parsed.hostname.lower()
        self._token = token_provider
        self.limiter = rate_limiter or RateLimiter()
        self.per_page = per_page
        self.max_retries = max_retries
        self._sleep = sleeper
        self.request_count = 0
        # Set by the first answer that says the sign-in is no good; every later
        # request then fails at once instead of asking Canvas again.
        self.signed_out = False
        self._count_lock = threading.Lock()
        self._transport = transport
        # With a stand-in transport (tests) there is no real network to protect
        # unless a test passes its own lookup.
        self._address_lookup = address_lookup or (None if transport is not None else lookup_addresses)
        kwargs: dict = {} if transport is not None else {"verify": _tls_verify()}
        self._http = httpx.Client(transport=transport, timeout=timeout, follow_redirects=False,
                                  **kwargs)

    def plain_http(self, timeout: float = 120.0) -> httpx.Client:
        """A client that sends no Canvas credential and follows redirects, on the
        same transport and TLS trust as this one (Canvas Studio, signed CDN URLs)."""
        kwargs: dict = {} if self._transport is not None else {"verify": _tls_verify()}
        return httpx.Client(transport=self._transport, timeout=timeout, follow_redirects=True,
                            headers={"User-Agent": USER_AGENT}, **kwargs)

    # -- lifecycle ---------------------------------------------------------
    def close(self) -> None:
        self._http.close()

    def __enter__(self) -> "CanvasClient":
        return self

    def __exit__(self, *exc: object) -> None:
        self.close()

    # -- core request ------------------------------------------------------
    def _api_url(self, path_or_url: str) -> str:
        if path_or_url.startswith(("http://", "https://")):
            return path_or_url
        path = path_or_url.lstrip("/")
        if not path.startswith("api/"):
            path = "api/v1/" + path
        return urljoin(self.base_url + "/", path)

    def _send(
        self,
        url: str,
        *,
        params: Mapping[str, Any] | None = None,
        headers: Mapping[str, str] | None = None,
        stream_to: Path | None = None,
    ) -> httpx.Response | Download:
        """GET with manual redirects (so credentials can be stripped) + retries."""
        attempt = 0
        while True:
            if self.signed_out:
                raise SignedOutError(url)
            attempt += 1
            self.limiter.will_send()
            try:
                result = self._follow(url, params, dict(headers or {}), stream_to)
            except httpx.TransportError:
                if attempt > self.max_retries:
                    raise
                self.limiter.register_retryable_failure(attempt)
                continue

            status, resp_headers, body = result["status"], result["headers"], result["body"]
            self.limiter.observe(status, resp_headers, body)

            if status == 429 or is_rate_limit_response(status, resp_headers, body):
                if attempt > self.max_retries:
                    raise HTTPStatusError(status, url)
                continue  # limiter armed a penalty; will_send() serves it
            if status >= 500:
                if attempt > self.max_retries:
                    raise HTTPStatusError(status, url)
                ra = resp_headers.get("retry-after")
                self.limiter.register_retryable_failure(
                    attempt, parse_retry_after(ra) if ra else None
                )
                continue
            if says_signed_out(status, body or b""):
                self.signed_out = True
                raise SignedOutError(url)
            if status == 401 or status == 403:
                raise UnauthorizedError(f"HTTP {status} for {url}")
            if status == 404:
                raise NotFoundError(url)
            if status == 304 and stream_to is not None:
                return result["download"]
            if not 200 <= status < 300:
                raise HTTPStatusError(status, url)
            if (stream_to is None and urlsplit(url).path.startswith("/api/")
                    and "text/html" in resp_headers.get("content-type", "")):
                # A login page where JSON was asked for: the session has expired.
                self.signed_out = True
                raise SignedOutError(url)
            return result["download"] if stream_to is not None else result["response"]

    def _follow(self, url, params, headers, stream_to) -> dict:
        current = url
        send_auth = True
        for _ in range(MAX_REDIRECTS + 1):
            host = (urlparse(current).hostname or "").lower()
            if not is_canvas_origin(host, self.canvas_host):
                send_auth = False
                # Every hop, so a public link can't redirect into the home network.
                # Canvas itself is exempt: campus DNS may give it a private address.
                if not is_known_storage_host(host) and self._address_lookup is not None:
                    private = non_public_address(host, self._address_lookup)
                    if private:
                        raise BlockedAddressError(
                            f"not saved: {host} is on a private network ({private}), not the internet")
            # JSON negotiation only for API calls; a file download must not ask
            # Canvas for JSON (it may answer with metadata instead of the bytes).
            is_api = urlsplit(current).path.startswith("/api/") and stream_to is None
            accept = "application/json+canvas-string-ids, application/json" if is_api else "*/*"
            h = {"Accept": accept, "User-Agent": USER_AGENT, **headers}
            with self._count_lock:
                self.request_count += 1
            if send_auth:
                h.update(auth_headers(self._token()))
            # Never pass a Cookie header to an off-origin hop.
            req_params = params if current == url else None
            if stream_to is None:
                resp = self._http.get(current, params=req_params, headers=h)
                if resp.is_redirect and "location" in resp.headers:
                    current = urljoin(current, resp.headers["location"])
                    continue
                return {
                    "status": resp.status_code,
                    "headers": {k.lower(): v for k, v in resp.headers.items()},
                    "body": resp.content,
                    "response": resp,
                }
            with self._http.stream("GET", current, params=req_params, headers=h) as resp:
                if resp.is_redirect and "location" in resp.headers:
                    current = urljoin(current, resp.headers["location"])
                    continue
                hdrs = {k.lower(): v for k, v in resp.headers.items()}
                if resp.status_code == 304:
                    return {"status": 304, "headers": hdrs, "body": b"", "download": None}
                if not 200 <= resp.status_code < 300:
                    return {"status": resp.status_code, "headers": hdrs, "body": resp.read(),
                            "download": None}
                return {
                    "status": resp.status_code,
                    "headers": hdrs,
                    "body": b"",
                    "download": self._write(resp, stream_to, hdrs),
                }
        raise HTTPStatusError(310, url)  # too many redirects

    @staticmethod
    def _write(resp: httpx.Response, dest: Path, hdrs: Mapping[str, str]) -> Download:
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_name(dest.name + ".part")
        digest = hashlib.sha256()
        size = 0
        with open(tmp, "wb") as fh:
            for chunk in resp.iter_bytes(1 << 16):
                fh.write(chunk)
                digest.update(chunk)
                size += len(chunk)
        replace_with_retry(tmp, dest)
        return Download(dest, size, digest.hexdigest(), hdrs.get("etag"))

    # -- public API --------------------------------------------------------
    def get_json(self, path: str, params: Mapping[str, Any] | None = None) -> Any:
        resp = self._send(self._api_url(path), params=params)
        return resp.json()  # type: ignore[union-attr]

    def get_page(self, path: str, params: Mapping[str, Any] | None = None) -> str:
        """A signed-in Canvas web page (not the API), e.g. a tool's launch page."""
        resp = self._send(f"{self.base_url}/{path.lstrip('/')}", params=params)
        return resp.text  # type: ignore[union-attr]

    def paginate(self, path: str, params: Mapping[str, Any] | None = None) -> Iterator[Any]:
        """Yield every item of a list endpoint, following `rel="next"`."""
        merged = {"per_page": self.per_page, **(params or {})}
        url: str | None = self._api_url(path)
        first = True
        while url:
            resp = self._send(url, params=merged if first else None)
            first = False
            data = resp.json()  # type: ignore[union-attr]
            if isinstance(data, list):
                yield from data
            else:
                yield data
            url = link_header.next_url(resp.headers.get("link"), base=url)  # type: ignore[union-attr]

    def get_bytes(self, url: str) -> tuple[bytes, dict[str, str]]:
        """GET any absolute URL. The token is only sent to the Canvas origin, so
        a non-Canvas asset host (S3 / CloudFront / inst-fs) gets no Authorization."""
        resp = self._send(self._api_url(url))
        return resp.content, {k.lower(): v for k, v in resp.headers.items()}  # type: ignore[union-attr]

    def download(self, url: str, dest: Path) -> Download:
        out = self._send(self._api_url(url), stream_to=dest)
        assert isinstance(out, Download)
        return out
