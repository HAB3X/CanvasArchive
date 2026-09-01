# CanvasArchive — status & handoff

The Swift package **builds clean end-to-end** — `CanvasArchiveCore` +
`CanvasArchiveApp`, 57 source files, Swift 6 language mode with
`-strict-concurrency=complete`, **0 errors / 0 warnings** on Xcode 26 / Swift
6.3 (macOS 26 SDK). `swift test` passes.

```bash
cd CanvasArchive
swift build     # Build complete!
swift test      # 4 tests, 1 suite, passed
```

## What compiles and is reviewed

| Subsystem | Files | Notes |
|---|---|---|
| **Networking/** | `LinkHeaderParser`, `RateLimiter` (actor), `RedirectStripper`, `CanvasDTOs`, `CanvasAPIClient`, `Keychain` | RFC 5988 pagination, token-bucket throttle + backoff, S3/CDN `Authorization`-strip on cross-origin 302, Keychain PAT storage |
| **Assets/** | `HTMLParsing`, `CanvasReferenceResolver`, `MathAssetInjector`, `YouTubeAndMediaDetector`, `ExternalToolCards`, `AssetPipeline` (actor), `VideoLocalizer` | byte-preserving HTML rewrite, `$CANVAS_OBJECT_REFERENCE$` resolution, offline KaTeX/MathJax injection, YouTube link-vs-localize, `.webloc` shortcuts |
| **Storage/** | `FilenameSanitizer`, `SecurityScopedBookmarkStore` (+ `BookmarkedDirectory` actor), `ArchiveLayout` | 255-byte-safe sanitize, security-scoped bookmarks, deterministic on-disk scheme |
| **Search/** | `SQLiteFTS5` (actor), `FTS5Index` (actor), `Spotlight` | FTS5 `bm25` + `snippet`, optional Core Spotlight |
| **Export/** | `StaticSiteExporter` | zero-dependency `index.html` tree, `file://`-safe |
| **Sync/** | `IncrementalSyncEngine` (actor), `SyncPlan`, `ContentHasher`, `RetentionPolicy`, `SyncErrors`, `CanvasDTO+SyncBridge` | plan/diff → fetch → localize → download → index; never hard-deletes |
| **App/** | 28 SwiftUI files | Dashboard → CourseHome → viewers → FTS search → Settings (incl. YouTube download-vs-link toggle) |

## Reconciliation done this pass

1. Package floor → macOS 15 / iOS 18 (`#Index`/`#Unique` need WWDC24 SwiftData).
2. `import SwiftData` added to `SyncErrors.swift`, `RetentionPolicy.swift`.
3. Removed the duplicate `CanvasTabDTO` from the sync engine (canonical one is in
   `CanvasDTOs.swift`).
4. **`CanvasDTO+SyncBridge.swift`** — new: computed aliases bridging the DTO
   property names the sync engine's projection assumed (`contentID`→`contentId`,
   `pageID`→`pageId`, `folderID`→`folderId`, `parentFolderID`→`parentFolderId`,
   `htmlURL`→`htmlUrl`, `authorName`→`userName`, `fullURL`→`fullUrl`, `uuid`→
   `md5`) plus `updatedAt` shims for the resources Canvas doesn't stamp
   (`/courses`, `/modules`, `/modules/:id/items`) and `CanvasCodableValue`
   scalar extraction for `rubric_assessment` blobs.
5. `IncrementalSyncEngine.fetchCourseGraph` — `CanvasID` → `Int` via `.int`,
   optional-string call args defaulted.

## Known limitations / next steps

- **`updated_at` change detection is content-hash-only** for course / module /
  module-item / assignment / discussion records (see bridge comment). Promote
  `updated_at` to real `CodingKeys` on `CanvasAssignmentDTO` /
  `CanvasDiscussionTopicDTO` when time allows — Canvas does send it for those.
- **`DiscoveredAssetRef.plannedRelativePath` is course-dir-relative**;
  `LocalAsset.relativePath` is archive-root-relative. The sync engine's asset
  persistence must remap: `layout.relativePath(for: courseDir.appending(path:
  ref.plannedRelativePath))` — skip for `.stylesheet`/`.script` (already
  archive-root-relative vendor refs).
- **Vendor payload** — `Sources/CanvasArchiveCore/Resources/vendor/` has only
  `viewer.css` / `viewer.js`. Run `./…/vendor/fetch-vendor.sh` to pull pinned
  KaTeX 0.16.11 + MathJax 3.2.2; `ArchiveLayout.installVendorAssets` throws
  `vendorPayloadMissing` until then (by design).
- **Not yet run against a live Canvas.** No integration test exists — needs a
  Personal Access Token (institution-issued) or an OAuth2 developer key.
  Correctness of pagination edge cases, S3 redirects, lock transitions, HTML
  rewriting on real course content, and the video pipeline is unverified.
- **App entry point** — `CanvasArchiveApp.swift` is `@main` in the library
  target. To ship, host it from the Xcode app target (below).

## Xcode wiring (`Canva Copy.xcodeproj`)

`MACOSX_DEPLOYMENT_TARGET 10.14 → 15.0`, `IPHONEOS_DEPLOYMENT_TARGET 15.0 →
18.0`, `SWIFT_VERSION 5.0 → 6.0`, `SWIFT_STRICT_CONCURRENCY = complete`. Add
`CanvasArchive/` as a local package, link `CanvasArchiveApp`, replace the
storyboard entry point with the SwiftUI `@main`. Entitlements list in
`README.md` §6.
