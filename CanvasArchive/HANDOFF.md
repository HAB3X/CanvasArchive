# CanvasArchive — build handoff

56 Swift files (~15.7k LOC) across `CanvasArchiveCore` + `CanvasArchiveApp`,
written by 5 parallel agents against the frozen contracts in
`Sources/CanvasArchiveCore/CoreContracts.swift`. Each subsystem type-checks in
isolation under Swift 6 `-strict-concurrency=complete`. The package does **not**
yet link end-to-end. This file is the exact remaining work.

## Verified done (compiles in isolation, reviewed)

- **Networking/** — `LinkHeaderParser`, `TokenBucketRateLimiter` (actor),
  `AuthStrippingSessionDelegate` (S3/CDN header strip), `CanvasDTOs`
  (+ `CanvasDTO.*` short-name namespace, `CanvasJSON.decoder()`, `CanvasID`,
  `StreamingSHA256`), `CanvasAPIClient`.
- **Storage/** — `FilenameSanitizer`, `SecurityScopedBookmarkStore`
  (+ `BookmarkedDirectory` actor), `ArchiveLayout`.
- **Search/** — `SQLiteConnection` (actor), `FTS5Index` (actor), `Spotlight`.
- **Export/** — `StaticSiteExporter` (+ `ArchiveSnapshot` DTO family).
- **Assets/** — `HTMLParsing`, `CanvasReferenceResolver`, `MathAssetInjector`,
  `YouTubeAndMediaDetector`, `ExternalToolCards`, `AssetPipeline` (actor),
  `VideoLocalizer`.

## Reconciliation queue (do in order)

### 1. DONE — platform floor
`Package.swift` bumped to macOS 15 / iOS 18 (required by `#Index`/`#Unique`).

### 2. Sync engine has unimplemented private methods
`Sync/IncrementalSyncEngine.swift` calls `buildCoursePlan`, `syncCourse`,
`applyCourseResult`, `applyRetention` and a `FailureEntry` type that were never
written (agent was stopped mid-file). Also `SyncErrors.swift` /
`RetentionPolicy.swift` reference `PersistentIdentifier` without
`import SwiftData`. Fastest path:
- add `import SwiftData` to both files;
- either implement the four methods (each is ~1 phase of the `run(plan:)`
  pipeline described in `README.md` §5) or stub them to `throw
  SyncError.notImplemented` so the module links, then fill in against a live
  Canvas token.
- define `FailureEntry` in `SyncErrors.swift` (`struct FailureEntry: Codable,
  Sendable { var kind: String; var canvasKey: String; var message: String }`)
  and make `FailureLedger` collect `[FailureEntry]`.

### 3. Asset path base mismatch
`DiscoveredAssetRef.plannedRelativePath` from `AssetPipeline` is
**course-directory-relative**; `LocalAsset.relativePath` is
**archive-root-relative**. In the sync engine, when persisting a `LocalAsset`
from a ref, remap once:
`layout.relativePath(for: courseDir.appending(path: ref.plannedRelativePath))`.
The `vendor/katex/*` refs are already archive-root-relative — skip the remap when
`ref.kind == .stylesheet || ref.kind == .script`.

### 4. DTO field-name check
The sync engine was written against assumed `CanvasDTO.*` camelCase field names.
Diff them against `Networking/CanvasDTOs.swift` (the DTO agent used
`CodingKeys` + `CanvasID` for ids — e.g. `id` is `CanvasID`, not `Int`; call
`.int` to narrow). Grep the sync files for `CanvasDTO.` and fix the accessors.

### 5. Vendor payload
`Sources/CanvasArchiveCore/Resources/vendor/` currently has only
`viewer.css` / `viewer.js` / `VENDOR.md` / `fetch-vendor.sh`. Run
`./Sources/CanvasArchiveCore/Resources/vendor/fetch-vendor.sh` to pull pinned
KaTeX 0.16.11 + MathJax 3.2.2. Until then `ArchiveLayout.installVendorAssets`
throws `vendorPayloadMissing` (by design).

### 6. App target
`CanvasArchiveApp/` (28 files) was scaffolded by the stopped agent — all view
files exist. Build `CanvasArchiveCore` green first, then `swift build` the app
target and fix SwiftUI/SwiftData `@MainActor` isolation errors. The agent's
notes on Core initializer assumptions were not captured (stopped before report)
— expect a few `AppEnvironment` / `SyncCoordinator` init-signature fixups.

## Build

```bash
cd CanvasArchive
swift build --target CanvasArchiveCore   # fix items 2–4 until this is green
./Sources/CanvasArchiveCore/Resources/vendor/fetch-vendor.sh
swift build                              # then the app target
swift test
```

## Xcode wiring (`Canva Copy.xcodeproj`)

`MACOSX_DEPLOYMENT_TARGET 10.14 → 15.0`, `IPHONEOS_DEPLOYMENT_TARGET 15.0 →
18.0`, `SWIFT_VERSION 5.0 → 6.0`, `SWIFT_STRICT_CONCURRENCY = complete`. Add
`CanvasArchive/` as a local package, link `CanvasArchiveApp`, replace the
storyboard entry point with the SwiftUI `@main`. Entitlements list in
`README.md` §6.
