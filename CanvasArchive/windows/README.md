# CanvasArchive — Windows / Linux / macOS port (Python)

A cross-platform port of the Swift `CanvasArchiveCore` engine. The Swift app
depends on SwiftUI, SwiftData, Keychain and WKWebView, none of which exist on
Windows or Linux, so the engine is being re-implemented in Python rather than
compiled. Python was chosen because it runs the same on all three OSes, packages
with PyInstaller, and `sqlite3` ships FTS5.

> Status: **foundation only.** The pure and network layers are ported and
> tested. There is no sync engine, UI or installer yet, and nothing here has
> been run against a real Canvas.

## Port map

| Swift (`Sources/CanvasArchiveCore/…`) | Python (`canvasarchive/…`) | Status |
|---|---|---|
| `Storage/FilenameSanitizer.swift` | `sanitize.py` | done, tested |
| `Networking/LinkHeaderParser.swift` | `link_header.py` | done, tested |
| `Networking/RateLimiter.swift` | `ratelimit.py` | done, tested |
| `Networking/CanvasAPIClient.swift` + `RedirectStripper.swift` | `client.py` | done, tested (mock transport) |
| `Assets/StudioMediaSources.swift` | `studio_sources.py` | done, tested |
| `Networking/Keychain.swift` / `CanvasAuthentication.swift` | `credentials.py` | done (keyring) |
| `canvasarchive-cli` | `cli.py` (`login`, `logout`, `courses`, `studio-probe`) | done |
| *(Windows MAX_PATH)* | `fsutil.py` | done, tested |
| `Storage/ArchiveLayout.swift` | `layout.py` | done, tested |
| `Assets/CanvasAssetHosts.swift` | `asset_hosts.py` | done, tested |
| `Sync/ContentHasher.swift` | `content_hasher.py` | done, tested |
| `Assets/HTMLParsing.swift` | `html_scan.py` | done, tested (+ cp1252 mojibake repair) |
| `Networking/CanvasDTOs.swift` | — | todo (plain dicts for now) |
| `Assets/CanvasReferenceResolver.swift` (+ `PathSanitizer`, `DefaultPathPlanner`) | `references.py` | done, tested |
| `Assets/YouTubeAndMediaDetector.swift`, `ExternalToolCards.swift`, `AssetPipeline.swift` | — | todo |
| `Models/*` (SwiftData) | — | todo (plain `sqlite3`) |
| `Search/FTS5Index.swift` | — | todo (`sqlite3` FTS5) |
| `Sync/IncrementalSyncEngine.swift` (2,600 lines) | — | todo |
| `Export/StaticSiteExporter.swift` | — | todo |
| SwiftUI app | — | todo (see below) |

## Run

```bash
cd windows
python -m venv .venv && . .venv/bin/activate      # Windows: .venv\Scripts\activate
pip install -e ".[dev]"
pytest
canvasarchive login          # token entry is hidden; stored in the OS credential store
canvasarchive courses
```

Credential store: Windows Credential Manager, macOS Keychain, Linux Secret
Service. On a headless Linux box with none, set `CANVAS_BASE_URL` and
`CANVAS_TOKEN` instead.

## Cross-platform notes

- **Filenames:** `sanitize.py` must stay byte-identical to the Swift sanitizer so
  an archive moves between OSes unchanged. It already bans Windows-reserved
  characters and device names everywhere. Grapheme clustering is approximated
  (no stdlib segmenter), which only matters for the 255-byte truncation edge.
- **Long paths:** Windows' 260-character limit is the biggest real risk for a
  deeply nested archive. Use `fsutil.long_path()` for every filesystem call on
  Windows (or enable `LongPathsEnabled`).
- **Case:** archive names are compared case-insensitively (`unique_name`), so
  Linux's case-sensitive filesystems do not diverge from Windows/macOS.
- **Video:** yt-dlp is a Python package/binary on all three platforms; the Swift
  `VideoLocalizer` shell-out ports directly.

## UI options (not started)

1. **Local web UI** (FastAPI/Flask serving the existing static-site export plus a
   small sync/settings page, opened in the default browser) — least code, works
   everywhere, no GUI toolkit.
2. **Qt (PySide6)** — a real desktop app, heavier to package.
3. **Tauri/Electron shell** around option 1.

Option 1 is the recommended first step.

## What is deliberately not verified

No Windows or Linux machine was available when this was written; `tests/` pass
on macOS only. The GitHub Actions workflow at `.github/workflows/python-port.yml`
runs the suite on Windows, Linux and macOS so the first push shows real results.

## Licensing

Written from the project's own Swift sources. `../../Ref/Canvas-Downloader-main`
is GPLv3; no code from it was used, and none should be copied in unless this
project is also released under GPLv3.
