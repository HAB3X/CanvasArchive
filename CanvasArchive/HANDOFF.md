# CanvasArchive — status & handoff

Last updated 2026-12-01.

The Swift package builds clean (Swift 6 language mode, strict concurrency) and
`swift test` passes: **147 tests in 37 suites**. The Python port passes 305.

## Public repo and big steps (2026-12-01, after v0.3.0)

- **The GitHub repo is public.** Before that, history was rewritten
  (filter-branch): every author and committer uses the GitHub noreply
  address, AI credit lines were removed, and `Ref/` (two other projects' code,
  one GPLv3, committed by mistake in the first commit) was taken out of all
  history; the local copy stays, ignored by git. Backups:
  `~/Documents/Canva Copy history backup 2026-12-01*.bundle`. Tags v0.2.0 and
  v0.3.0 were re-made on the rewritten commits; both releases kept their four
  downloads. Public repos have no Actions spending limit, so CI runs again.
- **Big steps done:** listed in `ROADMAP.md` under "Done after v0.3.0, big
  steps". Mac daily sync: `App/DailySync.swift` (launchd job
  `app.canvasarchive.daily-sync` runs the app with `--daily-sync`, no
  window). Windows/Linux: `schedule.py` from Settings, `sync --notify`,
  `notify.py`. Transcripts: `LectureTranscriber.swift`; its real-speech test
  runs with `CANVASARCHIVE_SPEECH_TEST=1`.
- **Not verified on screen:** the menu-bar icon, the badges and the daily
  sync's real overnight run (built and unit-tested only).

## Every-system release (2026-12-01)

- **Downloads (four per version, as the owner asked).** `make-dmg.sh
  <version>` → `mac-apple-silicon.dmg` and `mac-intel.dmg` (thinned from one
  universal build); `windows/packaging/build.py` → Windows exe wrapped by the
  Inno installer (`windows-setup.exe`), or a Linux folder that
  `packaging/linux/make-appimage.sh` turns into an AppImage. `.github/workflows/canvasarchive.yml` builds and starts every
  one, runs the Intel Mac download on an Intel runner, and makes a **draft** release for
  a `v*` tag from `release-notes/<tag>.md`. User install steps: repo README.
- **Guided setup + sign-in window on every system.** Mac: Get Started →
  address, folder, sign in (`SignIn/CanvasWebSignIn.swift`: WKWebView,
  throwaway data store, Safari user agent; cookies checked with
  `users/self`, kept via `signIn(rawCookieHeader:)`), then the sync sheet.
  Windows/Linux: pywebview window (`desktop.py`), four-step page
  (`static/index.html`, `app.js`), `signin.py` watcher. Manual cookie/token
  entry stays as "Sign in another way".
- **Fixed: the Mac app forgot its archive after an update.** The last-archive
  bookmark was security-scoped; those resolve only for the code signature that
  made them and every ad-hoc build has a new one (error 259). Now a plain
  bookmark (`ArchiveFolderLink`); failures show on the welcome screen.
- **Fixed: a copied Mac app would crash on another Mac.** `Bundle.module`
  fell back to an absolute `.build` path; the bundle now ships in
  `Contents/Resources` and `CanvasArchiveCoreResources` looks there first.
  `CanvasArchiveApp --self-check` (no window) proves it; build-app.sh runs it.
- **Verified here:** both test suites; the universal app's self-check natively
  and under Rosetta, from the mounted dmg; the Mac setup sheet on screen up to
  Griffith's Microsoft sign-in page (not signed in); the Windows/Linux setup
  page against the fake Canvas in a browser.
- **Fixes from comparing 30 other archivers (2026-12-01):** a sign-in that
  expires mid-sync no longer orphans the course or empties the Mac inbox
  (`SignedOutError` / `SignInWatchingAPI`; 401 bodies classified by
  `says_signed_out` / `CanvasAPIError.saysSignedOut`); links that resolve to a
  private address are refused on every hop (`non_public_address`,
  `NetworkAddressGuard`); Studio videos resume (`resume.py`,
  `ResumableDownload`; partials with a `.part.etag` survive the start-of-sync
  cleanup); edited files are kept as `name (my edits).ext`
  (`edited_copy_path`, `RetentionPolicy.keepStudentEdits`); the yt-dlp
  runner no longer loses its last lines. Next work: `ROADMAP.md`.
