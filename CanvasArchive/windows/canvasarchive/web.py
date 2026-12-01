"""Local web UI — the cross-platform replacement for the SwiftUI app.

Shown in the app's own window (desktop.py) or, without one, in the web
browser. A first launch walks through setup: Canvas address, signing in,
where to keep the archive, which courses. Serves on 127.0.0.1 only. Mutating requests need the per-launch token embedded
in the page (CSRF) and a loopback Host header (DNS-rebinding guard). The Canvas
token never leaves the OS credential store: the page can save one but cannot
read it back.
"""

from __future__ import annotations

import html as _html
import json
import mimetypes
import os
import secrets
import sys
import tempfile
import threading
import traceback
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable, Optional, Protocol
from urllib.parse import parse_qs, unquote, urlsplit

from . import canvas_url, credentials, office_pdf, schedule
from .client import CanvasClient, SignedOutError, UnauthorizedError, cookie_secret, cookie_secret_from
from .cookies_txt import cookies_for
from .config import Services, Settings, build_services, load_settings, open_archive, save_settings
from .engine import Cancellation
from .pace import PaceMeter
from .exporter import StaticSiteExporter
from .signin import LongSignIn, SignInWatcher, request_long_sign_in, revoke_long_sign_in, verify_with_canvas
from .textutil import iso, redact

_STATIC = Path(__file__).resolve().parent / "static"
# The app page and its own assets; everything else under static/ belongs to the exported site.
_APP_ASSETS = {"style.css": "text/css; charset=utf-8", "app.js": "text/javascript; charset=utf-8"}


def sanitize_language(value) -> str:
    """A whisper.cpp language code ("en", "zh"), or "en"."""
    code = "".join(c for c in str(value).lower() if c.isalpha())[:8]
    return code or "en"


def review_of(plan) -> dict:
    """What a sync would do, per course, for the review step."""
    from . import syncdiff
    courses = [{"name": p.name, "new": p.count(syncdiff.CREATE),
                "updated": p.count(syncdiff.UPDATE_REVISION) + p.count(syncdiff.RETRY_FAILED),
                "gone": p.count(syncdiff.ORPHAN), "bytes": p.download_estimate}
               for p in plan.plans]
    return {"courses": courses, "new": sum(c["new"] for c in courses),
            "updated": sum(c["updated"] for c in courses), "bytes": plan.download_estimate}


class JobState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.running = False
        self.done = 0
        self.total = 0
        self.message = ""
        self.log: list[str] = []
        self.cancel: Optional[Cancellation] = None
        self.pace = PaceMeter()
        # The plan waiting for the student's go-ahead (a review), and the go-ahead.
        self.review: Optional[dict] = None
        self.course_ids: list[int] = []   # what the running sync covers, for Pause
        self.go = threading.Event()

    def snapshot(self) -> dict:
        with self.lock:
            return {"running": self.running, "done": self.done, "total": self.total,
                    "message": self.message, "log": self.log[-60:],
                    "left": self.pace.label() if self.running and not self.review else "",
                    "review": self.review}


# report(state, message, secret): state is "waiting", "done" or "failed";
# secret is the credential to keep, given once with "done".
SignInReport = Callable[[str, str, Optional[str]], None]


class Windows(Protocol):
    """What the app's own window offers the page. Absent in a plain browser,
    which can neither open a sign-in window nor show a folder picker."""

    def open_sign_in(self, watcher: SignInWatcher, report: SignInReport) -> None: ...

    def choose_folder(self, start: str) -> Optional[str]: ...


SIGNED_OUT_MESSAGE = "Canvas has signed you out, so the sync stopped. Sign in again to carry on."


