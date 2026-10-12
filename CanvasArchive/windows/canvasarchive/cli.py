"""canvasarchive — headless CLI (port of the Swift canvasarchive-cli)."""

from __future__ import annotations

import argparse
import getpass
import sys
from urllib.parse import urlparse

from . import credentials, studio_sources
from .client import CanvasClient, CanvasError


def _client() -> CanvasClient:
    try:
        base, token = credentials.load()
    except credentials.CredentialsUnavailable as e:
        print(f"error: {e}", file=sys.stderr)
        raise SystemExit(2)
    return CanvasClient(base, lambda: token)


def cmd_login(_: argparse.Namespace) -> int:
    base = input("Canvas URL (e.g. https://lms.griffith.edu.au): ").strip()
    u = urlparse(base)
    if u.scheme != "https" or not u.hostname:
        print("error: the Canvas URL must be an https:// address", file=sys.stderr)
        return 2
    token = getpass.getpass("Canvas access token (input hidden): ").strip()
    if not token:
        print("error: no token entered", file=sys.stderr)
        return 2
    try:
        credentials.save(f"https://{u.netloc}", token)
    except credentials.CredentialsUnavailable as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    print("Saved to the OS credential store. Try: canvasarchive courses")
    return 0


def cmd_logout(_: argparse.Namespace) -> int:
    credentials.delete()
    print("Removed the stored token and URL.")
    return 0


def cmd_courses(_: argparse.Namespace) -> int:
    with _client() as c:
        try:
            for course in c.paginate("courses", {"include[]": ["term"]}):
                print(f"{course.get('id')}\t{course.get('name') or course.get('course_code') or '?'}")
        except CanvasError as e:
            print(f"error: {e}", file=sys.stderr)
            return 1
    return 0


def cmd_studio_probe(args: argparse.Namespace) -> int:
    ident = args.ident
    paths = (
        [f"media_attachments/{ident}/info", f"media_attachments/{ident}",
         f"media_attachments/{ident}/media_sources", f"files/{ident}"]
        if ident.isdigit()
        else [f"media_objects/{ident}/info", f"media_objects/{ident}?include[]=sources",
              f"media_objects/{ident}/media_sources"]
    )
    with _client() as c:
        for p in paths:
            try:
                data = c._send(c._api_url(p))
                body = data.content[:600].decode("utf-8", "replace").replace("\n", " ")  # type: ignore[union-attr]
                parsed = studio_sources.parse(data.content)  # type: ignore[union-attr]
                print(f"200  {p}\n    {body}\n    -> {len(parsed)} usable rendition(s)\n")
            except CanvasError as e:
                print(f"ERR  {p}\n    {e}\n")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="canvasarchive")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("login").set_defaults(fn=cmd_login)
    sub.add_parser("logout").set_defaults(fn=cmd_logout)
    sub.add_parser("courses").set_defaults(fn=cmd_courses)
    sp = sub.add_parser("studio-probe")
    sp.add_argument("ident", help="media uuid or numeric file id")
    sp.set_defaults(fn=cmd_studio_probe)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
