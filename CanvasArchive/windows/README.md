# CanvasArchive — Windows and Linux app (Python)

People installing the app: see the [main README](../../README.md). This page
is for developers.

A cross-platform port of the Swift `CanvasArchive` app: it turns a student's
Canvas LMS enrolment into an offline archive — a single portable folder that
opens in any browser with no server and no network.

The Swift app depends on SwiftUI, SwiftData, Keychain and WKWebView, none of
which exist on Windows or Linux, so the engine was re-implemented in Python
(`sqlite3` ships FTS5; PyInstaller makes a single executable). It reads and
writes the same on-disk layout as the Swift engine.

> **Status.** Feature-complete against the Swift engine and covered by an
> end-to-end test against an in-memory fake Canvas (`tests/fakecanvas.py`).
> Not yet run against a real Canvas. The GitHub Actions workflow tests it on
> Windows, Linux and macOS and starts each built app to check its window opens;
> see HANDOFF.md for what has actually passed there.

## The app window and guided setup

Double-clicking the built app runs `canvasarchive app` (`desktop.py`): the web
UI in a window of its own (pywebview: Edge WebView2 on Windows, Qt WebEngine
on Linux). A first launch shows four steps (`static/index.html`, `app.js`):
Canvas address, sign in, folder, courses. Signing in opens the school's Canvas
login in a second window; `signin.py` watches it, checks the session cookies
with `GET /api/v1/users/self`, and keeps them in the OS credential store. If
the toolkit can't start (no WebView2, missing Linux libraries — Linux checks
first with `window-check`, because Qt aborts rather than raising), the page
opens in the browser with a Quit button and the manual sign-in ways. Logs go to
`canvasarchive.log` in the config folder.

## Use it

> New to this? Read **[docs/GUIDE.md](docs/GUIDE.md)** — plain-English setup, what you get,
> and troubleshooting.

```bash
cd windows
python -m venv .venv && . .venv/bin/activate        # Windows: .venv\Scripts\activate
pip install -e ".[dev]"

canvasarchive login            # Canvas URL + token (hidden input) -> OS credential store
canvasarchive login --cookies  # or a browser's canvas_session + _csrf_token, where students can't make tokens
canvasarchive sync --dry-run   # show what would change
canvasarchive sync             # download / update; rebuilds the static site
canvasarchive search essay     # full-text search
canvasarchive app              # the app window (needs pip install -e ".[app]")
canvasarchive serve            # the same UI in your browser at http://127.0.0.1:8765
canvasarchive doctor           # checks your token, Canvas address, folders; says how to fix problems
canvasarchive report           # what changed / failed in the last sync
canvasarchive verify --deep --repair   # find damaged or missing files, re-fetch on next sync
canvasarchive schedule install --at 07:30   # daily automatic sync
```

With no arguments the packaged executable opens the app window. Open `<archive>/index.html` directly to browse offline — it needs no
server. Create a token in Canvas under Account → Settings → New Access Token.

Credentials live in Windows Credential Manager, the macOS Keychain, or the Linux
Secret Service. On a headless Linux box set `CANVAS_BASE_URL` and `CANVAS_TOKEN`
instead.

## What it does

