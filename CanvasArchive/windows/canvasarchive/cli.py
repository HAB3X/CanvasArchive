"""canvasarchive — headless CLI (port of the Swift canvasarchive-cli)."""

from __future__ import annotations

import argparse
import getpass
import sys
from typing import Optional

from . import canvas_url, credentials, notify, office_pdf
from .client import CanvasClient, CanvasError, SignedOutError, cookie_secret
from .config import build_services, load_settings, open_archive
from .engine import InsufficientSpace
from .exporter import StaticSiteExporter
from .lock import SyncInProgress
from .textutil import redact


def _client() -> CanvasClient:
    try:
        base, token = credentials.load()
    except credentials.CredentialsUnavailable as e:
        print(f"error: {redact(str(e))}", file=sys.stderr)
        raise SystemExit(2)
    return CanvasClient(base, lambda: token)


def cmd_login(args: argparse.Namespace) -> int:
    try:
        base = canvas_url.parse(input("Canvas address (e.g. lms.griffith.edu.au): "))
    except canvas_url.CanvasURLProblem as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    if getattr(args, "cookies", False):
        # For a Canvas that doesn't let students make tokens: the two cookies
        # from a signed-in browser (developer tools > Storage > Cookies).
        session = getpass.getpass("canvas_session cookie value (input hidden): ").strip()
        csrf = getpass.getpass("_csrf_token cookie value (input hidden): ").strip()
        if not (session and csrf):
            print("error: both cookie values are needed", file=sys.stderr)
            return 2
        token = cookie_secret(session, csrf)
    else:
        token = getpass.getpass("Canvas access token (input hidden): ").strip()
        if not token:
            print("error: no token entered", file=sys.stderr)
            return 2
    try:
        credentials.save(base, token)
    except credentials.CredentialsUnavailable as e:
        print(f"error: {redact(str(e))}", file=sys.stderr)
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
            print(f"error: {redact(str(e))}", file=sys.stderr)
            return 1
    return 0


def cmd_studio_probe(args: argparse.Namespace) -> int:
    """Walk the Studio route for one embed and print what each video offers."""
    from .studio_client import StudioClient, StudioError
    with _client() as c, c.plain_http() as http:
        try:
            video = StudioClient(c.get_json, http, c.get_page).video(args.course, args.launch_url)
        except StudioError as e:
            print(f"ERR  {e}")
            return 1
    print(f"{video.title or '(untitled)'}")
    for src in sorted(video.sources, key=lambda s: s.height):
        print(f"    {src.height}p  {src.content_type or '?'}")
    if video.captions_error:
        print(f"    captions unavailable: {video.captions_error}")
    for cap in video.captions:
        print(f"    captions: {cap.label} ({cap.language}, {cap.format})")
    return 0


def _settings(args: argparse.Namespace):
    s = load_settings()
    if getattr(args, "archive", None):
        s.archive_dir = args.archive
    return s


def cmd_sync(args: argparse.Namespace) -> int:
    """`sync`; with --notify (the daily schedule) the result is also a system notification."""
    def report(status: int, error: Optional[str], news: Optional[str] = None) -> int:
        if error:
            print(f"error: {error}", file=sys.stderr)
        if getattr(args, "notify", False):
            if error:
                notify.send("CanvasArchive sync stopped", error)
            elif news:
                notify.send("Canvas archive updated", news)
        return status
    return _sync(args, report)