class App:
    """Everything the HTTP handler needs; separated so it can be tested directly."""

    def __init__(self, settings: Optional[Settings] = None,
                 services_factory: Optional[Callable[..., Services]] = None,
                 client_factory: Optional[Callable[[str, str], Any]] = None,
                 windows: Optional[Windows] = None,
                 verify: Callable[[str, str], bool] = verify_with_canvas,
                 long_sign_in: Optional[Callable[[str, str], Optional[LongSignIn]]] = None,
                 revoke: Optional[Callable[[str, str, int], bool]] = None,
                 on_quit: Optional[Callable[[], None]] = None) -> None:
        self.settings = settings or load_settings()
        self.csrf = secrets.token_urlsafe(24)
        self.job = JobState()
        self.windows = windows
        self._factory = services_factory or build_services
        self._client_factory = client_factory or (lambda b, t: CanvasClient(b, lambda: t))
        self._verify = verify
        self._long_sign_in = long_sign_in or request_long_sign_in
        self._revoke = revoke or revoke_long_sign_in
        self._on_quit = on_quit
        self._signin_lock = threading.Lock()
        self._signin = {"state": "idle", "message": ""}
        self._signed_out = False   # Canvas refused the stored sign-in during a sync

    # --------------------------------------------------------------- state
    def _archive_exists(self) -> bool:
        """Looking must not create anything: the archive appears on first sync."""
        return (Path(self.settings.archive_dir).expanduser() / "archive.sqlite").is_file()

    def state(self) -> dict:
        try:
            base, _ = credentials.load()
            connected = True
        except credentials.CredentialsUnavailable:
            base, connected = "", False
        courses: list[dict] = []
        if self._archive_exists():
            layout, store, index = open_archive(self.settings)
            try:
                courses = store.courses()
                news = store.new_counts(self.settings.course_viewed)
                for c in courses:
                    c.pop("content_hash", None)
                    c["new_count"] = news.get(int(c["canvas_id"]), 0)
            finally:
                index.close()
                store.close()
        with self._signin_lock:
            signin, signed_out = dict(self._signin), self._signed_out
        return {"archive_dir": str(Path(self.settings.archive_dir).expanduser()),
                "base_url": base, "connected": connected, "courses": courses,
                "setup_done": self.settings.setup_done or self._archive_exists(),
                "window": self.windows is not None, "can_quit": self._on_quit is not None,
                "signin": signin, "signed_out": signed_out,
                "settings": self.settings.__dict__, "job": self.job.snapshot()}

    # --------------------------------------------------------------- help
    def guide_page(self) -> str:
        from .mdlite import render
        here = Path(__file__).resolve().parent
        for cand in (here / "static" / "GUIDE.md", here.parent / "docs" / "GUIDE.md"):
            if cand.is_file():
                body = render(cand.read_text(encoding="utf-8"))
                break
        else:
            body = "<p>The guide is not included in this build.</p>"
        return ('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">'
                '<meta name="viewport" content="width=device-width, initial-scale=1">'
                '<meta name="color-scheme" content="light dark"><title>CanvasArchive guide</title>'
                '<link rel="stylesheet" href="/_static/style.css"></head><body>'
                '<main class="content"><p><a href="/">← Back</a></p>' + body + "</main></body></html>")

    # --------------------------------------------------------------- actions
    def login(self, url: str, token: str = "", canvas_session: str = "", csrf_token: str = "",
              cookies_txt: str = "") -> dict:
        """Sign in by hand: an access token, two cookies copied from a browser,
        or a browser's cookies.txt export."""
        try:
            base = canvas_url.parse(url)
        except canvas_url.CanvasURLProblem as e:
            return {"error": str(e)}
        if cookies_txt.strip():
            host = urlsplit(base).hostname or ""
            found = cookies_for(cookies_txt, host)
            if "canvas_session" not in found:
                return {"error": f"That file has no canvas_session cookie for {host}. Sign in to Canvas "
                                 "in your browser, then export the cookies again."}
            secret = cookie_secret_from(found)
        elif canvas_session.strip() or csrf_token.strip():
            if not (canvas_session.strip() and csrf_token.strip()):
                return {"error": "Copy both cookies: canvas_session and _csrf_token."}
            secret = cookie_secret(canvas_session.strip(), csrf_token.strip())
        elif token.strip():
            secret = token.strip()
        else:
            return {"error": "Enter your access token, or both cookies."}
        try:
            accepted = self._verify(base, secret)
        except Exception as e:   # noqa: BLE001  network/TLS trouble: say so, keep nothing
            return {"error": f"Couldn't reach Canvas to check that: {redact(str(e))}"}
        if not accepted:
            return {"error": "Canvas didn't accept that. Check you copied the whole value, "
                             "and that you're signed in to Canvas in your browser."}
        return self._keep_sign_in(base, secret)

    def _keep_sign_in(self, base: str, secret: str) -> dict:
        """Keep a sign-in Canvas accepted. A browser session lasts about a day,
        so it is swapped for a 120-day token when Canvas allows it."""
        upgrade = self._long_sign_in(base, secret)
        try:
            credentials.save(base, upgrade.token if upgrade else secret)
        except credentials.CredentialsUnavailable as e:
            return {"error": str(e)}
        self.settings.long_sign_in_id = upgrade.token_id if upgrade else None
        self.settings.long_sign_in_expires = (upgrade.expires_at or "") if upgrade else ""
        save_settings(self.settings)
        with self._signin_lock:
            self._signed_out = False
        return {"ok": True, "until": self.settings.long_sign_in_expires}

    def start_sign_in(self, url: str) -> dict:
        """Open the sign-in window; its progress shows in `state()["signin"]`."""
        try:
            base = canvas_url.parse(url)
        except canvas_url.CanvasURLProblem as e:
            return {"error": str(e)}
        if self.windows is None:
            return {"error": "Signing in through a window needs the CanvasArchive app window. "
                             "Use one of the other ways to sign in below."}
        with self._signin_lock:
            if self._signin["state"] == "waiting":
                return {"ok": True}
            self._signin = {"state": "waiting",
                            "message": "Sign in to Canvas in the window that opened."}
        self.windows.open_sign_in(SignInWatcher(base, verify=self._verify),
                                  lambda state, message, secret=None: self._sign_in_report(base, state, message, secret))
        return {"ok": True}

    def _sign_in_report(self, base: str, state: str, message: str, secret: Optional[str]) -> None:
        if secret:
            kept = self._keep_sign_in(base, secret)
            if not kept.get("ok"):
                state, message = "failed", kept["error"]
            elif kept["until"]:
                state, message = "done", (f"You're signed in until {kept['until'][:10]}. CanvasArchive is listed "
                                          "in Canvas under Account > Settings > Approved Integrations.")
            else:
                state, message = "done", "You're signed in."
        with self._signin_lock:
            self._signin = {"state": state, "message": message}

    def choose_folder(self) -> dict:
        if self.windows is None:
            return {"error": "Type the folder's full path instead."}
        chosen = self.windows.choose_folder(str(Path(self.settings.archive_dir).expanduser()))
        if not chosen:
            return {"cancelled": True}
        return {"path": str(archive_folder_for(Path(chosen)))}

    def finish_setup(self, archive_dir: str) -> dict:
        raw = archive_dir.strip()
        if not raw:
            return {"error": "Choose a folder for your archive."}
        folder = Path(raw).expanduser()
        if not folder.is_absolute():
            return {"error": "Use the folder's full path, for example "
                             + str(Path.home() / "Documents" / "CanvasArchive")}
        problem = writable_folder_problem(folder)
        if problem:
            return {"error": problem}
        self.settings.archive_dir = str(folder)
        self.settings.setup_done = True
        save_settings(self.settings)
        return {"ok": True}

    def quit(self) -> dict:
        if self._on_quit is None:
            return {"error": "Close the CanvasArchive window to quit."}
        threading.Thread(target=self._on_quit, daemon=True).start()
        return {"ok": True}

    def logout(self) -> dict:
        if self.settings.long_sign_in_id is not None:
            try:
                base, token = credentials.load()
                self._revoke(base, token, self.settings.long_sign_in_id)
            except credentials.CredentialsUnavailable:
                pass   # nothing stored any more: nothing to remove from Canvas
        credentials.delete()
        self.settings.long_sign_in_id, self.settings.long_sign_in_expires = None, ""
        save_settings(self.settings)
        return {"ok": True}

    def list_courses(self) -> dict:
        """Courses Canvas offers this account, with whether 'sync all' includes them.
        Talks to Canvas only; creates nothing on disk."""
        try:
            base, token = credentials.load()
        except credentials.CredentialsUnavailable as e:
            return {"error": str(e)}
        try:
            with self._client_factory(base, token) as c:
                raw = list(c.paginate("courses", {"include[]": ["term"],
                                                  "state[]": ["available", "completed"]}))
        except Exception as e:   # noqa: BLE001
            return {"error": redact(str(e))}
        excluded = {int(x) for x in self.settings.excluded_courses}
        out = []
        for c in raw:
            try:
                cid = int(c.get("id"))
            except (TypeError, ValueError):
                continue
            out.append({"id": cid, "name": c.get("name") or c.get("course_code") or str(cid),
                        "code": c.get("course_code"), "term": (c.get("term") or {}).get("name"),
                        "included": cid not in excluded})
        return {"courses": out}

    def update_settings(self, data: dict) -> dict:
        if isinstance(data.get("excluded_courses"), list):
            ids = []
            for x in data["excluded_courses"]:
                try:
                    ids.append(int(x))
                except (TypeError, ValueError):
                    pass
            self.settings.excluded_courses = sorted(set(ids))
        return self._update_settings(data)

    def _update_settings(self, data: dict) -> dict:
        if "download_youtube" in data:
            self.settings.download_youtube = bool(data["download_youtube"])
        if "lecture_audio" in data:
            self.settings.lecture_audio = bool(data["lecture_audio"])
        if isinstance(data.get("course_groups"), dict):
            self.settings.course_groups = {str(int(k)): str(v).strip()[:60]
                                           for k, v in data["course_groups"].items()
                                           if str(k).isdigit() and str(v).strip()}
        if "transcribe_lectures" in data:
            self.settings.transcribe_lectures = bool(data["transcribe_lectures"])
        for key in ("whisper_path", "whisper_model"):
            if key in data:
                setattr(self.settings, key, str(data[key]).strip()[:1024])
        if "whisper_language" in data:
            self.settings.whisper_language = sanitize_language(data["whisper_language"])
        if "office_pdf_copies" in data:
            self.settings.office_pdf_copies = bool(data["office_pdf_copies"])
        if "markdown_copies" in data:
            self.settings.markdown_copies = bool(data["markdown_copies"])
        if "max_file_mb" in data:
            try:
                self.settings.max_file_mb = max(0, min(100_000, int(data["max_file_mb"] or 0)))
            except (TypeError, ValueError):
                pass
        if data.get("studio") in ("downloadWhenPermitted", "embedOnly"):
            self.settings.studio = data["studio"]
        if data.get("images") in ("localizeAll", "localizeCanvasAndKnownCDNs", "keepRemote"):
            self.settings.images = data["images"]
        if "ytdlp_path" in data:
            self.settings.ytdlp_path = str(data["ytdlp_path"])[:1024]
        if "max_video_height" in data:
            try:
                self.settings.max_video_height = max(144, min(4320, int(data["max_video_height"])))
            except (TypeError, ValueError):
                pass
        changed = "daily_sync_at" in data and str(data["daily_sync_at"] or "").strip() != self.settings.daily_sync_at
        problem = self._update_daily_sync(data) if changed else None
        save_settings(self.settings)
        return {"error": problem} if problem else {"ok": True}

    def _update_daily_sync(self, data: dict) -> Optional[str]:
        """Install, move or remove the system's daily sync. Returns why it failed."""
        at = str(data.get("daily_sync_at") or "").strip()
        try:
            if at:
                plan = schedule.plan_install(sys.platform, at,
                                             schedule.sync_command(self.settings.archive_dir or None, notify=True),
                                             has_systemd=schedule.has_systemd())
            else:
                plan = schedule.plan_remove(sys.platform, has_systemd=schedule.has_systemd())
            schedule.apply(plan)
        except (ValueError, OSError) as e:
            return f"The daily sync couldn't be set up: {e}"
        self.settings.daily_sync_at = at
        return None

    def mark_viewed(self, course_id) -> dict:
        """The student opened this course: its "new" badge starts again from now."""
        try:
            cid = int(course_id)
        except (TypeError, ValueError):
            return {"error": "No such course."}
        self.settings.course_viewed[str(cid)] = iso(datetime.now(timezone.utc))
        save_settings(self.settings)
        return {"ok": True}

    def start_sync(self, course_ids: Optional[list[int]], wait: bool = False, review: bool = False) -> dict:
        """With `review`, the sync stops after planning and shows what it would
        save until the student presses Start (`confirm`) or Cancel."""
        with self.job.lock:
            if self.job.running:
                return {"error": "A sync is already running."}
            self.job.running = True
            self.job.done = self.job.total = 0
            self.job.pace = PaceMeter()
            self.job.message = "Starting…"
            self.job.log = []
            self.job.cancel = Cancellation()
            self.job.review = None
            self.job.go = threading.Event()
            if not review:
                self.job.go.set()
        t = threading.Thread(target=self._sync_thread, args=(course_ids,), daemon=True)
        t.start()
        if wait:
            t.join()
        return {"ok": True}

    def _log(self, line: str) -> None:
        with self.job.lock:
            self.job.log.append(f"{datetime.now().strftime('%H:%M:%S')}  {redact(line)}")

    def _progress(self, phase: str, course_id, done: int, total: int, detail: str) -> None:
        with self.job.lock:
            if total:
                self.job.done, self.job.total = done, total
                self.job.pace.record(done, total)
            self.job.message = f"{phase}: {detail}" if detail else phase
        if detail:
            self._log(f"{phase} {detail}")

    def _sync_thread(self, course_ids: Optional[list[int]]) -> None:
        svc: Optional[Services] = None
        try:
            svc = self._factory(self.settings, progress=self._progress)
            svc.client.get_json("users/self")   # an expired sign-in stops here, before any change
            ids = course_ids
            if not ids:
                skip = {int(x) for x in self.settings.excluded_courses}
                ids = [int(c["id"]) for c in svc.engine.discover_courses() if int(c["id"]) not in skip]
            with self.job.lock:
                self.job.course_ids = list(ids)
            self._log(f"planning {len(ids)} course(s)")
            plan = svc.engine.plan(ids)
            size = plan.download_estimate
            self._log(f"about {_megabytes(size)} to download" if size else "nothing new to download")
            if not self._approved(plan):
                with self.job.lock:
                    self.job.message = "Cancelled before anything was saved."
                return
            with self.job.lock:
                self.job.total = max(1, plan.total_items)
                if size:
                    self.job.message = f"Downloading about {_megabytes(size)}…"
            summary = svc.engine.run(plan=plan, cancel=self.job.cancel)
            self._log(f"done: {summary.items_updated} updated, {summary.bytes_downloaded} bytes, "
                      f"{len(summary.failures)} failure(s)")
            for f in summary.failures[:25]:
                self._log(f"failed {f['kind']} {f['key']}: {f['message']}")
            if svc.settings.office_pdf_copies and not summary.cancelled:
                self._make_office_pdfs(svc.layout)
            StaticSiteExporter(svc.store, svc.layout, "Canvas Archive", svc.client.base_url,
                               markdown_copies=svc.settings.markdown_copies,
                               course_groups=svc.settings.course_groups,
                               module_arrangements=svc.settings.module_arrangements).export()
            with self.job.lock:
                self.job.message = ("Cancelled." if summary.cancelled else
                                    f"Finished — {summary.items_updated} updated, "
                                    f"{len(summary.failures)} failure(s).")
        except (SignedOutError, UnauthorizedError):
            self._log("error: Canvas refused the stored sign-in")
            with self._signin_lock:
                self._signed_out = True
            with self.job.lock:
                self.job.message = SIGNED_OUT_MESSAGE
        except Exception as e:   # noqa: BLE001
            self._log("error: " + str(e))
            with self.job.lock:
                self.job.message = f"Sync failed: {redact(str(e))}"
            traceback.print_exc()
        finally:
            if svc:
                svc.close()
            with self.job.lock:
                self.job.running = False

    def _make_office_pdfs(self, layout) -> None:
        soffice = office_pdf.find_soffice()
        if soffice is None:
            self._log("PDF copies of slides and Word files need LibreOffice (libreoffice.org), which isn't installed")
            return
        with self.job.lock:
            self.job.message = "Making PDF copies of slides and Word files…"
        made = office_pdf.make_copies(layout.courses_root, soffice, log=self._log)
        if made:
            self._log(f"made {made} PDF cop{'y' if made == 1 else 'ies'} of slides and Word files")

    def _approved(self, plan) -> bool:
        """Show the plan and wait for Start, unless no review was asked for."""
        if self.job.go.is_set():
            return True
        with self.job.lock:
            self.job.review = review_of(plan)
            self.job.message = "Check what will be saved, then press Start."
        try:
            while not self.job.go.wait(0.5):
                if self.job.cancel and self.job.cancel.is_cancelled:
                    return False
            return not (self.job.cancel and self.job.cancel.is_cancelled)
        finally:
            with self.job.lock:
                self.job.review = None

    def confirm(self) -> dict:
        if not self.job.review:
            return {"error": "No sync is waiting to start."}
        self.job.go.set()
        return {"ok": True}

    def cancel(self) -> dict:
        if self.job.cancel:
            self.job.cancel.cancel()
        return {"ok": True}

    # Saved sync setups: the courses left out of "Sync all" plus the video and
    # file settings, under a name to switch between. The Mac app has the same.
    SETUP_FIELDS = ("excluded_courses", "download_youtube", "studio", "images", "max_video_height",
                    "lecture_audio", "max_file_mb", "markdown_copies")

    def setups(self, data: dict) -> dict:
        action, name = data.get("action"), str(data.get("name") or "").strip()[:60]
        saved = self.settings.sync_setups
        if action == "save":
            if not name:
                return {"error": "Give the setup a name."}
            for old in [k for k in saved if k.lower() == name.lower()]:
                del saved[old]
            saved[name] = {k: getattr(self.settings, k) for k in self.SETUP_FIELDS}
        elif action == "use":
            if name not in saved:
                return {"error": "No setup has that name."}
            for k, v in saved[name].items():
                if k in self.SETUP_FIELDS:
                    setattr(self.settings, k, v)
        elif action == "delete":
            saved.pop(name, None)
        else:
            return {"error": "Unknown action."}
        save_settings(self.settings)
        return {"ok": True, "setups": sorted(saved, key=str.lower)}

    def pause(self) -> dict:
        """Stop after the current request and remember the courses, for Resume.
        Nothing saved is lost: a sync only redoes what's new, and a half-saved
        lecture video carries on from where it stopped."""
        with self.job.lock:
            if not self.job.running:
                return {"error": "Nothing is syncing."}
            ids = list(self.job.course_ids)
        kept = [int(i) for i in self.settings.paused_courses]
        self.settings.paused_courses = kept + [i for i in ids if i not in kept]
        save_settings(self.settings)
        self.cancel()
        return {"ok": True}

    def resume(self) -> dict:
        ids = [int(i) for i in self.settings.paused_courses]
        if not ids:
            return {"error": "Nothing is paused."}
        started = self.start_sync(ids)
        if "error" not in started:
            self.settings.paused_courses = []
            save_settings(self.settings)
        return started

    def modules(self, course_id) -> dict:
        """A course's modules in the student's order, with Canvas's name and theirs."""
        if not self._archive_exists():
            return {"modules": []}
        from .exporter import arrange_modules
        mine = self.settings.module_arrangements.get(str(course_id)) or {}
        layout, store, index = open_archive(self.settings)
        try:
            mods = store.records(int(course_id), "module", include_orphans=False)
        finally:
            index.close()
            store.close()
        names = mine.get("names") or {}
        return {"modules": [{"key": m["key"], "title": m["title"], "name": names.get(m["key"], "")}
                            for m in arrange_modules(mods, mine.get("order") or [])]}

    def arrange_modules(self, data: dict) -> dict:
        """Keep the student's module order and names, then rewrite the pages."""
        try:
            cid = str(int(data.get("course_id")))
        except (TypeError, ValueError):
            return {"error": "No such course."}
        order = [str(k) for k in data.get("order") or []]
        names = {str(k): str(v).strip()[:120] for k, v in (data.get("names") or {}).items() if str(v).strip()}
        if order or names:
            self.settings.module_arrangements[cid] = {"order": order, "names": names}
        else:
            self.settings.module_arrangements.pop(cid, None)
        save_settings(self.settings)
        return self.export()

    def export(self) -> dict:
        if not self._archive_exists():
            return {"error": "Nothing to export yet — run a sync first."}
        layout, store, index = open_archive(self.settings)
        try:
            try:
                base, _ = credentials.load()
            except credentials.CredentialsUnavailable:
                base = ""
            n = len(StaticSiteExporter(store, layout, "Canvas Archive", base,
                                       markdown_copies=self.settings.markdown_copies,
                                       course_groups=self.settings.course_groups,
                                       module_arrangements=self.settings.module_arrangements).export())
            return {"message": f"Wrote {n} pages."}
        finally:
            index.close()
            store.close()

    def search(self, q: str) -> dict:
        if not self._archive_exists():
            return {"hits": []}
        layout, store, index = open_archive(self.settings)
        try:
            hits = []
            for h in index.search(q, 30, mark=("\x01", "\x02")):
                d = dict(h.__dict__)
                # indexed text is untrusted (instructors/students wrote it): escape
                # everything, then re-introduce only our own <b> markers
                d["snippet"] = (_html.escape(h.snippet).replace("\x01", "<b>").replace("\x02", "</b>"))
                hits.append(d)
            return {"hits": hits}
        finally:
            index.close()
            store.close()


