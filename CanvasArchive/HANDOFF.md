# CanvasArchive — status & handoff

Last updated 2026-10-12.

The Swift package builds clean (Swift 6 language mode, strict concurrency) and
`swift test` passes: **73 tests in 13 suites** across `CanvasArchiveCoreTests`
and `CanvasArchiveAppTests`.

```bash
cd CanvasArchive
swift build
swift test
./build-app.sh            # produces CanvasArchive.app (ad-hoc signed)
```

**This app has no confirmed live run.** `~/Documents/Offline_University_Archive`
and `~/canvas_archive` are *not* in this app's layout (no `archive.sqlite`,
`courses/` or `search.sqlite`; they have `course_info.json` + `INDEX.html` +
`search.html`, i.e. the Python Canvas-Downloader format from `../Ref/`). No
Swift-layout archive was found anywhere under `~`. Treat the whole sync pipeline
as untested against a real Canvas until `canvasarchive-cli sync` has run once.

## Targets

| Target | What |
|---|---|
| `CanvasArchiveCore` | networking, asset pipeline, storage, FTS5 search, static-site export, incremental sync engine, SwiftData models |
| `CanvasArchiveApp` | SwiftUI app (executable target) |
| `CanvasArchiveCLI` → `canvasarchive-cli` | headless `courses` / `sync` / `studio-probe` |
| `CanvasArchiveCoreTests`, `CanvasArchiveAppTests` | Swift Testing suites |

## Headless CLI

The token is never taken on the command line. Run `login` once and it is kept
in the macOS Keychain (service `app.canvasarchive.cli`); `CANVAS_BASE_URL` /
`CANVAS_TOKEN` env vars override it if set.

```bash
swift run canvasarchive-cli login           # prompts; token input is hidden
swift run canvasarchive-cli logout
swift run canvasarchive-cli courses
swift run canvasarchive-cli sync --archive ~/canvas_archive [--course 12345] [--dry-run]
YTDLP_PATH=/opt/homebrew/bin/yt-dlp swift run canvasarchive-cli sync --archive …
swift run canvasarchive-cli studio-probe <media-uuid | numeric-file-id>
```

`sync` exits non-zero if any item failed. `studio-probe` prints the status and
first 600 bytes of every endpoint the Studio localizer tries — use it on a video
that is still a "keep a link" card to see what Canvas actually returns.

## Done in the 2026-10 pass

- `updated_at` is now decoded for assignments and discussion topics (the shim in
  `CanvasDTO+SyncBridge.swift` that returned `nil` is gone).
- Discussion reply images render inline (`HTMLText.entryImages`).
- Real HTML→text converter (`HTMLText.swift`): entities, paragraphs, lists,
  links, bold/italic. Discussion replies now render rich text instead of
  stripped plain text. Covered by `HTMLTextTests`.
- Studio video lookup refactored: response parsing is a pure, tested
  `StudioMediaSources`, and the localizer now also tries
  `media_attachments/:id/info`, `media_objects/:id/info` and `files/:id`
  (a Studio capture is an ordinary attachment) before giving up.
- `canvasarchive-cli` added.
- Stale TODOs and the `WKNavigationDelegate` concurrency warning cleaned up.

## Still open

- *(fixed 2026-10-12, found while porting)* three places where a body link and
  the file it points at disagreed, so links dangled: assignment files were
  written `<id>-<name>.html` but linked as `<id>.html`; page files used a
  different sanitizer than the link planner; file-listing paths used
  `FileNaming.safeStem` while body links used `PathSanitizer` (`a:b.pdf` →
  `a-b.pdf` on disk, `ab.pdf` in the link). Also `modules/items/<id>.html` was
  linked to but never written; `ModuleItemStub` now writes it. All four share
  `DefaultPathPlanner`, with tests in `PlannedPathConsistencyTests`. Archives
  written before this fix have the old file names until re-synced.

- *(fixed 2026-10-12)* `$CANVAS_COURSE_REFERENCE$/…` links never resolved: the
  token was turned into `/<rest>` with no `/courses/<id>`, so no course-scoped
  shape could match. It now expands to `/courses/<baseCourseID>/<rest>`.

- *(fixed 2026-10-12)* `repairDoubleEncodedUTF8` only handled the Latin-1 form of
  mojibake, not the common Windows-1252 `â€œ` form; both are repaired now. Text
  in existing archives is only fixed on the next sync that re-localizes it.

- **Studio video download is not verified end to end.** The parsing is tested
  against synthetic payloads only; no live Canvas was reachable in the pass that
  added the new endpoints. Run `studio-probe` on a real embed's media id and, if
  Canvas returns a shape `StudioMediaSources` doesn't know, add a fixture and a
  case. Some Studio media is only reachable through the LTI launch (the
  `instructuremedia.com` host) and may not be downloadable with a Canvas token.