def _sync(args: argparse.Namespace, report) -> int:
    def progress(phase, course_id, done, total, detail):
        where = f" [{course_id}]" if course_id else ""
        counts = f" {done}/{total}" if total else ""
        print(f"{phase}{where}{counts} {detail}".rstrip(), file=sys.stderr)

    try:
        svc = build_services(_settings(args), progress=progress)
    except credentials.CredentialsUnavailable as e:
        return report(2, redact(str(e)))
    with svc.client:
        try:
            skip = {int(x) for x in svc.settings.excluded_courses}
            ids = args.course or [int(c["id"]) for c in svc.engine.discover_courses()
                                  if int(c["id"]) not in skip]
            plan = svc.engine.plan(ids)
            print(f"planned {len(plan.plans)} course(s), {plan.total_items} item(s): "
                  f"{plan.items('create')} new, {plan.items('updateRevision')} changed, "
                  f"{plan.items('orphan')} gone from Canvas, ~{plan.download_estimate} bytes")
            if args.dry_run:
                return 0
            summary = svc.engine.run(plan=plan)
            if svc.settings.office_pdf_copies and not summary.cancelled:
                soffice = office_pdf.find_soffice()
                if soffice:
                    office_pdf.make_copies(svc.layout.courses_root, soffice,
                                           log=lambda line: print(line, file=sys.stderr))
                else:
                    print("warning: PDF copies need LibreOffice, which isn't installed", file=sys.stderr)
            StaticSiteExporter(svc.store, svc.layout, "Canvas Archive", svc.client.base_url,
                               markdown_copies=svc.settings.markdown_copies,
                               course_groups=svc.settings.course_groups,
                               module_arrangements=svc.settings.module_arrangements).export()
        except SyncInProgress as e:
            return report(3, redact(str(e)))
        except InsufficientSpace as e:
            return report(4, str(e))
        except SignedOutError:
            return report(5, "Canvas has signed you out, so the sync stopped before saving anything "
                             "it fetched afterwards. Sign in again and sync again.")
        except CanvasError as e:
            return report(1, redact(str(e)))
        finally:
            svc.index.close()
            svc.store.close()
    for w in summary.warnings:
        print(f"warning: {w}", file=sys.stderr)
    for ch in summary.changes[:20]:
        print(f"  {'new    ' if ch.get('new') else 'updated'} {ch['kind']:<14} {ch['title']}")
    if len(summary.changes) > 20:
        print(f"  …and {len(summary.changes) - 20} more (see whats-new.html)")
    print(f"updated {summary.items_updated} of {summary.items_discovered}, "
          f"{summary.bytes_downloaded} bytes, {len(summary.failures)} failure(s)")
    for f in summary.failures[:25]:
        print(f"  failed {f['kind']} {f['key']}: {f['message']}")
    print(f"archive: {svc.layout.index_html}")
    new = sum(1 for ch in summary.changes if ch.get("new"))
    report(0, None, notify.summary(new, len(summary.changes) - new, len(summary.failures)))
    return 1 if summary.failures else 0


def cmd_export(args: argparse.Namespace) -> int:
    layout, store, index = open_archive(_settings(args))
    try:
        try:
            base, _ = credentials.load()
        except credentials.CredentialsUnavailable:
            base = ""
        n = len(StaticSiteExporter(store, layout, "Canvas Archive", base).export())
    finally:
        index.close()
        store.close()
    print(f"wrote {n} pages to {layout.root}")
    return 0


def cmd_search(args: argparse.Namespace) -> int:
    layout, store, index = open_archive(_settings(args))
    try:
        hits = index.search(" ".join(args.query), args.limit)
    finally:
        index.close()
        store.close()
    for h in hits:
        snippet = h.snippet.replace("<b>", "[").replace("</b>", "]").replace("\n", " ")
        print(f"{h.kind:12} {h.title}\n             {h.path}\n             {snippet}")
    return 0 if hits else 1


def cmd_report(args: argparse.Namespace) -> int:
    layout, store, index = open_archive(_settings(args))
    try:
        runs = store.runs(1)
        failed = store.assets(state="failed")
    finally:
        index.close()
        store.close()
    if not runs:
        print("no sync has run yet")
        return 1
    r = runs[0]
    print(f"last sync: {r['finished_at']}  {r['items_updated']} changed, "
          f"{len(r['failures'])} problem(s), {r['requests']} requests")
    for ch in r["changes"][:50]:
        print(f"  {'new    ' if ch.get('new') else 'updated'} {ch['kind']:<14} {ch['title']}")
    for a in failed[:50]:
        print(f"  FAILED {a['relative_path']}: {a.get('last_error')}")
    return 1 if failed else 0


def cmd_verify(args: argparse.Namespace) -> int:
    from .verify import verify
    layout, store, index = open_archive(_settings(args))
    try:
        res = verify(store, layout, deep=args.deep, repair=args.repair)
    finally:
        index.close()
        store.close()
    print(f"checked {res.checked} item(s): {len(res.missing)} missing, {len(res.corrupt)} damaged")
    for p in (res.missing + res.corrupt)[:50]:
        print(f"  {p}")
    if args.repair and res.repaired:
        print(f"flagged {res.repaired} for re-download; run `canvasarchive sync` to fetch them")
    elif not res.ok:
        print("run again with --repair to flag them for re-download")
    return 0 if res.ok else 1