def _megabytes(n: int) -> str:
    return f"{n / 1e9:.1f} GB" if n >= 1e9 else f"{max(1, round(n / 1e6))} MB"


def archive_folder_for(chosen: Path) -> Path:
    """The archive gets a folder of its own: picking Documents must not spill
    course folders among the person's files. An empty folder or an existing
    archive is used as it is."""
    if (chosen / "archive.sqlite").is_file() or not chosen.exists():
        return chosen
    if not any(chosen.iterdir()):
        return chosen
    return chosen / "CanvasArchive"


def writable_folder_problem(folder: Path) -> Optional[str]:
    """None when the archive can be written in `folder` (made if missing), else why not."""
    if folder.exists() and not folder.is_dir():
        return f"{folder} is a file, not a folder. Choose a folder."
    try:
        folder.mkdir(parents=True, exist_ok=True)
        fd, probe = tempfile.mkstemp(prefix=".canvasarchive-", dir=folder)
        os.close(fd)
        os.remove(probe)
    except OSError as e:
        return f"CanvasArchive can't save in {folder} ({e.strerror or e}). Choose another folder."
    return None


class Handler(BaseHTTPRequestHandler):
    app: App
    server_version = "CanvasArchive"

    def log_message(self, *a) -> None:   # quiet
        pass

    # ------------------------------------------------------------- guards
    def _host_ok(self) -> bool:
        host = (self.headers.get("Host") or "").rsplit(":", 1)[0].strip("[]").lower()
        return host in ("127.0.0.1", "localhost", "::1")

    def _send_json(self, data: dict, status: int = 200) -> None:
        body = json.dumps(data).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_bytes(self, body: bytes, ctype: str, status: int = 200,
                    extra: Optional[dict] = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    # ------------------------------------------------------------- GET
    def do_GET(self) -> None:   # noqa: N802
        if not self._host_ok():
            return self._send_json({"error": "bad host"}, 403)
        u = urlsplit(self.path)
        path = u.path
        if path == "/":
            html = (_STATIC / "index.html").read_text(encoding="utf-8").replace("__CSRF__", self.app.csrf)
            return self._send_bytes(html.encode("utf-8"), "text/html; charset=utf-8",
                                    extra={"Cache-Control": "no-store"})
        name = path[len("/_static/"):] if path.startswith("/_static/") else ""
        if name in _APP_ASSETS:
            return self._send_bytes((_STATIC / name).read_bytes(), _APP_ASSETS[name])
        if path == "/guide":
            return self._send_bytes(self.app.guide_page().encode("utf-8"), "text/html; charset=utf-8")
        if path == "/api/state":
            return self._send_json(self.app.state())
        if path == "/api/job":
            return self._send_json(self.app.job.snapshot())
        if path == "/api/courses":
            return self._send_json(self.app.list_courses())
        if path == "/api/modules":
            return self._send_json(self.app.modules(parse_qs(u.query).get("course", ["0"])[0]))
        if path == "/api/course-zip":
            return self._send_course_zip(parse_qs(u.query).get("dir", [""])[0])
        if path == "/api/update":
            from . import updates
            return self._send_json(updates.check().__dict__)
        if path == "/api/search":
            q = parse_qs(u.query).get("q", [""])[0]
            return self._send_json(self.app.search(q))
        if path.startswith("/archive/"):
            return self._serve_archive(unquote(path[len("/archive/"):]))
        self._send_json({"error": "not found"}, 404)

    def _send_course_zip(self, directory: str) -> None:
        """One course folder as a zip, built in a temporary file (a course can be
        gigabytes) and streamed. Only a known course's folder is offered."""
        import shutil
        import zipfile
        known = {c["directory"] for c in self.app.state()["courses"]}
        if directory not in known:
            return self._send_json({"error": "not found"}, 404)
        root = Path(self.app.settings.archive_dir).expanduser()
        folder = root / directory
        with tempfile.TemporaryFile() as tmp:
            with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as z:
                for f in sorted(folder.rglob("*")):
                    if f.is_file() and not f.name.endswith(".part"):
                        z.write(f, f.relative_to(folder.parent).as_posix())
            size = tmp.tell()
            tmp.seek(0)
            self.send_response(200)
            self.send_header("Content-Type", "application/zip")
            self.send_header("Content-Length", str(size))
            name = Path(directory).name.replace('"', "")
            self.send_header("Content-Disposition", f'attachment; filename="{name}.zip"')
            self.end_headers()
            shutil.copyfileobj(tmp, self.wfile, 1 << 20)

    def _serve_archive(self, rel: str) -> None:
        root = Path(self.app.settings.archive_dir).expanduser().resolve()
        target = (root / rel).resolve()
        # containment: nothing outside the archive root, and not the databases
        if root not in target.parents and target != root:
            return self._send_json({"error": "forbidden"}, 403)
        if (target.suffix == ".sqlite" or target.name == ".sync.lock"
                or target.name.endswith((".sqlite-wal", ".sqlite-shm", ".part"))):
            return self._send_json({"error": "forbidden"}, 403)
        if target.is_dir():
            target = target / "index.html"
        if not target.is_file():
            return self._send_json({"error": "not found"}, 404)
        ctype = mimetypes.guess_type(target.name)[0] or "application/octet-stream"
        if ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
            ctype += "; charset=utf-8"
        # Archived pages are somebody else's HTML and may carry scripts. Sandbox
        # them into an opaque origin so they cannot reach this app's API (which
        # shares the origin); fonts/CSS still load because we allow CORS reads.
        extra = {"Access-Control-Allow-Origin": "*"}
        if ctype.startswith("text/html"):
            extra["Content-Security-Policy"] = ("sandbox allow-scripts allow-popups "
                                                "allow-forms allow-downloads")
        self._send_bytes(target.read_bytes(), ctype, extra=extra)

    # ------------------------------------------------------------- POST
    def do_POST(self) -> None:   # noqa: N802
        if not self._host_ok():
            return self._send_json({"error": "bad host"}, 403)
        if not secrets.compare_digest(self.headers.get("X-CSRF", ""), self.app.csrf):
            return self._send_json({"error": "bad token"}, 403)
        length = int(self.headers.get("Content-Length") or 0)
        try:
            data = json.loads(self.rfile.read(min(length, 1 << 20)) or b"{}")
        except ValueError:
            return self._send_json({"error": "bad json"}, 400)
        path = urlsplit(self.path).path
        a = self.app
        if path == "/api/login":
            return self._send_json(a.login(*(str(data.get(k, "")) for k in
                                             ("url", "token", "canvas_session", "csrf_token", "cookies_txt"))))
        if path == "/api/signin":
            return self._send_json(a.start_sign_in(str(data.get("url", ""))))
        if path == "/api/choose-folder":
            return self._send_json(a.choose_folder())
        if path == "/api/setup":
            return self._send_json(a.finish_setup(str(data.get("archive_dir", ""))))
        if path == "/api/quit":
            return self._send_json(a.quit())
        if path == "/api/logout":
            return self._send_json(a.logout())
        if path == "/api/viewed":
            return self._send_json(a.mark_viewed(data.get("course_id")))
        if path == "/api/settings":
            return self._send_json(a.update_settings(data))
        if path == "/api/sync":
            ids = data.get("course_ids")
            return self._send_json(a.start_sync([int(i) for i in ids] if ids else None,
                                                review=bool(data.get("review"))))
        if path == "/api/modules":
            return self._send_json(a.arrange_modules(data))
        if path == "/api/setups":
            return self._send_json(a.setups(data))
        if path == "/api/pause":
            return self._send_json(a.pause())
        if path == "/api/resume":
            return self._send_json(a.resume())
        if path == "/api/confirm":
            return self._send_json(a.confirm())
        if path == "/api/cancel":
            return self._send_json(a.cancel())
        if path == "/api/export":
            return self._send_json(a.export())
        self._send_json({"error": "not found"}, 404)


def make_server(app: App, port: int = 8765) -> ThreadingHTTPServer:
    handler = type("BoundHandler", (Handler,), {"app": app})
    return ThreadingHTTPServer(("127.0.0.1", port), handler)


def serve(port: int = 8765, open_browser: bool = True) -> None:   # pragma: no cover
    import webbrowser
    app = App()
    server = make_server(app, port)
    url = f"http://127.0.0.1:{server.server_address[1]}/"
    print(f"CanvasArchive is running at {url}  (Ctrl+C to stop)")
    if open_browser:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
