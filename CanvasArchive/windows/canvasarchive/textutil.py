"""Small text helpers used by the sync engine."""

from __future__ import annotations

import re
from typing import Optional
from datetime import datetime, timezone

from . import html_scan as hs

_FLAGS = re.IGNORECASE


def plain_text(html: str) -> str:
    """HTML -> plain text for the search index (port of HTMLStripper)."""
    s = re.sub(r"<script[\s\S]*?</script>", "", html, flags=_FLAGS)
    s = re.sub(r"<style[\s\S]*?</style>", "", s, flags=_FLAGS)
    s = re.sub(r"<br\s*/?>", "\n", s, flags=_FLAGS)
    s = re.sub(r"</(p|div|li|h[1-6]|tr)>", "\n", s, flags=_FLAGS)
    s = re.sub(r"<[^>]+>", " ", s)
    s = hs.decode_entities(s).replace(" ", " ")
    s = re.sub(r"[ \t]{2,}", " ", s)
    s = re.sub(r" ?\n ?", "\n", s)
    s = re.sub(r"\n{3,}", "\n\n", s)
    return s.strip()


def parse_iso(s: Optional[str]) -> Optional[datetime]:
    """Canvas ISO-8601 (`2026-08-01T02:03:04Z`, with or without fractions)."""
    if not s:
        return None
    try:
        d = datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None
    return d if d.tzinfo else d.replace(tzinfo=timezone.utc)


def iso(d: Optional[datetime]) -> Optional[str]:
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if d else None


def redact(message: str) -> str:
    """Never let a token or signed-URL secret reach a log or the database."""
    message = re.sub(r"(?i)(bearer\s+)[A-Za-z0-9._~+/=-]+", r"\1[redacted]", message)
    message = re.sub(r"(?i)((?:verifier|access_token|token|canvas_session|X-Amz-Signature|signature)=)[^&\s\"']+",
                     r"\1[redacted]", message)
    return message
