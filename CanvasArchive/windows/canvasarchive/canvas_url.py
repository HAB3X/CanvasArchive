"""Turns what a student types as their Canvas address into the institution's
base URL, or says why it can't. Port of the Swift app's `CanvasInstanceURL`:
same accepted input, same messages, so both apps explain a refusal alike.
"""

from __future__ import annotations

from urllib.parse import urlsplit


class CanvasURLProblem(ValueError):
    """The text is not a usable Canvas address; str(e) says why, for a person."""


EMPTY = "Enter your Canvas address."
NOT_HTTPS = "The Canvas address must start with https://."
NOT_AN_ADDRESS = ("Enter the full address you use to open Canvas, e.g. lms.griffith.edu.au "
                  "— not just the institution's name.")


def parse(text: str) -> str:
    """`canvas.school.edu` or `https://canvas.school.edu/courses/1` -> `https://canvas.school.edu`.

    API paths are appended to the origin, so a pasted course link must not
    carry its path along."""
    trimmed = text.strip()
    if not trimmed or trimmed.lower() == "https://":
        raise CanvasURLProblem(EMPTY)
    with_scheme = trimmed if "://" in trimmed else "https://" + trimmed
    try:
        parts = urlsplit(with_scheme)
        port = parts.port
    except ValueError as e:
        raise CanvasURLProblem(NOT_AN_ADDRESS) from e
    if parts.scheme.lower() != "https":
        raise CanvasURLProblem(NOT_HTTPS)
    host = (parts.hostname or "").lower()
    if not host:
        raise CanvasURLProblem(EMPTY)
    if "." not in host or host.startswith(".") or host.endswith(".") or " " in host:
        raise CanvasURLProblem(NOT_AN_ADDRESS)
    return f"https://{host}" + (f":{port}" if port else "")
