# CanvasArchive roadmap

Features taken from a survey of 30 open-source Canvas archivers (report:
`similar-canvas-projects.md` in the side-session notes; clones in
`~/Developer/canvas-archivers-ref`). Every feature is built for **both** apps
(the Swift Mac app and the Python Windows/Linux app), clean-room: their code
is read for ideas and edge cases only, never copied (several are GPL).

Each phase is finished, tested on all four builds (GitHub Actions) and pushed
before the next starts. Numbers refer to the 56-item feature list.

## Done (v0.2.0)

- Guided setup and the in-app Canvas sign-in window, every system.
- A sign-in that expires mid-sync stops the sync instead of marking the course
  removed (#27, in part: courses already saved stay; the next sync carries on).
- Downloads never reach the home network (from aymane-amounas).
- Lecture videos resume after a dropped connection (#16).
- The student's edited files are kept beside a new version (#21).

## Done after v0.3.0 (2026-12-01, both apps unless noted; not yet released)

Class statistics, grades CSV, deadlines calendar (#32-#34); outside links,
file manifest, not-saved list, unpacked teacher zips (#38-#41); grading scale
(#37); Mac free-space check (#29); update check (#52); size limit for big
files (#20); download size shown before a sync (#13); one course as a zip
(#54); Markdown copies (#47); Windows/Linux timeline (#56); your own course
groups (#53). Already covered before: rubrics with each assignment (#35),
link cards for skipped videos (#15), sync history (#30). Not verified on
GitHub's Windows/Linux builds: Actions stopped running (account spending
limit) after the size-limit commit.

## Done after v0.3.0, big steps (2026-12-01; not yet released)

- Mac captions for videos recorded in the Canvas editor (#14). Also fixed:
  such a video showed a "can't save" card when Studio downloads were off.
- Daily sync while the app is closed, both apps (#25): a launchd job on the
  Mac, Task Scheduler / systemd / cron on Windows/Linux, switched on in
  Settings; a system notification says what's new or why it stopped (#48).
- "N new" badges on course cards, both apps (#49): records a sync added or
  changed since the course was last opened.
- Live speed and time left while syncing, both apps (#51).
- Review before a sync on Windows/Linux (#23; the Mac had one): per-course
  new/updated/gone counts and size, then Start or Cancel.
- Mac menu-bar icon, optional (#50).
- Sign in from a browser's cookies.txt export, both apps (#3).
- Mac transcripts for lectures without captions, optional (#11): Apple's
  on-device speech model, macOS 26+.
- Adaptive request speed (#19) was already there: both rate limiters slow
  down as Canvas's allowance runs low and back off when refused.
- Today view (#26): the Mac's Upcoming strip (due in 7 days) plus the badges.

Left:
- Echo360 (#8): 21 embeds in 1029LHS; needs a live probe with the owner signed in.
- New Quizzes (#36): needs a live probe at Griffith.
- Windows/Linux tray icon (#50) and transcripts (#11): would add pystray /
  a bundled speech model; not done.
- Pause/resume per download (#17), saved setups (#28), browser extension
  (#2; cookies.txt covers the need), reorder modules (#55), slides/Word to
  PDF (#45).

## Phase 1: top picks (done 2026-12-01, for v0.3.0)

1. **Stay signed in for months** (#1, #5): after the window sign-in, ask Canvas
   for a 120-day access token (`POST /api/v1/users/self/tokens`, X-CSRF-Token =
   the URL-decoded `_csrf_token` cookie); keep cookies for session-only routes;
   delete the token on Sign out. Falls back to cookies if Griffith refuses.
2. **Studio backup route** (#6): if `sessionless_launch` is refused, open the
   tool the way a browser does (`/courses/:id/external_tools/retrieve?url=…`)
   and reuse the existing LTI form parser.
3. **Search inside documents** (#42): text of PDFs, slides and Word files into
   the search index; OCR for scanned PDFs (Vision on the Mac, optional on
   Windows/Linux); only new or changed files.

## Phase 2: lectures and media

Done so far (2026-12-01): audio-only lecture copies (#10, both apps); videos
recorded in the Canvas editor are now saved by the Windows/Linux app with
their captions (#14; it showed a link card before).

Next: **Mac captions for editor videos** (#14). The Mac app saves these
videos through the file pipeline, so when the page is written the file id is
already a local path; pass the attachment id through (the `isLocalVideo`
branch in `AssetPipeline.localize`) and fetch
`GET /api/v1/media_attachments/:id/media_tracks?include[]=content` there,
writing `<video stem>.<locale>.vtt` and `<track>`s via `Captions.videoElement`.

- On-device transcripts for lectures without captions, searchable (#11).
- Captions and best copy for videos recorded in the Canvas editor (#14).
- Audio-only copies of lectures (#10).
- Echo360 recordings (#8): the owner's archive has 21 Echo360 embeds, all in
  1029LHS Foundations of Academic Writing (checked 2026-12-01). Panopto,
  Kaltura and Zoom: none in the archive, so not built (#7, #9).
- Show video sizes before downloading (#13), a size limit (#20), a link card
  for skipped videos (#15).

## Phase 3: syncing and day-to-day use

- Automatic daily sync on the Mac (#25; Windows/Linux has `schedule`), a
  "Today" view (#26), notifications (#48), new-content badges (#49), a menu-bar
  / tray icon (#50).
- Free-space check on the Mac (#29), adaptive request speed (#19), downloads
  at once setting (#18), pause/resume/cancel per download (#17), live speed and
  time left (#51).
- Review screen before a sync with per-file states (#23), quick sync (#24),
  saved setups (#28), sync history (#30), exportable error list (#31).
- In-app update check against the releases page (#52).

## Phase 4: records and grades

- Class mean/low/high on the grades page (#32), grades CSV (#33), a
  deadlines-only calendar (#34), rubrics (#35), course grading scales and
  outcomes (#37), external links per course (#38), New Quizzes list (#36,
  probe at Griffith first).
- Inside the archive: what couldn't be saved and why (#39), a manifest with
  file hashes (#40), unpacked teacher zips (#41).

## Phase 5: study tools and organising

- Markdown copies of pages (#47), slides and Word to PDF (#45).
- Your own course groups (#53), one course as a zip (#54), rename and reorder
  modules in your copy (#55), a course timeline on Windows/Linux (#56; the Mac
  has one).
- Signing in from your own browser (extension #2, cookies.txt #3), for schools
  whose sign-in page refuses to load in an app window.

## Not doing

- AI features (owner's decision, 2026-12-01): the AI study pack (#44), search
  by meaning (#43), and a connector for Claude or ChatGPT (#46).

- QR-code sign-in (#4): only at schools with that system; not Griffith.
- Panopto, Kaltura, Zoom (#7, #9): none in the owner's courses.
- Moodle/WordPress export, Gemini sorting or transcripts (uploads course
  content to Google), remote-controlled-browser scraping, Telegram, a
  terminal-only interface.