| Area | Module |
|---|---|
| Canvas API client: pagination, retries, rate limits, token never sent to CDN hosts | `client.py`, `ratelimit.py`, `link_header.py` |
| Incremental sync with a plan/diff step; removed items are flagged, never deleted | `engine.py`, `syncdiff.py`, `store.py` |
| HTML localisation: link repointing, media policy, KaTeX, charset, mojibake repair | `pipeline.py`, `html_scan.py`, `references.py`, `media.py`, `math_inject.py` |
| Downloads: files, images, submissions, discussion attachments, Studio video, YouTube via yt-dlp | `pipeline.py`, `studio_sources.py`, `video.py` |
| Classic quizzes: settings, every attempt with your answers and score, questions + correct answers when Canvas exposes them | `engine.py` (`quiz_html`) |
| Your submissions: every attempt's files, instructor feedback text, feedback attachments (annotated PDFs), audio/video feedback, rubric as marked | `engine.py` (`submission_html`) |
| Your official grade (as Canvas computes it), learning-outcome results | `extras.py` |
| Teaching staff + sections, calendar events, planner notes, personal events | `extras.py`, `ics.py` |
| Student groups: files, pages, discussions (with attachments) | `extras.py` (`GroupsMixin`) |
| Inbox conversations (+ attachments) and your personal files | `extras.py` (`UserLevelMixin`) |
| Page revision history; Studio caption tracks (`.vtt`) next to downloaded video | `engine.py`, `pipeline.py` |
| Module-item redirect stubs so internal links never dangle | `engine.py` |
| Full-text search (FTS5) | `search.py` |
| Static site, grades page, calendar (`calendar.ics`) | `exporter.py`, `grades.py`, `ics.py` |
| Local web UI (127.0.0.1 only, CSRF + Host checks), in-app help | `web.py`, `mdlite.py` |
| Sync report: what changed, what failed | `exporter.py`, `cli.py report` |
| Integrity check + repair | `verify.py` |
| Daily automatic sync (Task Scheduler / launchd / systemd) | `schedule.py` |
| Setup diagnosis (token valid? Canvas reachable?) | `doctor.py` |
| One sync at a time per archive (OS-level lock) | `lock.py` |
| Filenames identical to the Swift sanitiser; Windows long-path support | `sanitize.py`, `layout.py`, `fsutil.py` |

## Build an executable

```bash
pip install -e ".[app]" pyinstaller pillow
python packaging/build.py                    # Windows: dist/CanvasArchive.exe   Linux: dist/CanvasArchive/
packaging/linux/make-appimage.sh 0.2.0       # Linux: wrap it as an AppImage
python packaging/smoke_test.py <built app>   # starts it and checks the window opened
```

CI (`../../.github/workflows/canvasarchive.yml`) builds and smoke-tests every
download, then makes a draft release for a `v*` tag. The maths payload
(KaTeX/MathJax) is copied from the Swift project's `Resources/vendor` at build
time; the build fails without it.

## Differences from the Swift app (deliberate)

- **UI** is a local web page, not SwiftUI. The archive itself is the same.
- **One path planner.** Body links and the files they point at come from the
  same function, so they cannot disagree. Writing this port found that the Swift
  engine had four such mismatches (assignment/page file names, file listing
  sanitiser, missing `modules/items` stubs); they are fixed in both.
- **Mojibake repair** also handles the Windows-1252 `â€œ` form, which the Swift
  version missed (fixed there too).
- **ICS folding** keeps continuation lines to 75 octets including the space
  (fixed in Swift too).
- **Quizzes and discussion attachments** are Python-only so far (not in the Swift app).
- **Not ported (macOS-only by nature):** Spotlight indexing, security-scoped
  bookmarks, and the SwiftData model classes (a generic SQLite `records` table
  replaces them).

## What is still not captured

- **New Quizzes**, and tools hosted elsewhere (Gradescope, Perusall, Ed, H5P, Echo360,
  Panopto, Microsoft Stream). Only a card and a link.
- **Classmates' names and work** — deliberately: only the teaching team is archived.
- Conferences / chat recordings, ePortfolios, collaborations, badges, scheduler.
- Anything Canvas hides from your account: all the "extras" above are optional and a
  401/403/404 is treated as "not offered to you", not as a failure.

## Known risks

- **Quizzes:** classic quizzes only. *New Quizzes* are an external tool and appear
  as a link card. Canvas often hides a quiz's questions from students; the page
  then shows your attempts and scores and says the questions were not available.
  That case is deliberately not reported as a failure.

- **Windows:** the 260-character path limit. The archive root is `\\?\`-prefixed
  on Windows to get around it; that code path is the least tested.
- **Studio video** is fetched the way Studio's own player does: an LTI launch
  through Canvas, then Studio's API (`studio_client.py`; verified against
  Griffith with the Swift app, 2026-10-29). Not yet run from this port against a
  real Canvas. `canvasarchive studio-probe <course id> <launch url>` shows what
  one video offers.
- Grapheme clustering for the 255-byte filename truncation is approximate (the
  standard library has no segmenter); it only matters for pathological names.

## Licensing

Written from this project's own Swift sources. BrkBuilds/Canvas-Downloader, read
for ideas, is GPLv3; no code from it was used, and none should be copied in unless this
project is also released under GPLv3.
