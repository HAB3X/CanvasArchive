"""RFC 8288 `Link` header parser — port of Networking/LinkHeaderParser.swift."""

from __future__ import annotations

from dataclasses import dataclass, field
from urllib.parse import urljoin


@dataclass
class Link:
    url: str
    parameters: dict[str, str] = field(default_factory=dict)

    @property
    def relations(self) -> list[str]:
        raw = self.parameters.get("rel")
        return [r.lower() for r in raw.split()] if raw else []


def parse_links(header: str, base: str | None = None) -> list[Link]:
    links: list[Link] = []
    n = len(header)
    i = 0

    def skip_ws() -> None:
        nonlocal i
        while i < n and header[i] in " \t\r\n":
            i += 1

    while i < n:
        skip_ws()
        if i >= n:
            break
        if header[i] != "<":
            # malformed entry: resync at the next top-level comma
            while i < n and header[i] != ",":
                i += 1
            i += 1
            continue
        i += 1
        start = i
        while i < n and header[i] != ">":
            i += 1
        uri = header[start:i].strip()
        i += 1  # '>'

        params: dict[str, str] = {}
        skip_ws()
        while i < n and header[i] == ";":
            i += 1
            skip_ws()
            ns = i
            while i < n and header[i] not in "=;,":
                i += 1
            name = header[ns:i].strip().lower()
            value = ""
            if i < n and header[i] == "=":
                i += 1
                skip_ws()
                if i < n and header[i] == '"':
                    i += 1
                    buf = []
                    while i < n and header[i] != '"':
                        if header[i] == "\\" and i + 1 < n:
                            i += 1
                        buf.append(header[i])
                        i += 1
                    i += 1  # closing quote
                    value = "".join(buf)
                else:
                    vs = i
                    while i < n and header[i] not in ";,":
                        i += 1
                    value = header[vs:i].strip()
            if name and name not in params:
                params[name] = value
            skip_ws()

        if i < n and header[i] == ",":
            i += 1
        if not uri:
            continue
        links.append(Link(urljoin(base, uri) if base else uri, params))
    return links


def parse(header: str, base: str | None = None) -> dict[str, str]:
    """rel -> URL; the first occurrence of a relation wins."""
    out: dict[str, str] = {}
    for link in parse_links(header, base):
        for rel in link.relations or [""]:
            out.setdefault(rel, link.url)
    return out


def next_url(header: str | None, base: str | None = None) -> str | None:
    return parse(header, base).get("next") if header else None
