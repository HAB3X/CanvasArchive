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

Not re-verified against a live Canvas in the 2026-10 pass (no credentials were
available unattended). An offline archive exists at
`~/Documents/Offline_University_Archive` and `~/canvas_archive`, but whether it
was produced by this Swift app or an earlier tool has not been confirmed.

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

- **Studio video download is not verified end to end.** The parsing is tested
  against synthetic payloads only; no live Canvas was reachable in the pass that
  added the new endpoints. Run `studio-probe` on a real embed's media id and, if
  Canvas returns a shape `StudioMediaSources` doesn't know, add a fixture and a
  case. Some Studio media is only reachable through the LTI launch (the
  `instructuremedia.com` host) and may not be downloadable with a Canvas token.
- **Discussion replies show embedded images as `[image]` markers** (the files
  are still listed as assets). Inline images/math would need a web view per
  entry or an attributed-string image attachment pass.
- **Xcode shell.** `Canva Copy.xcodeproj` is still the empty template; the app is
  built via `build-app.sh` / `swift run`. Wiring it as a local package and a
  proper signed app target is manual work (`README.md` §6 lists entitlements).
- **Module / course / module-item records** have no `updated_at` in the Canvas
  API; their change detection is content-hash-only by design.
- **`DiscoveredAssetRef.plannedRelativePath` is course-dir-relative** while
  `LocalAsset.relativePath` is archive-root-relative; the sync engine remaps
  (skip for `.stylesheet`/`.script` vendor refs).
- Vendor payload (KaTeX 0.16.11 / MathJax 3.2.2) is present under
  `Sources/CanvasArchiveCore/Resources/vendor/`; re-run `fetch-vendor.sh` to
  refresh it.