- **Discussion reply math** is not rendered natively (reply images now are,
  read from the topic's localized document by `data-entry-id`; math would need a
  web view per entry).
- **Xcode shell — deliberately not done.** `Canva Copy.xcodeproj` is a Safari
  Web Extension template, unrelated to this app. An Xcode app target cannot
  depend on `CanvasArchiveApp` because it is an `executableTarget`; it would
  need the UI split into a library target (and the types the entry point uses
  made `public`) plus a new app target. `build-app.sh` already produces a
  working ad-hoc-signed .app, so this only matters for App Store/notarization.
- **Module / course / module-item records** have no `updated_at` in the Canvas
  API; their change detection is content-hash-only by design.
- **`DiscoveredAssetRef.plannedRelativePath` is course-dir-relative** while
  `LocalAsset.relativePath` is archive-root-relative; the sync engine remaps
  (skip for `.stylesheet`/`.script` vendor refs).
- Vendor payload (KaTeX 0.16.11 / MathJax 3.2.2) is present under
  `Sources/CanvasArchiveCore/Resources/vendor/`; re-run `fetch-vendor.sh` to
  refresh it.

## Windows / Linux port

`windows/` is a complete Python re-implementation of the engine, CLI and a local
web UI (see `windows/README.md`). 151 tests pass on macOS against a fake Canvas;
it has **not** been run on Windows/Linux or against a real Canvas. CI for all
three OSes is `../.github/workflows/python-port.yml` (not yet run).

Porting it surfaced bugs in the Swift engine that were fixed here too:
`$CANVAS_COURSE_REFERENCE$` links, `media_objects_iframe/<id>` ids, the
Windows-1252 mojibake form, four body-link/file-path mismatches (plus the missing
`modules/items` stubs), and ICS continuation-line length.

## Audit (2026-10-12)

Automated link crawl of a generated archive, a fuzz/hostile-input suite, real
sockets (CLI → HTTP server, cross-origin redirect), a 1,674-page real-HTML
corpus, and a code review. Fixed in the Python port; items marked **(Swift)**
also fixed in the Swift app.

- Links to names containing `#`, `%`, `?` were broken **(Swift)**.
- `Accept: application/json` was sent on file downloads (Canvas can answer
  those with metadata instead of bytes); now only API calls ask for JSON.
- Search snippets were injected as HTML in the web UI (stored XSS from
  instructor/student text) and archived pages shared the API's origin; snippets
  are escaped and archived HTML is served with a `sandbox` CSP.
- One malformed item could fail an entire course and the plan step; graph
  sections and list entries are now isolated.
- Rate limiter shared across threads had unsynchronised state.
- Remote assets were read fully into memory (a large `<video>`); now streamed.
- Renaming a course code forked the archive into a second folder.
- Dates in the site were UTC with no label; now local time.
- Grades ignored "weights disabled" and "omit from final grade".
- Verifier tokens were stored in the database; now redacted.
- Thousands of single-row commits per sync; now one transaction per course.
- `.part` files from interrupted downloads were never cleaned up.
- ICS `"\;"` escape was an invalid Python escape sequence.

Not fixed / not done: Swift lacks the grade-flag, secret-redaction, CSP and
batched-commit changes; quizzes and discussion attachments are Python-only;
nothing has run on Windows/Linux or against a real Canvas.

## Extra Canvas content (Python port)

Added after the audit: feedback attachments, audio/video feedback, earlier
submission attempts, per-attempt quiz answers, official grade, learning
outcomes, teaching staff + sections, calendar events + planner notes + personal
events, student groups (files/pages/discussions), inbox, personal files, page
revisions and Studio captions. Optional listings distinguish "not offered"
(empty, complete) from "request failed" (records are not marked removed).
Swift app: none of these are implemented there.

## Operations features (Python port, 2026-10-12)

`doctor` (is the token valid? what's wrong?), `report` + `whats-new.html`
(changes and failures per sync), `verify --deep --repair`, `schedule install`
(Task Scheduler / launchd / systemd), an OS-level per-archive lock so two syncs
cannot collide, course selection (`excluded_courses`), disk-space preflight,
TLS via the OS trust store (`truststore`), retrying atomic replace for Windows
antivirus, case-collision-safe file names, offline `search.html` for the static
site, bundled guide at `/guide`, Inno Setup script + CI installer job.
Verified: Python 3.10/3.11/3.12 suites pass; a PyInstaller build runs on macOS.
Not verified: anything on Windows/Linux or against a real Canvas.
