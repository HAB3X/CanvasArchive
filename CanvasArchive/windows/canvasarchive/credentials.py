"""Token storage in the OS credential store (via `keyring`).

  Windows -> Credential Manager     macOS -> Keychain
  Linux   -> Secret Service (GNOME Keyring / KWallet / KeePassXC)

On a headless Linux box with no Secret Service, `keyring` has no usable backend;
callers fall back to the CANVAS_BASE_URL / CANVAS_TOKEN environment variables.
"""

from __future__ import annotations

import os

SERVICE = "app.canvasarchive.cli"


class CredentialsUnavailable(Exception):
    pass


def _keyring():
    try:
        import keyring
        from keyring.errors import NoKeyringError  # noqa: F401
    except ImportError as e:  # pragma: no cover
        raise CredentialsUnavailable("the 'keyring' package is not installed") from e
    return keyring


def save(base_url: str, token: str) -> None:
    kr = _keyring()
    try:
        kr.set_password(SERVICE, "base-url", base_url)
        kr.set_password(SERVICE, "token", token)
    except Exception as e:
        raise CredentialsUnavailable(
            f"no usable credential store ({e}). Set CANVAS_BASE_URL and CANVAS_TOKEN instead."
        ) from e


def delete() -> None:
    kr = _keyring()
    for account in ("token", "base-url"):
        try:
            kr.delete_password(SERVICE, account)
        except Exception:
            pass


def load() -> tuple[str, str]:
    """(base_url, token); environment variables win over the credential store."""
    base = os.environ.get("CANVAS_BASE_URL")
    token = os.environ.get("CANVAS_TOKEN")
    if not (base and token):
        try:
            kr = _keyring()
            base = base or kr.get_password(SERVICE, "base-url")
            token = token or kr.get_password(SERVICE, "token")
        except Exception:
            pass
    if not base:
        raise CredentialsUnavailable("no Canvas URL: run `canvasarchive login` or set CANVAS_BASE_URL")
    if not token:
        raise CredentialsUnavailable("no token: run `canvasarchive login` or set CANVAS_TOKEN")
    return base, token
