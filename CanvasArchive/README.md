# CanvasArchive

A native macOS / iOS app (Swift 6, SwiftUI, SwiftData) that turns a student's
Canvas LMS enrolment into a **100% self-contained offline archive**: a single
portable folder that opens in the app *or* in any web browser with no server and
no network.

> Status: architecture + engine scaffold. The Swift Package `CanvasArchive/`
> holds the reusable core (`CanvasArchiveCore`) and the SwiftUI viewer
> (`CanvasArchiveApp`). The existing `Canva Copy.xcodeproj` is the app/extension
> shell — see [Xcode integration](#xcode-integration).

---

## 1. System architecture

```
┌──────────────────────────────────────────────────────────────────────┐
│                         CanvasArchiveApp (SwiftUI)                    │
│  Dashboard ─▶ CourseHome ─▶ Module/Assignment/Files/… ─▶ Viewers      │
│  SyncCoordinator (@MainActor @Observable)   SearchModel   SettingsView│
└───────────────▲───────────────────────────────────────▲──────────────┘
                │ Sendable DTOs / PersistentIdentifier   │ SearchHit
┌───────────────┴───────────────────────────────────────┴──────────────┐
│                         CanvasArchiveCore                            │
│                                                                      │
│  IncrementalSyncEngine (actor) ── orchestrates one SyncRun           │
│     │            │              │               │                    │
│     ▼            ▼              ▼               ▼                     │
│  CanvasAPIClient  AssetPipeline   ArchiveLayout   FTS5Index          │
│  (CanvasAPIProviding)  (actor,     (ArchiveLayout  (actor,           │
│   • RFC 5988 Link       AssetPipelining)  Providing) FullTextIndexing)│
│   • token bucket +      • HTMLParsing      • dir scheme  • SQLite    │
│     backoff (actor)     • CanvasReference  • Security-     FTS5      │
│   • Keychain token        Resolver          Scoped        bm25 +    │
│   • AuthStripping       • MathAssetInjector  Bookmarks    snippet   │
│     redirect delegate   • YouTube/Media    • Filename              │
│   • background URLSession  Detector          Sanitizer             │
│                         • ExternalToolCards                        │
│                         • VideoLocalizer (yt-dlp, macOS)           │
│                                                                    │
│  SwiftData ModelContainer  ◀── the relational index, stored        │
│                                 INSIDE the archive folder          │
└──────────────────────────────────────────────────────────────────────┘
                                │
                                ▼
              <archive-root>/  ── the portable artifact (§4)
              StaticSiteExporter writes index.html here
```

### Concurrency model (Swift 6, `-strict-concurrency=complete`)

| Component | Isolation | Rationale |
|---|---|---|
| `TokenBucketRateLimiter` | `actor` | mutable bucket state shared by every request |
| `CanvasAPIClient` | `final class`, `Sendable` | immutable deps; `URLSession` is thread-safe |
| `AuthStrippingSessionDelegate` | `NSObject`, `@unchecked Sendable` + lock | `URLSession` delegate must be a class; guarded flag |
| `AssetPipeline` | `actor` | bounded download concurrency, dedupe set |
| `ArchiveLayout` | `struct`, `Sendable` | pure path math; `BookmarkedDirectory` actor holds the open security scope |
| `FTS5Index` / `SQLiteConnection` | `actor` | SQLite handle is not `Sendable` |
| `IncrementalSyncEngine` | `actor` | owns a background `ModelContext` (not `Sendable`) |
| SwiftUI view models | `@MainActor @Observable` | |

**Rule:** a SwiftData `@Model` never crosses a concurrency boundary. Screens pass
`PersistentIdentifier`; the engine maps DTOs ⇆ models only on its own actor.

---

## 2. Data schema (SwiftData)

One `ModelContainer` per archive, stored at `<archive-root>/archive.sqlite`
(`CanvasArchiveSchema.container(at:)`). Full definitions in
[`Sources/CanvasArchiveCore/Models/Models.swift`](Sources/CanvasArchiveCore/Models/Models.swift).

| Entity | Key fields | Relationships |
|---|---|---|
| **Archive** | `canvasBaseURL`, `accountLabel`, `exportBookmark: Data?`, `mediaPreferencesData` | → `courses` (cascade), → `syncRuns` |
| **Course** | `canvasID` (unique per archive), `courseCode`, `term`, `syllabusBodyHTML/LocalPath`, `defaultView`, `selectedForSync`, `syncMetaData`, `mediaOverrideData: Data?` | → tabs, modules, pages, assignments, discussions, announcements, fileTree, placeholders |
| **CourseTab** | `canvasID` (`"modules"`, `"context_external_tool_1234"`), `isHidden`, `isUnused`, `externalURL` | → course |
| **Module** | `canvasID`, `position`, `unlockAt`, `requireSequentialProgress`, `completedState` | → items (cascade) |
| **ModuleItem** | `kindRaw` (`Page`/`Assignment`/`File`/…), `contentID`, `pageURLSlug`, `externalURL`, `completionRequirement`, `completed` | → module, → `lockStatus` |
| **Page** | `urlSlug` (unique per course), `bodyHTML`, `localPath`, `isFrontPage` | → course, assets, lockStatus |
| **Assignment** | `canvasID`, `descriptionHTML/localPath`, `dueAt`, `lockAt`, `unlockAt`, `pointsPossible`, `submissionTypes` | → submission, rubric, assets, lockStatus |
| **Submission** | `workflowState`, `score`, `grade`, `gradedAt`, `bodyHTML`, `attempt`, `late`, `excused` | → assignment, → `attachments` (student's own uploads) |
| **RubricCriterion** | `descriptionText`, `points`, `earnedPoints`, `earnedComments` | → assignment |
| **DiscussionTopic** | `messageHTML/localPath`, `authorName`, `postedAt`, `lockedForUser` | → course, → entries (recursive), assets |
| **DiscussionEntry** | `parentID`, `depth`, `authorName`, `messageHTML`, `createdAt` | → topic, assets |
| **Announcement** | `messageHTML/localPath`, `authorName`, `postedAt` | → course, assets |
| **FileNode** | `isFolder`, `parentCanvasID`, `fullPath`, `contentType`, `sizeBytes`, `lockedForUser`, `unlockAt`, `hiddenForUser` | → course, → `asset`, → lockStatus |
| **LocalAsset** | `originRole`, `sourceURL`, `relativePath` (unique), `sha256`, `etag`, `downloadState`, `revision`, `supersedesRelativePath`, `isPresignedRedirect` | owned by whatever referenced it |
| **LockStatus** | `lockedForUser`, `lockExplanation`, `unlockAt`, `lockAt`, `lockInfoJSON` | shared, normalized |
| **ExternalPlaceholder** | `vendorRaw` (gradescope/panopto/…), `launchURL`, `weblocRelativePath` | → course |
| **SyncRun** | `startedAt`/`finishedAt`, `courseCanvasIDs`, `itemsDiscovered/Updated`, `bytesDownloaded`, `requestCount`, `throttleWaitSeconds`, `failureSummaryJSON`, `wasCancelled` | → archive |

### Embedded value types

- **`SyncMeta`** (inline on most records) — incremental-sync state machine:
  `pending → fresh | updated | failed`, plus `orphaned`. Carries
  `canvasUpdatedAt`, `etag`, `contentHash` (SHA-256 of canonicalized content),
  `revision` (bumped on every real change), `lastError`.
- **`MediaPreferences`** — `youtube: .embedLinkOnly | .downloadAndLocalize`,
  `externalTools`, `maxVideoHeight`, `ytdlpHelperPath`, `keepSupersededRevisions`.
  Lives on `Archive`; optionally overridden per `Course` (`mediaOverrideData`).

### Full-text search

Separate SQLite DB at `<archive-root>/search.sqlite`, FTS5 virtual table
`docs(doc_id, course_id, kind, title, body, deeplink)` with
`tokenize='porter unicode61 remove_diacritics 2'`, ranked by `bm25(docs)`,
snippets via `snippet(docs, …)`. `CoreSpotlightIndexer` is an optional secondary
`FullTextIndexing` conformance for system-wide search. HTML is stripped to plain
text before indexing.

---

## 3. Canvas API engine

[`Sources/CanvasArchiveCore/Networking/`](Sources/CanvasArchiveCore/Networking/) —
conforms to `CanvasAPIProviding` in
[`CoreContracts.swift`](Sources/CanvasArchiveCore/CoreContracts.swift).

- **Auth** — Personal Access Token in the Keychain
  (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
  optional `SecAccessControl(.userPresence)` for Touch ID / Optic ID). The token
  is never written to SwiftData — only its stable account key. Base URL +
  account key = `CanvasEnvironment`.
- **Endpoint discovery** — `/api/v1/courses` with
  `include[]=syllabus_body&include[]=term&state[]=available&state[]=completed`,
  then per course: `/tabs`, `/modules?include[]=content_details`, `/pages`,
  `/assignments?include[]=submission,all_dates,rubric_assessment`, `/submissions`,
  `/discussion_topics` (announcements = `is_announcement:true` subset), `/files`,
  `/folders`.
- **RFC 5988 pagination** — `LinkHeaderParser` reads the `Link` response header
  (`rel="next"`, `rel="last"`, …). `all(_:as:)` follows `next` until exhausted;
  no query-param guessing.
- **Rate limiting** — `TokenBucketRateLimiter` (actor) watches
  `X-Rate-Limit-Remaining` and `X-Request-Cost`; sleeps proactively under a
  low-water mark. `403 Rate Limit Exceeded` / `429` → exponential backoff with
  jitter, honoring `Retry-After`.
- **S3 / CDN redirect stripping** — `AuthStrippingSessionDelegate` implements
  `urlSession(_:task:willPerformHTTPRedirection:…)`: when `/files/:id/download`
  `302`s to a non-Canvas host (`*.amazonaws.com`, `*.cloudfront.net`,
  Cloudflare R2, `instructure-uploads`), it **removes `Authorization` and
  `Cookie`** from the follow-up request so the pre-signed URL isn't rejected for
  a signature/auth mismatch. Same-host redirects keep the bearer token.
- **Downloads** — background-capable `URLSession`; streams to disk while
  computing SHA-256; captures final `ETag` + `Content-Type`; conditional
  `If-None-Match` → `304` short-circuits unchanged files.

---

## 4. Archive on-disk layout (the portable artifact)

Written under a user-selected directory held by a **security-scoped bookmark**
(`Archive.exportBookmark`). See `ArchiveLayout`.

```
<archive-root>/
  archive.sqlite            SwiftData relational index (travels with the folder)
  search.sqlite             FTS5 index
  .vendor-version           install marker
  vendor/                   katex/  mathjax/  viewer.css  viewer.js   (offline math + chrome)
  index.html                StaticSiteExporter entry — open in ANY browser
  assets/                   style.css  nav.js   (export chrome, file:// safe)
  courses/
    <SANITIZED_COURSECODE>-<canvasID>/
      course.html           per-course static nav (modules, syllabus, …)
      syllabus/index.html
      pages/<slug>.html
      assignments/<id>-<slug>.html
      announcements/<id>-<slug>.html
      discussions/<id>-<slug>.html
      files/<original Canvas folder path>/<sanitized filename>
      media/<localized-video>.mp4
      media/shortcuts/<tool>.webloc | .url        (external LTI / DRM)
```

- **Filename sanitization** (`FilenameSanitizer`) — strips `/ \ : ? * | " < >`
  and control chars, handles reserved Windows device names, NFC-normalizes,
  truncates to ≤ 255 **bytes** preserving the extension and appending a short
  content hash when it has to cut. Per-component; collisions resolved with
  ` (2)` suffixes.
- **HTML rewriting** (`CanvasReferenceResolver` + `HTMLParsing`) — every
  `src`/`href` is repointed to an archive-relative path. Handles
  `/files/:id/download?verifier=…`, `/courses/:id/pages/:slug`,
  `$CANVAS_OBJECT_REFERENCE$/…`, `$WIKI_REFERENCE$/…`, `$IMS-CC-FILEBASE$/…`,
  and absolute Canvas-host URLs.
- **Math** (`MathAssetInjector`) — detects `\( … \)`, `\[ … \]`, `$$ … $$`,
  Canvas `equation_image` `<img>` → injects local KaTeX (CSS+JS+auto-render) into
  `<head>`, MathJax as fallback. Fully offline.
- **YouTube / media** (`YouTubeAndMediaDetector` + user toggle):
  1. *Embed / link only* — keep the responsive `<iframe>`, add `loading="lazy"`
     and a visible fallback link.
  2. *Download & localize* — `VideoLocalizer` (bundled/user `yt-dlp`, macOS)
     saves an `.mp4`; the `<iframe>` becomes `<video controls>` pointing at the
     local file.
- **External LTI / DRM** (Gradescope, EdStem, Panopto, Perusall, Zoom, …) —
  native placeholder card spliced into the HTML + a `.webloc` / `.url` shortcut
  under `media/shortcuts/`.

---

## 5. Incremental sync engine

[`Sources/CanvasArchiveCore/Sync/`](Sources/CanvasArchiveCore/Sync/) —
`actor IncrementalSyncEngine`.

1. `discoverCourses()` → student picks courses (`Course.selectedForSync`).
2. `plan(courseCanvasIDs:)` → **read-only** `SyncPlanSummary`: per item, compares
   fetched `updated_at` / `ETag` / content hash against local `SyncMeta` and
   emits a `SyncAction`:

   | Local state | Remote | Action |
   |---|---|---|
   | absent | present | `create` |
   | `updated_at` newer OR hash differs | present | `updateRevision` (keep prior file as `supersedesRelativePath`) |
   | unchanged | present | `unchanged` |
   | any | `locked_for_user` flips / `unlock_at` passes | `relock` (update `LockStatus`, no re-download) |
   | present | absent from fetch | `orphan` (mark `SyncMeta.orphaned`, **never hard-delete**) |
   | `failed` last run | present | `retryFailed` |

3. `run(plan:cancellation:)` → phases `discovering → fetchingMetadata →
   localizingHTML → downloadingAssets → localizingVideos → indexing → exporting →
   done`, reported via `SyncProgressReporting`. Per-course fan-out with
   `withThrowingTaskGroup` (bounded width ~3); cooperative cancellation
   (`SyncCancellationToken` + `Task.checkCancellation()`) at every await.
   Non-fatal per-item errors go to a `FailureLedger` → `SyncRun.failureSummaryJSON`.

**Retention stance:** the archive only ever grows. Superseded revisions are kept
on disk (`RetentionPolicy` can prune to last-N when the user opts in). A missing
file on disk resets that `LocalAsset` to `.planned` for the next run.

---

## 6. Build & run

```bash
cd CanvasArchive
./Sources/CanvasArchiveCore/Resources/vendor/fetch-vendor.sh   # one-time: pull pinned KaTeX/MathJax
swift build
swift test
```

Requires Xcode 16 / Swift 6, macOS 15+ SDK. SwiftData's `#Index` / `#Unique`
schema macros (WWDC24) need macOS 15 / iOS 18 — that is the package floor.

### Xcode integration

The template project (`Canva Copy.xcodeproj`) currently targets macOS 10.14 /
iOS 15 / Swift 5 — too old for this design. To wire the package in:

1. Bump deployment targets to **macOS 15.0 / iOS 18.0**, `SWIFT_VERSION = 6.0`,
   `SWIFT_STRICT_CONCURRENCY = complete`.
2. Add `CanvasArchive/` as a local Swift Package (File ▸ Add Package
   Dependencies ▸ Add Local).
3. App target: link `CanvasArchiveApp` (which re-exports `CanvasArchiveCore`).
   Replace the storyboard/`ViewController` entry point with
   `CanvasArchiveApp.CanvasArchiveApp` (`@main`), or keep an `NSApplication`
   shell that hosts the SwiftUI `RootView`.
4. Safari Web Extension (`Shared (Extension)/`) is the optional companion:
   `content.js` posts the current Canvas page's cookies/URL to the app via the
   native messaging host (`SafariWebExtensionHandler`) to bootstrap an OAuth
   WebKit session as an alternative to the Personal Access Token.

### Entitlements (App Sandbox)

| Entitlement | Why |
|---|---|
| `com.apple.security.app-sandbox` | required |
| `com.apple.security.network.client` | Canvas API + asset downloads |
| `com.apple.security.files.user-selected.read-write` | export directory picker |
| `com.apple.security.files.bookmarks.app-scope` | persist the export bookmark |
| `keychain-access-groups` | token storage |
| `com.apple.security.files.user-selected.executable` | **only** if using a user-provided `yt-dlp` for video localization (macOS). Prefer bundling a helper in `Contents/Helpers/` to avoid this. |

iOS has no `Process`/`yt-dlp` — `VideoLocalizer` there is `DisabledVideoLocalizer`
and the YouTube toggle is forced to *Embed / link only*.

---

## 7. Module map

| Path | Contents |
|---|---|
| `Sources/CanvasArchiveCore/CoreContracts.swift` | protocol + value-type surface all subsystems build against |
| `Sources/CanvasArchiveCore/Models/` | SwiftData schema, `SyncMeta`, `MediaPreferences` |
| `Sources/CanvasArchiveCore/Networking/` | `CanvasAPIClient`, `LinkHeaderParser`, `RateLimiter`, `RedirectStripper`, `CanvasDTOs`, `Keychain` |
| `Sources/CanvasArchiveCore/Assets/` | `AssetPipeline` (actor), `HTMLParsing`, `CanvasReferenceResolver`, `MathAssetInjector`, `YouTubeAndMediaDetector`, `ExternalToolCards`, `VideoLocalizer` |
| `Sources/CanvasArchiveCore/Storage/` | `FilenameSanitizer`, `SecurityScopedBookmarkStore`, `ArchiveLayout` |
| `Sources/CanvasArchiveCore/Search/` | `SQLiteFTS5`, `FTS5Index`, `CoreSpotlightIndexer` |
| `Sources/CanvasArchiveCore/Sync/` | `IncrementalSyncEngine`, `SyncPlan`, `ContentHasher`, `RetentionPolicy`, `SyncErrors` |
| `Sources/CanvasArchiveCore/Export/` | `StaticSiteExporter` |
| `Sources/CanvasArchiveApp/` | SwiftUI: `App/`, `Dashboard/`, `Course/`, `Viewers/`, `Search/`, `Settings/` |
| `Sources/CanvasArchiveCore/Resources/vendor/` | offline KaTeX/MathJax/viewer payload bundled as `Bundle.module` (see `VENDOR.md`) |