- **Not verified yet:** a real sign-in through either window (needs the
  owner's login); Windows and Linux builds until CI runs; Google-SSO schools
  (some block embedded browsers).

```bash
cd CanvasArchive
swift build
swift test
./build-app.sh            # produces CanvasArchive.app (ad-hoc signed)
```

**First live runs: 2026-10-28, against Griffith (`lms.griffith.edu.au`).** The
app synced 3 courses; the CLI then re-synced 2315AFE (88 Studio videos, 5.3 GB)
and 3315AFE from scratch with every fix below. Griffith hides the Pages list
(404) and the Files list (403) from students; those two "failures" per course
are expected and nothing is missing because of them.

## Live findings (2026-10-28)

- **Canvas Studio.** Canvas never exposes Studio media to an API token
  (`media_attachments/:id/info` etc. are session-only routes — canvas-lms
  `lib/authentication_methods.rb`). The working route, taken from Studio's own
  public player bundle and verified live, is in `CanvasStudioClient.swift`:
  `sessionless_launch` → LTI form → Studio `/lti/launch` → `lti_params` →
  `/api/lti/launch_params` (session token) → `media/:id/lti_perspective` →
  `perspectives/:id` → `media.sources[].download_url` (signed, no auth).
  The number after a Studio media id's last `-` is Studio's, **not** a Canvas
  file id. A player link (`…/bare-embed/perspective/<id>`) downloads with
  `canvasarchive-cli studio-download <link> --course <any course id>`.
- **Videos uploaded to Canvas** (`media_attachments_iframe/:id`) are ordinary
  files: the resolver maps them like `/files/:id` and the page gets a `<video>`.
- **File names.** With the Files list hidden, every file used to be saved as an
  extension-less `files/by-id/<id>`. Every file a module item, body or topic
  links to is now looked up with `GET /api/v1/files/:id`; same-path clashes get
  the id appended (`disambiguatedNames`).
- **Announcement / discussion / reply attachments** were decoded but dropped;
  they are appended as file links and downloaded into `files/attachments/`.
- **Offline viewer.** `LocalHTMLView` blocks every non-`file:` load with a
  WebKit content rule list (no `|` in `url-filter` — WebKit rejects it; tested
  in `OfflineContentRulesTests`), uses a non-persistent data store, opens web
  links only on a user click, and opens archived files in `LocalFileViewer`
  (Quick Look / player / page, with Save a Copy…). YouTube embeds become link
  cards (`yt-dlp` is needed to save them).
- Incremental sync does not re-localize unchanged pages, so archives made before
  this pass need a fresh sync to pick any of the above up.
- **Video size.** Studio renditions for a 6.7-min lecture: 1080p 58 MB, 720p
  21 MB, 480p 13 MB, 360p 12 MB. Quality is chosen in the sync dialog's review
  step (saved as the archive default; `RunOptions.media` carries it into the
  run) or `sync --video-height`. `VideoCompressor` re-encodes each downloaded
  Studio video to HEVC at 60% of its bit rate, keeping it only if ≥15% smaller
  (measured: 22–33% saved, ~12× real time). Course files are never re-encoded:
  changing their size would make every later sync re-download them.
  Compression runs **after** a sync, in the background
  (`VideoCompressor.compressSavedVideos`; app: `VideoCompressionService`,
  sidebar status; CLI: after `sync`, or `compress-videos --archive <dir>`).
  A video that doesn't shrink 15% gets the `app.canvasarchive.compression-kept`
  extended attribute and is never re-encoded — at Griffith that was 2/3 of
  Studio's 720p lectures.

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
swift run canvasarchive-cli login --cookies # canvas_session / _csrf_token instead of a token
swift run canvasarchive-cli logout
swift run canvasarchive-cli courses
swift run canvasarchive-cli sync --archive ~/canvas_archive [--course 12345] [--dry-run]
YTDLP_PATH=/opt/homebrew/bin/yt-dlp swift run canvasarchive-cli sync --archive …
swift run canvasarchive-cli studio-download <Studio player link> --course <id> [--out <dir>]
swift run canvasarchive-cli studio-launch-probe <course id> <studio launch url>
```

`sync` exits non-zero if any item failed (Griffith's hidden Pages/Files lists
always count as two). `studio-launch-probe` walks the Studio route step by step
and prints statuses and field names only, never tokens or signatures.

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

- **Done 2026-10-28 (second pass):** quizzes (`QuizPage`, `quizzes/<id>.html`;
  Griffith hides the quiz list, each module-linked quiz is read by id;
  students get 403 on questions, so the page says so), annotated marking PDFs
  (`CanvasDocViewer`: only when `<session>/annotations` is non-empty — none of
  the owner's 4 file submissions had any), module pages (`modules/<id>.html`,
  where `/courses/:id/modules/:id` links now resolve), live per-course
  progress and bytes (`CourseProgress`), request counts
  (`RateLimitSnapshot.requestsSent`), hidden Pages/Files lists no longer
  counted as failures (`guardedList`), and `localizerRevision` so pipeline
  fixes re-localize old archives once.
- **Done 2026-10-29:** calendar events (`calendar/events.html`), group spaces
  (`groups/<id>.html`, files under `files/groups/<group>/`), the Inbox
  (`inbox/index.html` at the archive root), Organisations listed apart from
  courses (`CourseKind`), generated banners for courses without an image,
  Studio captions (`media/:id/caption_files` → `<video stem>.<lang>.vtt`,
  WebVTT converted from SubRip, a hidden `.<video>.captions` marker once
  fetched; players carry `<track>`s and a transcript; WebKit verified to load
  the track from `file://` in the viewer's configuration), YouTube via an
  installed yt-dlp (auto-detected; PATH gets Homebrew for ffmpeg; per-download
  toggle; saved files reused), and the `windows/` port's Studio code moved to
  the LTI route (`studio_client.py`, same file names as the Swift app; tested
  against a fake Studio only — the port takes an API token and the owner only
  has a browser cookie, so it was not run live).
- **Page re-localization:** `SyncDiff.decide` lets an unchanged Canvas
  `updated_at` win over a differing hash, so revision bumps never reached pages
  Canvas hadn't edited. The engine now rewrites a page whose stored hash
  doesn't end in `localizerKey(media)` (media settings that change HTML + the
  revision). The rule order in `decide` itself is unchanged on purpose: bodies
  whose hash churns between fetches would otherwise re-localize every sync.