def cmd_schedule(args: argparse.Namespace) -> int:
    from . import schedule
    plat = sys.platform
    if args.action == "remove":
        plan = schedule.plan_remove(plat, has_systemd=schedule.has_systemd())
    else:
        try:
            plan = schedule.plan_install(plat, args.at, schedule.sync_command(args.archive),
                                         has_systemd=schedule.has_systemd())
        except ValueError as e:
            print(f"error: {redact(str(e))}", file=sys.stderr)
            return 2
    for line in schedule.apply(plan, dry_run=args.dry_run):
        print(line)
    if args.action == "install":
        print(f"Scheduled: {plan.description}. It uses the token saved by `canvasarchive login`.")
    return 0


def cmd_doctor(args: argparse.Namespace) -> int:
    from . import doctor
    checks = doctor.run_checks(_settings(args))
    print(doctor.format_checks(checks))
    return 1 if any(c.status == "fail" for c in checks) else 0


def cmd_serve(args: argparse.Namespace) -> int:
    from .web import serve
    serve(args.port, not args.no_browser)
    return 0


def cmd_window_check(_: argparse.Namespace) -> int:
    """Exit 0 if the Linux window toolkit can start here. Qt aborts the whole
    process when it can't (a missing system library), so desktop.py runs this
    in a child process before opening the window."""
    from PyQt6.QtWebEngineWidgets import QWebEngineView  # noqa: F401  loads WebEngine's libraries
    from PyQt6.QtWidgets import QApplication
    QApplication([])
    return 0


def cmd_app(_: argparse.Namespace) -> int:
    from .desktop import run
    return run()


def ui_main() -> int:
    """Entry point for the windowed launcher (no console on Windows)."""
    return main(["app"])


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="canvasarchive")
    sub = ap.add_subparsers(dest="cmd", required=True)
    lp = sub.add_parser("login")
    lp.add_argument("--cookies", action="store_true",
                    help="sign in with a browser's canvas_session and _csrf_token cookies instead of a token")
    lp.set_defaults(fn=cmd_login)
    sub.add_parser("logout").set_defaults(fn=cmd_logout)
    sub.add_parser("courses").set_defaults(fn=cmd_courses)
    sy = sub.add_parser("sync", help="download / update the archive")
    sy.add_argument("--archive", help="archive folder (default from settings)")
    sy.add_argument("--course", type=int, action="append", help="course id (repeatable)")
    sy.add_argument("--dry-run", action="store_true", help="show the plan and stop")
    sy.add_argument("--notify", action="store_true", help="show the result as a system notification")
    sy.set_defaults(fn=cmd_sync)
    ex = sub.add_parser("export", help="rebuild the static site from the local store")
    ex.add_argument("--archive")
    ex.set_defaults(fn=cmd_export)
    se = sub.add_parser("search", help="full-text search the archive")
    se.add_argument("query", nargs="+")
    se.add_argument("--archive")
    se.add_argument("--limit", type=int, default=10)
    se.set_defaults(fn=cmd_search)
    rp = sub.add_parser("report", help="what changed and what failed in the last sync")
    rp.add_argument("--archive")
    rp.set_defaults(fn=cmd_report)
    vf = sub.add_parser("verify", help="check saved files are all still on disk and intact")
    vf.add_argument("--archive")
    vf.add_argument("--deep", action="store_true", help="also verify SHA-256 checksums (slower)")
    vf.add_argument("--repair", action="store_true", help="flag problems so the next sync re-fetches them")
    vf.set_defaults(fn=cmd_verify)
    sc = sub.add_parser("schedule", help="sync automatically every day")
    sc.add_argument("action", choices=["install", "remove"])
    sc.add_argument("--at", default="07:30", help="time of day, HH:MM (default 07:30)")
    sc.add_argument("--archive")
    sc.add_argument("--dry-run", action="store_true")
    sc.set_defaults(fn=cmd_schedule)
    dr = sub.add_parser("doctor", help="check your setup and say what is wrong")
    dr.add_argument("--archive")
    dr.set_defaults(fn=cmd_doctor)
    sub.add_parser("app", help="open the CanvasArchive window (what double-clicking does)").set_defaults(fn=cmd_app)
    sub.add_parser("window-check", help=argparse.SUPPRESS).set_defaults(fn=cmd_window_check)
    sv = sub.add_parser("serve", help="run the local web UI in your web browser")
    sv.add_argument("--port", type=int, default=8765)
    sv.add_argument("--no-browser", action="store_true")
    sv.set_defaults(fn=cmd_serve)
    sp = sub.add_parser("studio-probe")
    sp.add_argument("course", type=int, help="a course the video is in")
    sp.add_argument("launch_url", help="the embed's Studio launch URL (…instructuremedia.com/lti/launch?…)")
    sp.set_defaults(fn=cmd_studio_probe)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