- **Done later 2026-10-29:** YouTube works (yt-dlp 2026.10.26 + deno via
  Homebrew; the app had been passing the non-existent `--no-progress-template`
  and never drained yt-dlp's output). Pages whose video failed carry
  `retryMarker` in their hash and are redone next sync; revision `:r4`.
  Refused (403) / deleted (404) linked files are `unavailable`, not failures,
  and aren't re-queued; a redone page no longer re-downloads unchanged linked
  files. Captions show in the standalone video player (overlay drawn from the
  `.vtt`, AVPlayer can't load side-car WebVTT) — built, not seen on screen: the
  app didn't answer accessibility calls. The Python port signs in with
  cookies (`login --cookies`); not yet run live.
- **Still open:**
  - Griffith Course Profiles: the profile site showed only a "Site under
    maintenance" security notice on 2026-10-29. No current course has a `cp`
    id in its section `integration_id`; one 2023 announcement links a profile.
  - Group-space files re-download every sync (~1 MB in Corporate Finance):
    they have no file-listing verdict to say they're unchanged.
  - Links in pages to unavailable files still point at a file that was never
    saved.
  - `griffith.instructure.com` links are not treated as the same Canvas (none
    occur in the owner's courses, 2026-10-28).
- **Discussion reply math** is not rendered natively. 0 of 469 saved replies
  contained math on 2026-10-29, and the topic's own page (KaTeX) already
  shows every reply, so this was left alone.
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
it has not been run against a real Canvas. CI for all three OSes is
`../.github/workflows/canvasarchive.yml`.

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
