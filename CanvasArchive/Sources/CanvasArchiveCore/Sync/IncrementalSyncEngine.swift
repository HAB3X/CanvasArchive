//
//  IncrementalSyncEngine.swift
//  CanvasArchiveCore
//
//  The engine that ties Canvas → asset pipeline → SwiftData → search together
//  and only does the work that actually changed since last time.
//
//  ## Incremental-diff reasoning
//
//  Every syncable record carries a `SyncMeta` (state machine + `etag` +
//  `contentHash` + `canvasUpdatedAt` + `revision`). On each run the engine
//  fetches current Canvas metadata, computes a stable `ContentHasher`
//  signature over the *raw* body/fields, and runs `SyncDiff.decide` (see the
//  decision table in `SyncPlan.swift`). The signature is what makes this
//  incremental rather than "re-download everything": Canvas bumps `updated_at`
//  constantly for reasons that never change the content a student reads, so
//  timestamp diffing alone re-does the whole archive every run. Hash first,
//  timestamp + size only as a fallback when no hash is available on either
//  side (mirrors the Python `sync_manager.py::_is_canvas_newer`).
//
//  ## "Never hard-delete" retention stance
//
//  Canvas removing an item is not a delete on our side. The engine flips
//  `SyncMeta.state` to `.orphaned` and drops only the *search* rows so stale
//  hits don't surface; the HTML and asset bytes stay on disk untouched. The
//  only file that is ever moved is a superseded revision, and only when
//  `MediaPreferences.keepSupersededRevisions` is set — it is relocated with a
//  `.rN` infix (see `RetentionPolicy.supersededRelativePath`), never removed.
//
//  ## Concurrency model (Swift 6, strict)
//
//  `IncrementalSyncEngine` is an `actor`. Its `ModelContext` is created inside
//  the actor and never escapes it; no `@Model` instance ever crosses a
//  concurrency boundary. Per-course work fans out through
//  `withThrowingTaskGroup` at a bounded width — those tasks only touch the
//  `Sendable` protocol surfaces (`CanvasAPIProviding`, `AssetPipelining`,
//  `ArchiveLayoutProviding`) and return plain `Sendable` draft structs. The
//  actor then applies every SwiftData write serially on its own context.
//  `Task.checkCancellation()` and the `SyncCancellationToken` are checked at
//  every phase boundary and inside every loop.
//

import Foundation
import SwiftData
import os

// MARK: - SyncCancellationToken

/// Cooperative, thread-safe cancel flag shared between the caller (a Cancel
/// button) and the engine. `@unchecked Sendable`: the single `Bool` is guarded
/// by an `NSLock`.
public final class SyncCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    public func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
    }

    /// Throws `CancellationError` if `cancel()` has been called.
    public func throwIfCancelled() throws {
        if isCancelled { throw CancellationError() }
    }
}

/// Structured-concurrency cancellation *and* the explicit token, in one call.
@inline(__always)
func syncCheckpoint(_ token: SyncCancellationToken) throws {
    try Task.checkCancellation()
    try token.throwIfCancelled()
}

// MARK: - Run options & summary

public struct RunOptions: Sendable {
    /// Max courses fetched/localized/downloaded in parallel.
    public var maxConcurrentCourses: Int
    /// If more than this many per-item failures accumulate, `run` throws
    /// `SyncError.partialFailure` after persisting everything that worked.
    /// `nil` = never fail the run for per-item errors.
    public var failFastThreshold: Int?
    /// A `SyncPlanSummary` older than this is rejected by `run`.
    public var planMaxAge: TimeInterval
    /// Media settings for this run only (e.g. the video quality chosen when
    /// starting a download); `nil` uses the engine's archive defaults.
    public var media: MediaPreferences?

    public init(maxConcurrentCourses: Int = 3,
                failFastThreshold: Int? = nil,
                planMaxAge: TimeInterval = 900,
                media: MediaPreferences? = nil) {
        self.maxConcurrentCourses = max(1, maxConcurrentCourses)
        self.failFastThreshold = failFastThreshold
        self.planMaxAge = planMaxAge
        self.media = media
    }

    public static let `default` = RunOptions()
}

/// `Sendable` snapshot of the persisted `SyncRun` row. Returned instead of the
/// `@Model` (which cannot cross the actor boundary under strict concurrency);
/// the row itself is persisted and its identifier is carried here.
public struct SyncRunSummary: Sendable {
    public var syncRunID: PersistentIdentifier?
    public var startedAt: Date
    public var finishedAt: Date
    public var courseCanvasIDs: [Int]
    public var itemsDiscovered: Int
    public var itemsUpdated: Int
    public var bytesDownloaded: Int64
    public var requestCount: Int
    public var throttleWaitSeconds: Double
    public var wasCancelled: Bool
    public var failureSummaryJSON: String?
    public var failures: [FailureEntry]
    /// Linked items Canvas refused or no longer has; not failures.
    public var unavailable: [FailureEntry] = []
    /// Files the student had edited when a new version came: kept beside it.
    public var keptEdits: [FailureEntry] = []
}

// MARK: - IncrementalSyncEngine

public actor IncrementalSyncEngine {

    // MARK: Dependencies (all Sendable, immutable)

    private let api: any CanvasAPIProviding
    /// The same connection as `api`; says whether Canvas has signed us out.
    private let signInWatch: SignInWatchingAPI
    private let pipeline: any AssetPipelining
    private let layout: any ArchiveLayoutProviding
    private let index: any FullTextIndexing
    private let container: ModelContainer
    private let progress: (any SyncProgressReporting)?
    private let media: MediaPreferences

    // MARK: Actor-isolated state (never escapes)

    /// The one context every write goes through. Autosave off — the engine
    /// saves explicitly at well-defined points.
    private let context: ModelContext

    // MARK: Init

    public init(api: any CanvasAPIProviding,
                pipeline: any AssetPipelining,
                layout: any ArchiveLayoutProviding,
                index: any FullTextIndexing,
                container: ModelContainer,
                progress: (any SyncProgressReporting)? = nil,
                media: MediaPreferences) {
        signInWatch = SignInWatchingAPI(api)
        self.api = signInWatch
        self.pipeline = pipeline
        self.layout = layout
        self.index = index
        self.container = container
        self.progress = progress
        self.media = media
        let ctx = ModelContext(container)
        ctx.autosaveEnabled = false
        self.context = ctx
    }

    // MARK: - Public API: discover

    /// List every course the token can see. `CanvasRequest.courses()` already
    /// appends `include[]=syllabus_body`, `include[]=term`, and the
    /// `state[]=available|completed` filter.
    ///
    /// - Assumes `CanvasDTO.Course` is `Decodable & Sendable`.
    public func discoverCourses() async throws -> [CanvasDTO.Course] {
        try Task.checkCancellation()
        await report(.discovering, detail: "Listing courses")
        return try await api.all(CanvasRequest.courses(), as: CanvasDTO.Course.self)
    }

    // MARK: - Public API: plan (read-only)

    /// Compute the diff for the given courses without writing anything to disk
    /// or mutating a persistent record. Uses a throwaway `ModelContext` for
    /// reads only.
    ///
    /// List-level metadata drives the comparison. Assignment / discussion /
    /// announcement list payloads normally carry the body, so a real content
    /// hash is computed for those; the pages list does *not* carry bodies, so
    /// pages are compared on `updated_at` alone at plan time (the body hash is
    /// still computed and stored during `run`).
    public func plan(courseCanvasIDs: [Int],
                     options: RunOptions = .default) async throws -> SyncPlanSummary {
        try Task.checkCancellation()
        await report(.fetchingMetadata, detail: "Planning \(courseCanvasIDs.count) course(s)")

        let scratch = ModelContext(container)
        var coursePlans: [CoursePlan] = []

        for courseID in courseCanvasIDs {
            try Task.checkCancellation()
            let prior = readPriorState(courseCanvasID: courseID, in: scratch)
            let plan = try await buildCoursePlan(courseID: courseID, prior: prior)
            // A plan built from refusals would list the whole course as removed.
            if signInWatch.signedOut { throw SyncError.signInExpired }
            coursePlans.append(plan)
        }

        let total = coursePlans.reduce(Int64(0)) { $0 + $1.downloadEstimate }
        return SyncPlanSummary(plans: coursePlans, totalDownloadsEstimate: total)
    }

    // MARK: - Public API: run

    /// Execute an approved plan. Persists a `SyncRun`, updates
    /// `Archive.lastSyncedAt` and every touched `Course.syncMeta`, and returns
    /// a `Sendable` summary.
    ///
    /// Cancellation persists whatever completed, marks the `SyncRun`
    /// `wasCancelled`, and returns the summary (does not throw
    /// `CancellationError`).
    public func run(plan: SyncPlanSummary,
                    cancellation: SyncCancellationToken,
                    options: RunOptions = .default) async throws -> SyncRunSummary {

        guard plan.isFresh(maxAge: options.planMaxAge) else {
            throw SyncError.planRejected(reason: "plan generated \(plan.generatedAt) is older than \(Int(options.planMaxAge))s")
        }
        var rootIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: layout.root.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw SyncError.storageUnavailable(path: layout.root.path)
        }
        try Self.checkFreeSpace(needed: plan.totalDownloadsEstimate, at: layout.root)

        let courseIDs = plan.courseCanvasIDs
        let runMedia = options.media ?? media
        let requestsAtStart = await api.rateLimit.requestsSent
        let ledger = FailureLedger()
        let startedAt = Date.now

        // Persist the SyncRun row up front so a crash mid-run still leaves a trace.
        let archive = try fetchArchive()
        let runRow = SyncRun(courseCanvasIDs: courseIDs)
        runRow.archive = archive
        context.insert(runRow)
        try saveContext("insert SyncRun")
        let runRowID = runRow.persistentModelID

        try? syncCheckpoint(cancellation)
        await report(.discovering, detail: "Starting sync of \(courseIDs.count) course(s)")

        // Snapshot local state for every course before fanning out.
        var priors: [Int: CoursePriorState] = [:]
        for id in courseIDs {
            priors[id] = readPriorState(courseCanvasID: id, in: context)
        }

        // Fan out — bounded width, Sendable results only. Each course's result
        // is applied to the store and *committed* the moment it lands, rather
        // than batched after the whole group finishes: on a multi-course sync
        // the courses that finish first become browsable (pages open, files
        // openable) while the rest are still downloading.
        var cancelled = false
        var orphanDocIDs: [String] = []
        var allIndexDocs: [IndexDocument] = []
        var totalBytes: Int64 = 0
        var itemsDiscovered = 0
        var itemsUpdated = 0
        var coursesApplied = 0
        var coursesRefusedSignIn = 0
        let courseCount = max(1, courseIDs.count)

        do {
            try await withThrowingTaskGroup(of: CourseSyncResult.self) { group in
                var it = courseIDs.makeIterator()
                var inFlight = 0
                while inFlight < options.maxConcurrentCourses, let id = it.next() {
                    let prior = priors[id] ?? CoursePriorState(courseCanvasID: id)
                    group.addTask { await self.syncCourse(courseID: id, prior: prior, media: runMedia, ledger: ledger, cancellation: cancellation) }
                    inFlight += 1
                }
                while let result = try await group.next() {
                    inFlight -= 1

                    // Once Canvas has signed us out, this course and any still
                    // running were fetched from refusals: save none of them.
                    // Courses saved before the sign-out stay.
                    if signInWatch.signedOut { throw SyncError.signInExpired }

                    // Apply + commit this course now — unless Canvas didn't return it.
                    coursesApplied += 1
                    if result.skipped {
                        if result.signInRefused { coursesRefusedSignIn += 1 }
                    } else {
                        let prior = priors[result.courseCanvasID] ?? CoursePriorState(courseCanvasID: result.courseCanvasID)
                        let applied = applyCourseResult(result, into: archive, prior: prior, ledger: ledger)
                        orphanDocIDs.append(contentsOf: applied.orphanedIndexIDs)
                        allIndexDocs.append(contentsOf: applied.indexDocs)
                        totalBytes += applied.bytesDownloaded
                        itemsDiscovered += applied.itemsDiscovered
                        itemsUpdated += applied.itemsUpdated
                        do { try saveContext("apply course \(result.courseCanvasID)") }
                        catch { await ledger.record(kind: "persist", canvasKey: String(result.courseCanvasID),
                                                    phase: .fetchingMetadata, error: error) }
                    }
                    await report(.fetchingMetadata, courseID: result.courseCanvasID,
                                 completed: coursesApplied, total: courseCount,
                                 detail: "\(coursesApplied)/\(courseCount) courses saved")

                    if let id = it.next() {
                        let prior = priors[id] ?? CoursePriorState(courseCanvasID: id)
                        group.addTask { await self.syncCourse(courseID: id, prior: prior, media: runMedia, ledger: ledger, cancellation: cancellation) }
                        inFlight += 1
                    }
                }
            }
        } catch is CancellationError {
            cancelled = true
        } catch let e as SyncError {
            throw e
        } catch {
            // A course task threw something non-fatal it failed to catch: record
            // and carry on with whatever completed.
            await ledger.record(kind: "course", canvasKey: "*", phase: .fetchingMetadata, error: error)
            cancelled = cancellation.isCancelled
        }

        try saveContext("apply course results")

        // Indexing phase.
        if !cancelled, !cancellation.isCancelled { await syncInbox(ledger: ledger) }
        if !cancelled, !cancellation.isCancelled {
            let documents = await documentIndexChanges(cancellation: cancellation)
            allIndexDocs.append(contentsOf: documents.add)
            orphanDocIDs.append(contentsOf: documents.remove)
        }

        await report(.indexing, detail: "Updating search index (\(allIndexDocs.count) docs, \(orphanDocIDs.count) removed)")
        if !allIndexDocs.isEmpty {
            do { try await index.upsert(allIndexDocs) }
            catch { await ledger.record(kind: "index", canvasKey: "upsert", phase: .indexing, error: error) }
        }
        if !orphanDocIDs.isEmpty {
            do { try await index.delete(ids: orphanDocIDs) }
            catch { await ledger.record(kind: "index", canvasKey: "delete", phase: .indexing, error: error) }
        }

        // Retention: prune superseded revisions only if policy asks; verify on disk.
        applyRetention()

        // Finalize.
        let finishedAt = Date.now
        let failures = await ledger.all()
        writeArchiveRecords(failures: failures, unavailable: await ledger.unavailable(), skipped: await ledger.skipped())
        let summaryJSON = await ledger.serialized()
        let rate = await api.rateLimit

        if let row = self[runRowID] {
            row.finishedAt = finishedAt
            row.itemsDiscovered = itemsDiscovered
            row.itemsUpdated = itemsUpdated
            row.bytesDownloaded = totalBytes
            row.requestCount = rate.requestsSent - requestsAtStart
            row.throttleWaitSeconds = rate.retryAfter ?? 0
            row.failureSummaryJSON = summaryJSON
            row.wasCancelled = cancelled
        }
        archive.lastSyncedAt = finishedAt
        try saveContext("finalize SyncRun")

        let summary = SyncRunSummary(
            syncRunID: runRowID,
            startedAt: startedAt,
            finishedAt: finishedAt,
            courseCanvasIDs: courseIDs,
            itemsDiscovered: itemsDiscovered,
            itemsUpdated: itemsUpdated,
            bytesDownloaded: totalBytes,
            requestCount: rate.requestsSent - requestsAtStart,
            throttleWaitSeconds: rate.retryAfter ?? 0,
            wasCancelled: cancelled,
            failureSummaryJSON: summaryJSON,
            failures: failures,
            unavailable: await ledger.unavailable(),
            keptEdits: await ledger.keptEdits()
        )

        if let threshold = options.failFastThreshold, failures.count > threshold, !cancelled {
            throw SyncError.partialFailure(entries: failures, summaryJSON: summaryJSON)
        }
        if !courseIDs.isEmpty, coursesRefusedSignIn == courseIDs.count { throw SyncError.signInExpired }
        // Signed out after the courses were saved (during the Inbox): they stay,
        // but the person must still hear that the sync didn't finish.
        if signInWatch.signedOut { throw SyncError.signInExpired }
        return summary
    }

    // MARK: - Public API: verify on disk

    /// Reconcile every `LocalAsset` row against the bytes actually present.
    /// Rows whose file is missing (or resolves outside the archive root) are
    /// set back to `.planned` so the next `run` re-fetches them. Missing bytes
    /// are never treated as a delete.
    @discardableResult
    public func verifyOnDisk() throws -> Int {
        let assets = try context.fetch(FetchDescriptor<LocalAsset>())
        let checks = assets.map {
            RetentionPolicy.DiskCheck(id: $0.persistentModelID,
                                      relativePath: $0.relativePath,
                                      expectedState: $0.downloadState)
        }
        let needsRedownload = Set(
            RetentionPolicy.rowsNeedingRedownload(checks, root: layout.root)
        )
        var flipped = 0
        for asset in assets where needsRedownload.contains(asset.persistentModelID) {
            if asset.downloadState != .planned {
                asset.downloadState = .planned
                asset.lastError = "file missing on disk at verify time"
                flipped += 1
            }
        }
        if flipped > 0 { try saveContext("verifyOnDisk") }
        return flipped
    }
}

// =============================================================================
// MARK: - Sendable draft / result types
//
// Everything that crosses the per-course TaskGroup boundary is one of these:
// plain value types, no @Model, no ModelContext. The actor turns them into
// SwiftData rows afterwards.
// =============================================================================

/// One localized HTML section that has already been written to disk by the
/// course task; the actor only needs to reconcile the row + revision.
struct HTMLSectionDraft: Sendable {
    var kind: String                 // "syllabus" | "page" | "assignment" | "announcement" | "discussion"
    var canvasKey: String            // slug or numeric id, as text
    var canvasID: Int?
    var title: String
    var rawBodyHash: String?         // ContentHasher.hashHTML over the *raw* body
    var etag: String?
    var updatedAt: Date?
    var localRelativePath: String?   // nil when the task skipped the write (unchanged)
    var wroteFile: Bool
    var plainText: String
    var deepLinkPath: String
    var lockedForUser: Bool
    var unlockAt: Date?
    var lockAt: Date?
    var lockExplanation: String?
    var authorName: String?
    var postedAt: Date?
}

struct PageDraft: Sendable {
    var slug: String
    var canvasID: Int?
    var isFrontPage: Bool
    var editedAt: Date?
    var section: HTMLSectionDraft
}

struct AssignmentDraft: Sendable {
    var canvasID: Int
    var name: String
    var dueAt: Date?
    var lockAt: Date?
    var unlockAt: Date?
    var pointsPossible: Double?
    var submissionTypes: [String]
    var htmlURL: String?
    var section: HTMLSectionDraft
    var submission: SubmissionDraft?
    var rubric: [RubricCriterionDraft]
    var assignmentGroupCanvasID: Int?
    var classStatistics: CanvasScoreStatisticsDTO?
}

struct AnnouncementDraft: Sendable {
    var canvasID: Int
    var section: HTMLSectionDraft
}

struct DiscussionEntryDraft: Sendable {
    var canvasID: Int
    var parentID: Int?
    var authorName: String?
    var messageHTML: String?
    var createdAt: Date?
    var updatedAt: Date?
    var depth: Int
    var attachments: [AttachmentRaw] = []
}

struct DiscussionDraft: Sendable {
    var canvasID: Int
    var lockedForUser: Bool
    var entries: [DiscussionEntryDraft]
    var section: HTMLSectionDraft
}

struct SubmissionDraft: Sendable {
    var canvasID: Int?
    var submittedAt: Date?
    var workflowState: String?
    var score: Double?
    var grade: String?
    var gradedAt: Date?
    var bodyHTML: String?
    var submissionType: String?
    var attempt: Int?
    var late: Bool
    var excused: Bool
    var attachmentRefs: [DiscoveredAssetRef]
    var comments: [SubmissionCommentDraft]
    /// Submitted files DocViewer can render, which may carry marker annotations.
    var annotatable: [AnnotatableFile] = []
}

/// A submitted file and its DocViewer `preview_url` (made absolute).
struct AnnotatableFile: Sendable {
    var canvasID: Int
    var name: String
    var previewURL: String

    /// `submissions/feedback/<id>-<name> (marked).pdf`, next to the marker's own files.
    var plannedRelativePath: String {
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        return "submissions/feedback/\(canvasID)-\(FileNaming.safeStem(stem)) (marked).pdf"
    }
}

struct SubmissionCommentDraft: Sendable {
    var canvasID: Int?
    var authorName: String?
    var comment: String
    var createdAt: Date?
}

struct RubricCriterionDraft: Sendable {
    var canvasID: String
    var descriptionText: String
    var longDescription: String?
    var points: Double
    var earnedPoints: Double?
    var earnedComments: String?
    var position: Int
}

struct ModuleDraft: Sendable {
    var canvasID: Int
    var name: String
    var position: Int
    var unlockAt: Date?
    var requireSequentialProgress: Bool
    var publishedState: Bool
    var completedState: String?
    var updatedAt: Date?
    var contentHash: String?
    var items: [ModuleItemDraft]
}

struct ModuleItemDraft: Sendable {
    var canvasID: Int
    var title: String
    var position: Int
    var indent: Int
    var kindRaw: String
    var contentID: Int?
    var pageURLSlug: String?
    var externalURL: String?
    var completionRequirement: String?
    var completed: Bool
    var updatedAt: Date?
    var contentHash: String?
    var lockedForUser: Bool
    var unlockAt: Date?
    var lockAt: Date?
    var lockExplanation: String?
}

struct TabDraft: Sendable {
    var canvasID: String
    var label: String
    var position: Int
    var isHidden: Bool
    var isUnused: Bool
    var externalURL: String?
}

struct FolderDraft: Sendable {
    var canvasID: Int
    var name: String
    var parentCanvasID: Int?
    var fullPath: String
    var updatedAt: Date?
    var lockedForUser: Bool
    var hiddenForUser: Bool
    var unlockAt: Date?
    var lockAt: Date?
}

struct FileDraft: Sendable {
    var canvasID: Int
    var name: String                 // preferred on-disk name (display_name w/ ext)
    var parentCanvasID: Int?
    var fullPath: String
    var contentType: String?
    var sizeBytes: Int64
    var canvasUpdatedAt: Date?
    var canvasURL: String?
    var lockedForUser: Bool
    var hiddenForUser: Bool
    var unlockAt: Date?
    var lockAt: Date?
    var md5: String?
    var plannedRelativePath: String
    var verdict: SyncAction           // create / updateRevision / unchanged / relock / orphan / retryFailed
    var reason: String
}

struct AssetOutcome: Sendable {
    var relativePath: String
    var sourceURL: String?
    var canvasFileID: Int?
    var originRole: LocalAsset.OriginRole
    var sha256: String?
    var etag: String?
    var mimeType: String?
    var bytes: Int64
    var state: LocalAsset.DownloadState
    var lastError: String?
    var isPresignedRedirect: Bool
    var canvasUpdatedAt: Date?
    /// Set when the engine copied the prior live file aside before this
    /// download so the previous revision is preserved. `apply` records it on
    /// `LocalAsset.supersedesRelativePath` and bumps `revision`.
    var supersedesRelativePath: String?
}

struct PlaceholderDraft: Sendable {
    var canvasID: String
    var vendor: ExternalPlaceholder.Vendor
    var title: String
    var launchURL: String
    var contextDescription: String?
    var weblocRelativePath: String?
}

/// Whole-course output of one TaskGroup child.
struct CourseSyncResult: Sendable {
    var courseCanvasID: Int
    var accountName: String? = nil
    /// The course's letter-grade bands, when students may see them (nil: unknown).
    var gradingScale: [GradingBand]? = nil
    var name: String
    var courseCode: String
    var term: String?
    var defaultView: String?
    var startAt: Date?
    var endAt: Date?
    var courseUpdatedAt: Date?
    var courseContentHash: String?
    var bannerRelativePath: String?

    var syllabus: HTMLSectionDraft?
    var tabs: [TabDraft]
    var modules: [ModuleDraft]
    var pages: [PageDraft]
    var assignments: [AssignmentDraft]
    var assignmentGroups: [AssignmentGroupRaw]
    var announcements: [AnnouncementDraft]
    var discussions: [DiscussionDraft]
    var folders: [FolderDraft]
    var files: [FileDraft]
    var assetOutcomes: [AssetOutcome]
    var placeholders: [PlaceholderDraft]
    var bytesDownloaded: Int64
    var perItemFailures: [FailureEntry]

    /// Canvas keys actually seen this run, per kind — used to compute orphans.
    var seenKeys: [String: Set<String>]

    /// Canvas did not return the course: apply nothing (no rename, no folder).
    var skipped = false
    var signInRefused = false

    static func skipped(courseID: Int, signInRefused: Bool) -> CourseSyncResult {
        CourseSyncResult(courseCanvasID: courseID, name: "", courseCode: "",
                         tabs: [], modules: [], pages: [], assignments: [], assignmentGroups: [],
                         announcements: [], discussions: [], folders: [], files: [],
                         assetOutcomes: [], placeholders: [], bytesDownloaded: 0,
                         perItemFailures: [], seenKeys: [:], skipped: true, signInRefused: signInRefused)
    }
}

// =============================================================================
// MARK: - Prior-state snapshot (read once, on the actor)
// =============================================================================

struct EntityPrior: Sendable {
    var exists: Bool = false
    var state: SyncMeta.State = .pending
    var canvasUpdatedAt: Date?
    var etag: String?
    var contentHash: String?
    var revision: Int = 0
    var localPath: String?
    var sizeBytes: Int64?
    var lockedForUser: Bool = false
    var unlockAt: Date?
    var lockAt: Date?

    func local() -> SyncDiff.Local {
        SyncDiff.Local(exists: exists, state: state, canvasUpdatedAt: canvasUpdatedAt,
                       etag: etag, contentHash: contentHash, revision: revision,
                       lockedForUser: lockedForUser, unlockAt: unlockAt, lockAt: lockAt)
    }
}

struct AssetPrior: Sendable {
    var relativePath: String
    var sha256: String?
    var etag: String?
    var revision: Int
    var downloadState: LocalAsset.DownloadState
}

struct CoursePriorState: Sendable {
    var courseCanvasID: Int
    /// The course's name as last saved, for labelling when Canvas doesn't answer.
    var courseName: String?
    var pages: [String: EntityPrior] = [:]
    var assignments: [Int: EntityPrior] = [:]
    var announcements: [Int: EntityPrior] = [:]
    var discussions: [Int: EntityPrior] = [:]
    var modules: [Int: EntityPrior] = [:]
    var moduleItems: [Int: EntityPrior] = [:]
    var fileNodes: [Int: EntityPrior] = [:]
    var syllabus: EntityPrior?
    var assetsByPath: [String: AssetPrior] = [:]
}

// =============================================================================
// MARK: - Tiny helpers
// =============================================================================

/// Minimal HTML → plain-text for the search index body. The pipeline already
/// produced clean HTML; this just removes tags + collapses whitespace.
enum HTMLStripper {
    static func plainText(from html: String) -> String {
        var s = html
        s = replace(#"<script[\s\S]*?</script>"#, s, "")
        s = replace(#"<style[\s\S]*?</style>"#, s, "")
        s = replace(#"<br\s*/?>"#, s, "\n")
        s = replace(#"</(p|div|li|h[1-6]|tr)>"#, s, "\n")
        s = replace(#"<[^>]+>"#, s, " ")
        s = s.replacingOccurrences(of: "&nbsp;", with: " ")
             .replacingOccurrences(of: "&amp;", with: "&")
             .replacingOccurrences(of: "&lt;", with: "<")
             .replacingOccurrences(of: "&gt;", with: ">")
             .replacingOccurrences(of: "&#39;", with: "'")
             .replacingOccurrences(of: "&quot;", with: "\"")
        s = replace(#"[ \t]{2,}"#, s, " ")
        s = replace(#"\n{3,}"#, s, "\n\n")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func replace(_ p: String, _ i: String, _ t: String) -> String {
        guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { return i }
        return re.stringByReplacingMatches(in: i, range: NSRange(i.startIndex..., in: i), withTemplate: t)
    }
}

enum FileNaming {
    /// Sanitize a title/slug into a filesystem-safe stem.
    static func safeStem(_ raw: String, fallback: String = "untitled") -> String {
        let bad = CharacterSet(charactersIn: "/\\?%*:|\"<>\u{0}").union(.controlCharacters)
        let cleaned = raw.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = cleaned.replacingOccurrences(of: "  ", with: " ")
        return collapsed.isEmpty ? fallback : String(collapsed.prefix(120))
    }
}

/// Guess the placeholder vendor from a launch URL host.
func externalVendor(for urlString: String) -> ExternalPlaceholder.Vendor {
    let host = URL(string: urlString)?.host?.lowercased() ?? urlString.lowercased()
    if host.contains("youtube") || host.contains("youtu.be") { return .youtube }
    if host.contains("panopto") { return .panopto }
    if host.contains("gradescope") { return .gradescope }
    if host.contains("zoom.us") { return .zoom }
    if host.contains("edstem") || host.contains("edstem.org") { return .edstem }
    if host.contains("perusall") { return .perusall }
    return .genericLTI
}

// =============================================================================
// MARK: - Private: progress, persistence, decoding
// =============================================================================

extension IncrementalSyncEngine {

    /// Nonisolated so per-course tasks can report too. `progress` is an
    /// immutable `Sendable` `let`.
    nonisolated func report(_ phase: SyncProgress.Phase,
                            courseID: Int? = nil,
                            completed: Int = 0,
                            total: Int = 0,
                            detail: String = "",
                            bytes: Int64 = 0) async {
        await progress?.report(
            SyncProgress(phase: phase, courseCanvasID: courseID,
                         unitsCompleted: completed, unitsTotal: total,
                         detail: detail, bytesDownloaded: bytes)
        )
    }

    func fetchArchive() throws -> Archive {
        do {
            if let a = try context.fetch(FetchDescriptor<Archive>()).first { return a }
        } catch {
            throw SyncError.containerError("fetch Archive: \(error)")
        }
        throw SyncError.containerError("no Archive row in container")
    }

    func saveContext(_ label: String) throws {
        guard context.hasChanges else { return }
        do { try context.save() }
        catch { throw SyncError.containerError("\(label): \(error)") }
    }

    subscript(id: PersistentIdentifier) -> SyncRun? {
        context.model(for: id) as? SyncRun
    }

    /// A fresh decoder per call: `JSONDecoder` is not `Sendable`, and the call
    /// volume here (a handful of `data(for:)` bodies per course) makes a shared
    /// instance not worth the concurrency ceremony.
    nonisolated func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let c = try dec.singleValueContainer()
            if let s = try? c.decode(String.self) {
                if let parsed = Self.parseISO(s) { return parsed }
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "unparseable date '\(s)'")
            }
            let n = try c.decode(Double.self)
            return Date(timeIntervalSince1970: n)
        }
        return d
    }

    nonisolated static func parseISO(_ s: String) -> Date? {
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: s) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: s) { return d }
        let dateOnly = DateFormatter()
        dateOnly.calendar = Calendar(identifier: .iso8601)
        dateOnly.locale = Locale(identifier: "en_US_POSIX")
        dateOnly.timeZone = TimeZone(identifier: "UTC")
        dateOnly.dateFormat = "yyyy-MM-dd"
        return dateOnly.date(from: s)
    }

    /// Wrap a fallible endpoint call: a failure becomes a non-fatal per-item
    /// entry in the ledger and a `nil` return. The course task keeps going and
    /// returns whatever it managed to gather — one dead discussion never aborts
    /// a run (see `tests/test_discussion_resolve.py` in the Python reference).
    /// Cancellation is observed at the next explicit `cancellation.isCancelled`
    /// checkpoint in `syncCourse`, not here.
    nonisolated func guarded<T>(_ kind: String,
                                _ key: String,
                                _ phase: SyncProgress.Phase,
                                _ ledger: FailureLedger,
                                _ op: () async throws -> T) async -> T? {
        do {
            return try await op()
        } catch is CancellationError {
            return nil
        } catch {
            await ledger.record(kind: kind, canvasKey: key, phase: phase, error: error)
            return nil
        }
    }

    private static let log = Logger(subsystem: "app.canvasarchive", category: "sync")

    /// `guarded` for a course's list endpoints (Pages, Files) that institutions
    /// can hide from students: Griffith answers 404 "That page has been disabled
    /// for this course" and 403 "user not authorised". Every item those lists
    /// would show is fetched by id from module items and links, so a hidden list
    /// is logged, not counted as a failure. Any other error still is.
    nonisolated func guardedList<T>(_ kind: String,
                                    _ key: String,
                                    _ ledger: FailureLedger,
                                    _ op: () async throws -> T) async -> T? {
        do {
            return try await op()
        } catch CanvasAPIError.http(let status, let url, _) where status == 403 || status == 404 {
            Self.log.notice("\(kind, privacy: .public) list hidden from students (HTTP \(status)): \(url.path, privacy: .public); using items found by id")
            return nil
        } catch {
            return await guarded(kind, key, .fetchingMetadata, ledger) { throw error }
        }
    }
}

// =============================================================================
// MARK: - Free space
// =============================================================================

extension IncrementalSyncEngine {
    /// Room kept free beyond the planned downloads (the store, the index, and
    /// sizes Canvas reports low).
    static let freeSpaceMargin: Int64 = 200_000_000

    /// Refuses a run whose planned downloads won't fit, before anything changes.
    /// Same rule as the Windows/Linux port (5% more than planned, plus 200 MB).
    static func checkFreeSpace(needed: Int64, at folder: URL,
                               available: (URL) -> Int64? = IncrementalSyncEngine.availableBytes) throws {
        guard needed > 0, let free = available(folder) else { return }
        let required = Int64(Double(needed) * 1.05) + freeSpaceMargin
        if free < required { throw SyncError.notEnoughSpace(needed: needed, available: free) }
    }

    static func availableBytes(at folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

// =============================================================================
// MARK: - Private: files written into the archive after a sync
// =============================================================================

extension IncrementalSyncEngine {

    /// `manifest.csv` and `not-saved.csv` at the archive root, and teacher zips
    /// unpacked beside themselves (ArchiveRecords). Best effort: a write that
    /// fails is logged; the sync itself already succeeded.
    func writeArchiveRecords(failures: [FailureEntry], unavailable: [FailureEntry], skipped: [FailureEntry]) {
        let assets = ((try? context.fetch(FetchDescriptor<LocalAsset>())) ?? []).filter { $0.downloadState == .complete }
        for asset in assets where asset.relativePath.lowercased().hasSuffix(".zip") {
            if let sha = asset.sha256 {
                ArchiveRecords.unpack(layout.root.appendingPathComponent(asset.relativePath), version: sha)
            }
        }
        if media.saveMarkdownCopies {
            for course in (try? context.fetch(FetchDescriptor<Course>())) ?? [] {
                MarkdownCopy.writeCopies(courseDir: layout.courseDirectory(courseCode: course.courseCode, canvasID: course.canvasID),
                                         layout: layout)
            }
        }
        let files = assets.map { ArchiveRecords.SavedFile(path: $0.relativePath, bytes: $0.sizeBytes,
                                                          sha256: $0.sha256, savedAt: $0.lastDownloadedAt) }
        for (name, text) in [("manifest.csv", ArchiveRecords.manifest(files)),
                             ("not-saved.csv", ArchiveRecords.notSaved(failures: failures, unavailable: unavailable,
                                                                       skipped: skipped))] {
            do { try Data(text.utf8).write(to: layout.root.appendingPathComponent(name), options: .atomic) }
            catch { Self.log.error("couldn't write \(name, privacy: .public): \(error.localizedDescription, privacy: .public)") }
        }
    }
}

// =============================================================================
// MARK: - Private: words inside downloaded documents
// =============================================================================

extension IncrementalSyncEngine {

    /// Search entries for the text of downloaded PDF, Word and PowerPoint
    /// files. An entry's id carries the file's SHA-256, so a file is read once
    /// per version: on the first sync after this was added (every saved file),
    /// then only when it is new or changed. Entries for versions no longer on
    /// disk are removed.
    func documentIndexChanges(cancellation: SyncCancellationToken) async -> (add: [IndexDocument], remove: [String]) {
        let indexed = (try? await index.indexedIDs(withPrefix: "file:")) ?? []
        let assets = (try? context.fetch(FetchDescriptor<LocalAsset>())) ?? []
        var current = Set<String>()
        var pending: [(id: String, asset: LocalAsset)] = []
        for asset in assets where asset.downloadState == .complete {
            guard let sha = asset.sha256, DocumentText.canRead(URL(fileURLWithPath: asset.relativePath)) else { continue }
            let id = "file:\(asset.relativePath)#\(sha.prefix(16))"
            current.insert(id)
            if !indexed.contains(id) { pending.append((id, asset)) }
        }
        var added: [IndexDocument] = []
        for (n, item) in pending.enumerated() {
            if cancellation.isCancelled { break }
            await report(.indexing, detail: "Reading documents for search (\(n + 1) of \(pending.count))")
            let url = layout.root.appendingPathComponent(item.asset.relativePath)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let name = url.lastPathComponent
            added.append(IndexDocument(id: item.id, courseCanvasID: Self.courseID(inArchivePath: item.asset.relativePath),
                                       kind: "file", title: name, body: name + "\n" + DocumentText.extract(url),
                                       deepLinkPath: item.asset.relativePath))
        }
        return (added, Array(indexed.subtracting(current)))
    }

    /// `courses/<folder>-<canvas id>/…` → the Canvas course id; 0 outside a course.
    static func courseID(inArchivePath path: String) -> Int {
        let parts = path.split(separator: "/")
        guard parts.count > 1, parts[0] == "courses", let last = parts[1].split(separator: "-").last else { return 0 }
        return Int(last) ?? 0
    }
}

// =============================================================================
// MARK: - Private: prior-state snapshot
// =============================================================================

extension IncrementalSyncEngine {

    /// Read the local graph for one course off the given context (the engine's
    /// own context for `run`, a scratch one for `plan`). Produces only
    /// `Sendable` value snapshots.
    func readPriorState(courseCanvasID: Int, in ctx: ModelContext) -> CoursePriorState {
        var state = CoursePriorState(courseCanvasID: courseCanvasID)

        let course = (try? ctx.fetch(FetchDescriptor<Course>()))?
            .first { $0.canvasID == courseCanvasID }

        if let course {
            state.courseName = course.name
            if course.syllabusBodyLocalPath != nil || course.syllabusBodyHTML != nil {
                let m = course.syncMeta
                state.syllabus = EntityPrior(
                    exists: true, state: m.state, canvasUpdatedAt: m.canvasUpdatedAt,
                    etag: m.etag, contentHash: m.contentHash, revision: m.revision,
                    localPath: course.syllabusBodyLocalPath
                )
            }
            for p in course.pages {
                state.pages[p.urlSlug] = prior(p.syncMeta, localPath: p.localPath, lock: p.lockStatus)
            }
            for a in course.assignments {
                state.assignments[a.canvasID] = prior(a.syncMeta, localPath: a.localPath, lock: a.lockStatus)
            }
            for an in course.announcements {
                state.announcements[an.canvasID] = prior(an.syncMeta, localPath: an.localPath, lock: nil)
            }
            for d in course.discussions {
                var p = prior(d.syncMeta, localPath: d.localPath, lock: nil)
                p.lockedForUser = d.lockedForUser
                state.discussions[d.canvasID] = p
            }
            for mod in course.modules {
                state.modules[mod.canvasID] = prior(mod.syncMeta, localPath: nil, lock: nil)
                for it in mod.items {
                    state.moduleItems[it.canvasID] = prior(it.syncMeta, localPath: nil, lock: it.lockStatus)
                }
            }
            for f in course.fileTree where !f.isFolder {
                var p = prior(f.asset.map { assetMeta(from: $0) } ?? SyncMeta(), localPath: f.asset?.relativePath, lock: f.lockStatus)
                p.exists = true
                p.canvasUpdatedAt = f.canvasUpdatedAt
                p.sizeBytes = f.sizeBytes
                p.contentHash = f.asset?.sha256
                p.etag = f.asset?.etag
                p.revision = f.asset?.revision ?? 0
                p.state = downloadStateToSyncState(f.asset?.downloadState)
                state.fileNodes[f.canvasID] = p
            }
        }

        if let assets = try? ctx.fetch(FetchDescriptor<LocalAsset>()) {
            for a in assets {
                state.assetsByPath[a.relativePath] = AssetPrior(
                    relativePath: a.relativePath, sha256: a.sha256, etag: a.etag,
                    revision: a.revision, downloadState: a.downloadState
                )
            }
        }
        return state
    }

    private func prior(_ m: SyncMeta, localPath: String?, lock: LockStatus?) -> EntityPrior {
        EntityPrior(
            exists: true, state: m.state, canvasUpdatedAt: m.canvasUpdatedAt,
            etag: m.etag, contentHash: m.contentHash, revision: m.revision,
            localPath: localPath,
            lockedForUser: lock?.lockedForUser ?? false,
            unlockAt: lock?.unlockAt, lockAt: lock?.lockAt
        )
    }

    private func assetMeta(from a: LocalAsset) -> SyncMeta {
        SyncMeta(state: .fresh, canvasUpdatedAt: a.lastDownloadedAt, lastFetchedAt: a.lastDownloadedAt,
                 etag: a.etag, contentHash: a.sha256, revision: a.revision)
    }

    private func downloadStateToSyncState(_ s: LocalAsset.DownloadState?) -> SyncMeta.State {
        switch s {
        case .complete: return .fresh
        case .failed: return .failed
        case .none: return .pending
        default: return .pending
        }
    }
}


// =============================================================================
// MARK: - Private: Canvas request helpers + local-only decode payloads
//
// The listed `CanvasDTO.*` types are owned by another agent. Two Canvas
// payloads have no listed DTO and are decoded here with minimal private
// structs (flagged in the hand-off notes): the course-navigation tabs list and
// the threaded discussion `/view`.
// =============================================================================

func canvasReq(_ path: String, _ query: [URLQueryItem] = []) -> CanvasRequest {
    CanvasRequest(path: path, query: query)
}
func canvasQ(_ name: String, _ value: String) -> URLQueryItem { URLQueryItem(name: name, value: value) }

// `CanvasTabDTO` is defined once, canonically, in Networking/CanvasDTOs.swift.
// (`.fullUrl` casing is bridged in CanvasDTO+SyncBridge.swift.)

/// `GET /api/v1/courses/:id/discussion_topics/:tid/view` — no `CanvasDTO`
/// equivalent. Only the reply tree is modelled.
struct DiscussionViewPayload: Decodable, Sendable {
    struct Node: Decodable, Sendable {
        var id: Int
        var parentId: Int?
        var userId: Int?
        var userName: String?
        var message: String?
        var createdAt: Date?
        var updatedAt: Date?
        var deleted: Bool?
        var replies: [Node]?
        var attachments: [CanvasFileDTO]?
        var attachment: CanvasFileDTO?

        enum CodingKeys: String, CodingKey {
            case id, message, replies, deleted, attachments, attachment
            case parentId = "parent_id"
            case userId = "user_id"
            case userName = "user_name"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
        }
    }
    var view: [Node]?
    var participants: [Participant]?

    struct Participant: Decodable, Sendable {
        var id: Int
        var displayName: String?
        enum CodingKeys: String, CodingKey { case id; case displayName = "display_name" }
    }
}

// =============================================================================
// MARK: - Private: raw course graph (shared by plan + run)
// =============================================================================

struct PageRaw: Sendable {
    var slug: String
    var canvasID: Int?
    var title: String
    var body: String?
    var updatedAt: Date?
    var frontPage: Bool
    var lockedForUser: Bool
    var unlockAt: Date?
    var lockAt: Date?
    var lockExplanation: String?
}

struct AssignmentRaw: Sendable {
    var canvasID: Int
    var name: String
    var description: String?
    var updatedAt: Date?
    var dueAt: Date?
    var lockAt: Date?
    var unlockAt: Date?
    var pointsPossible: Double?
    var submissionTypes: [String]
    var htmlURL: String?
    var lockedForUser: Bool
    var lockExplanation: String?
    var submission: SubmissionDraft?
    var rubric: [RubricCriterionDraft]
    var assignmentGroupCanvasID: Int?
    var classStatistics: CanvasScoreStatisticsDTO?
}

struct AssignmentGroupRaw: Sendable {
    var canvasID: Int
    var name: String
    var weightPercent: Double
    var position: Int
}

struct TopicRaw: Sendable {
    var canvasID: Int
    var title: String
    var message: String?
    var updatedAt: Date?
    var postedAt: Date?
    var isAnnouncement: Bool
    var lockedForUser: Bool
    var locked: Bool
    var unlockAt: Date?
    var lockAt: Date?
    var authorName: String?
    var attachments: [AttachmentRaw] = []
}

/// A file attached to an announcement, discussion or reply.
struct AttachmentRaw: Sendable, Equatable {
    var canvasID: Int
    var name: String

    init(canvasID: Int, name: String) {
        self.canvasID = canvasID
        self.name = name
    }

    init?(_ dto: CanvasFileDTO) {
        canvasID = dto.id.int
        name = dto.displayName ?? dto.filename ?? "attachment-\(dto.id.int)"
    }
}

struct FileRaw: Sendable {
    var canvasID: Int
    var name: String
    var folderId: Int?
    var contentType: String?
    var size: Int64
    var url: String?
    var updatedAt: Date?
    var lockedForUser: Bool
    var hiddenForUser: Bool
    var unlockAt: Date?
    var lockAt: Date?
    var md5: String?
}

struct CourseGraph: Sendable {
    /// False when Canvas did not return the course itself: nothing in the
    /// graph can be trusted, and the course must be left as it is on disk.
    var courseFetched = true
    /// The course was refused because the sign-in is no longer accepted.
    var signInRefused = false
    var accountName: String?
    var courseID: Int
    var name: String
    var courseCode: String
    var term: String?
    var defaultView: String?
    var startAt: Date?
    var endAt: Date?
    var courseUpdatedAt: Date?
    var syllabusBody: String?
    var imageDownloadURL: String?
    var tabs: [TabDraft]
    var modules: [ModuleDraft]
    var pages: [PageRaw]
    var assignments: [AssignmentRaw]
    var assignmentGroups: [AssignmentGroupRaw]
    var topics: [TopicRaw]
    var folders: [FolderDraft]
    var files: [FileRaw]
    var folderFullNames: [Int: String]
    var quizzes: [QuizRaw] = []
    var calendarEvents: [CanvasCalendarEventDTO] = []
    var gradingScale: [GradingBand]? = nil
    var groups: [GroupRaw] = []
    /// Linked files Canvas refused or no longer has; not downloaded.
    var unavailableFileIDs: Set<Int> = []
}

extension IncrementalSyncEngine {

    /// Fetch the metadata graph for one course. Pure network + decode, no
    /// localization, no downloads, no persistence — safe to run inside the
    /// per-course `TaskGroup` (all deps are `Sendable`).
    ///
    /// `withPageBodies` fetches each wiki page's body via `data(for:)`; `plan`
    /// leaves it off (the pages list carries no body) and `run` turns it on.
    nonisolated func fetchCourseGraph(courseID: Int,
                                      withPageBodies: Bool,
                                      ledger: FailureLedger,
                                      cancellation: SyncCancellationToken) async -> CourseGraph {
        let key = String(courseID)

        // --- course root (data(for:) so syllabus_body is always present) ---
        var name = key, code = key
        var term: String?, defaultView: String?
        var startAt: Date?, endAt: Date?, courseUpdatedAt: Date?, syllabus: String?
        var imageDownloadURL: String?
        var courseFetched = false
        var signInRefused = false
        var accountName: String?
        let courseResponse: (Data, HTTPURLResponse)?
        do {
            courseResponse = try await api.data(for: canvasReq("courses/\(courseID)", [
                canvasQ("include[]", "syllabus_body"),
                canvasQ("include[]", "term"),
                canvasQ("include[]", "course_image"),
                canvasQ("include[]", "account")
            ]))
        } catch {
            if case CanvasAPIError.notAuthenticated = error { signInRefused = true }
            await ledger.record(kind: "course", canvasKey: key, phase: .fetchingMetadata, error: error)
            courseResponse = nil
        }
        if let (data, _) = courseResponse, let dto = await guarded("course", key, .fetchingMetadata, ledger, {
            try makeDecoder().decode(CanvasDTO.Course.self, from: data)
        }) {
            courseFetched = true
            accountName = dto.account?.name
            name = dto.name ?? key
            code = dto.courseCode ?? key
            term = dto.term?.name
            defaultView = dto.defaultView
            startAt = dto.startAt
            endAt = dto.endAt
            courseUpdatedAt = dto.updatedAt
            syllabus = dto.syllabusBody
            imageDownloadURL = dto.imageDownloadURL
        }

        // --- tabs ---
        var tabs: [TabDraft] = []
        if let raw = await guarded("courseTab", key, .fetchingMetadata, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/tabs"), as: CanvasTabDTO.self)
        }) {
            tabs = raw.map {
                TabDraft(canvasID: $0.id, label: $0.label ?? $0.id, position: $0.position ?? 0,
                         isHidden: $0.hidden ?? false,
                         isUnused: ($0.visibility ?? "") == "none",
                         externalURL: $0.url ?? $0.fullUrl)
            }
        }

        // --- modules + items ---
        var modules: [ModuleDraft] = []
        if let mods = await guarded("module", key, .fetchingMetadata, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/modules", [
                canvasQ("include[]", "content_details"), canvasQ("per_page", "100")
            ]), as: CanvasDTO.Module.self)
        }) {
            for m in mods {
                if cancellation.isCancelled { break }
                var itemDrafts: [ModuleItemDraft] = []
                if let items = await guarded("moduleItem", "\(m.id)", .fetchingMetadata, ledger, {
                    try await api.all(canvasReq("courses/\(courseID)/modules/\(m.id)/items", [
                        canvasQ("include[]", "content_details"), canvasQ("per_page", "100")
                    ]), as: CanvasDTO.ModuleItem.self)
                }) {
                    itemDrafts = items.map { it in
                        ModuleItemDraft(
                            canvasID: it.id.int,
                            title: it.title ?? "",
                            position: it.position ?? 0,
                            indent: it.indent ?? 0,
                            kindRaw: it.type ?? "",
                            contentID: it.contentId,
                            pageURLSlug: it.pageUrl,
                            externalURL: it.externalUrl,
                            completionRequirement: it.completionRequirement?.type,
                            completed: it.completionRequirement?.completed ?? false,
                            updatedAt: it.updatedAt,
                            contentHash: ContentHasher.signature(fields: [
                                it.title, it.type, it.pageUrl, it.externalUrl,
                                it.completionRequirement?.type
                            ]),
                            lockedForUser: it.contentDetails?.lockedForUser ?? false,
                            unlockAt: it.contentDetails?.unlockAt,
                            lockAt: it.contentDetails?.lockAt,
                            lockExplanation: it.contentDetails?.lockExplanation
                        )
                    }
                }
                modules.append(ModuleDraft(
                    canvasID: m.id.int, name: m.name ?? "", position: m.position ?? 0,
                    unlockAt: m.unlockAt,
                    requireSequentialProgress: m.requireSequentialProgress ?? false,
                    publishedState: m.published ?? true,
                    completedState: m.state,
                    updatedAt: m.updatedAt,
                    contentHash: ContentHasher.signature(fields: [
                        m.name, String(m.position ?? 0), m.state,
                        m.unlockAt.map { ISO8601DateFormatter().string(from: $0) }
                    ]),
                    items: itemDrafts
                ))
            }
        }

        // --- pages ---
        var pages: [PageRaw] = []
        if let list = await guardedList("page", key, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/pages", [canvasQ("per_page", "100")]),
                              as: CanvasDTO.Page.self)
        }) {
            for p in list {
                if cancellation.isCancelled { break }
                var body: String? = nil
                if withPageBodies {
                    if let (data, _) = await guarded("page", p.url, .fetchingMetadata, ledger, {
                        try await api.data(for: canvasReq("courses/\(courseID)/pages/\(p.url)"))
                    }), let full = await guarded("page", p.url, .fetchingMetadata, ledger, {
                        try makeDecoder().decode(CanvasDTO.Page.self, from: data)
                    }) {
                        body = full.body
                    } else {
                        body = p.body
                    }
                }
                pages.append(PageRaw(
                    slug: p.url, canvasID: p.pageId, title: p.title ?? p.url, body: body,
                    updatedAt: p.updatedAt, frontPage: p.frontPage ?? false,
                    lockedForUser: p.lockedForUser ?? false,
                    unlockAt: p.unlockAt, lockAt: nil, lockExplanation: p.lockExplanation
                ))
            }
        }

        // Some courses disable the Pages *index* (`GET .../pages` 404s
        // "That page has been disabled for this course") while individual
        // pages linked from a module remain reachable by slug — the same way
        // Canvas's own web UI opens a module's page item without going
        // through the pages tab. Fill in anything the list missed from every
        // `.page`-kind module item's `pageURLSlug`, so a disabled index
        // doesn't silently drop every page a module links to.
        let seenPageSlugs = Set(pages.map(\.slug))
        let linkedSlugs = Set(modules.flatMap(\.items).compactMap(\.pageURLSlug))
            .subtracting(seenPageSlugs)
        for slug in linkedSlugs.sorted() {
            if cancellation.isCancelled { break }
            guard let (data, _) = await guarded("page", slug, .fetchingMetadata, ledger, {
                try await api.data(for: canvasReq("courses/\(courseID)/pages/\(slug)"))
            }), let full = await guarded("page", slug, .fetchingMetadata, ledger, {
                try makeDecoder().decode(CanvasDTO.Page.self, from: data)
            }) else { continue }
            pages.append(PageRaw(
                slug: slug, canvasID: full.pageId, title: full.title ?? slug,
                body: withPageBodies ? full.body : nil,
                updatedAt: full.updatedAt, frontPage: full.frontPage ?? false,
                lockedForUser: full.lockedForUser ?? false,
                unlockAt: full.unlockAt, lockAt: nil, lockExplanation: full.lockExplanation
            ))
        }

        // --- assignments (+ self submission + rubric) ---
        var assignments: [AssignmentRaw] = []
        if let list = await guarded("assignment", key, .fetchingMetadata, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/assignments", [
                canvasQ("include[]", "submission"),
                canvasQ("include[]", "all_dates"),
                canvasQ("include[]", "rubric_assessment"),
                canvasQ("include[]", "submission_comments"),
                canvasQ("include[]", "score_statistics"),
                canvasQ("per_page", "100")
            ]), as: CanvasDTO.Assignment.self)
        }) {
            for a in list {
                if cancellation.isCancelled { break }
                var subDraft = Self.submissionDraft(from: a.submission)

                // Rubric definition + the student's assessment. Nested element
                // types are left to type inference so this compiles against
                // whatever the DTO author names them.
                func buildRubric(assessmentSource: CanvasDTO.Submission?) -> [RubricCriterionDraft] {
                    let rows: [CanvasRubricCriterionDTO] = a.rubric ?? []
                    return rows.enumerated().map { idx, crit in
                        let cid = String(describing: crit.id)
                        let scored = assessmentSource?.rubricAssessment?[cid]
                        return RubricCriterionDraft(
                            canvasID: cid,
                            descriptionText: crit.description ?? "",
                            longDescription: crit.longDescription,
                            points: crit.points ?? 0,
                            earnedPoints: scored?["points"]?.doubleValue,
                            earnedComments: scored?["comments"]?.stringValue,
                            position: idx
                        )
                    }
                }
                var rubric = buildRubric(assessmentSource: a.submission)

                // Prompt's dedicated "submissions" pass: when the include did
                // not carry a submission, try the self endpoint directly.
                if subDraft == nil, !(a.submissionTypes ?? []).isEmpty {
                    if let (data, _) = await guarded("submission", "\(a.id)", .fetchingMetadata, ledger, {
                        try await api.data(for: canvasReq("courses/\(courseID)/assignments/\(a.id)/submissions/self", [
                            canvasQ("include[]", "submission_comments"),
                            canvasQ("include[]", "rubric_assessment")
                        ]))
                    }), let s = await guarded("submission", "\(a.id)", .fetchingMetadata, ledger, {
                        try makeDecoder().decode(CanvasDTO.Submission.self, from: data)
                    }) {
                        subDraft = Self.submissionDraft(from: s)
                        if rubric.contains(where: { $0.earnedPoints == nil }) {
                            rubric = buildRubric(assessmentSource: s)
                        }
                    }
                }

                // Griffith runs section overrides, so the top-level `due_at` is
                // often null and the real date lives in `all_dates[]` (the
                // `base` row, or the earliest section row). Without this fall-
                // back the assignment has no date and drops out of the calendar.
                let effectiveDue = a.dueAt
                    ?? (a.allDates?.first { $0.base == true }?.dueAt)
                    ?? (a.allDates?.compactMap(\.dueAt).min())
                let effectiveLock = a.lockAt
                    ?? (a.allDates?.first { $0.base == true }?.lockAt)
                    ?? (a.allDates?.compactMap(\.lockAt).min())

                var description = a.description
                if a.isQuizLTIAssignment == true {
                    let instructions = await NewQuizzes.instructions(api: api, courseID: courseID, assignmentID: a.id.int)
                    description = NewQuizzes.noteHTML(instructions: instructions) + (description ?? "")
                }
                assignments.append(AssignmentRaw(
                    canvasID: a.id.int, name: a.name ?? "", description: description,
                    updatedAt: a.updatedAt, dueAt: effectiveDue, lockAt: effectiveLock, unlockAt: a.unlockAt,
                    pointsPossible: a.pointsPossible,
                    submissionTypes: a.submissionTypes ?? [],
                    htmlURL: a.htmlUrl,
                    lockedForUser: a.lockedForUser ?? false,
                    lockExplanation: a.lockExplanation,
                    submission: subDraft, rubric: rubric,
                    assignmentGroupCanvasID: a.assignmentGroupID?.int,
                    classStatistics: a.scoreStatistics
                ))
            }
        }

        // --- assignment groups (weights) ---
        var assignmentGroups: [AssignmentGroupRaw] = []
        if let groups = await guarded("assignmentGroup", key, .fetchingMetadata, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/assignment_groups", [canvasQ("per_page", "100")]),
                              as: CanvasDTO.AssignmentGroup.self)
        }) {
            assignmentGroups = groups.map {
                AssignmentGroupRaw(canvasID: $0.id.int, name: $0.name ?? "",
                                   weightPercent: $0.groupWeight ?? 0, position: $0.position ?? 0)
            }
        }

        // --- discussion topics + announcements ---
        var topics: [TopicRaw] = []
        var seenTopicIDs = Set<Int>()
        if let list = await guarded("discussion", key, .fetchingMetadata, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/discussion_topics", [canvasQ("per_page", "100")]),
                              as: CanvasDTO.DiscussionTopic.self)
        }) {
            for t in list {
                seenTopicIDs.insert(t.id.int)
                topics.append(TopicRaw(
                    canvasID: t.id.int, title: t.title ?? "", message: t.message,
                    updatedAt: t.updatedAt, postedAt: t.postedAt,
                    isAnnouncement: t.isAnnouncement ?? false,
                    lockedForUser: t.lockedForUser ?? false,
                    locked: t.locked ?? false,
                    unlockAt: t.unlockAt, lockAt: t.lockAt,
                    authorName: t.author?.displayName ?? t.userName,
                    attachments: (t.attachments ?? []).compactMap(AttachmentRaw.init)
                ))
            }
        }
        if let anns = await guarded("announcement", key, .fetchingMetadata, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/discussion_topics", [
                canvasQ("only_announcements", "true"), canvasQ("per_page", "100")
            ]), as: CanvasDTO.Announcement.self)
        }) {
            for a in anns where !seenTopicIDs.contains(a.id.int) {
                topics.append(TopicRaw(
                    canvasID: a.id.int, title: a.title ?? "", message: a.message,
                    updatedAt: a.updatedAt, postedAt: a.postedAt,
                    isAnnouncement: true, lockedForUser: a.lockedForUser ?? false,
                    locked: false, unlockAt: nil, lockAt: nil,
                    authorName: a.author?.displayName ?? a.userName,
                    attachments: (a.attachments ?? []).compactMap(AttachmentRaw.init)
                ))
            }
        }

        // --- folders + files ---
        var folders: [FolderDraft] = []
        var folderFullNames: [Int: String] = [:]
        if let list = await guarded("folder", key, .fetchingMetadata, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/folders", [canvasQ("per_page", "100")]),
                              as: CanvasDTO.Folder.self)
        }) {
            for f in list {
                folderFullNames[f.id.int] = f.fullName ?? ""
                folders.append(FolderDraft(
                    canvasID: f.id.int, name: f.name ?? "", parentCanvasID: f.parentFolderId,
                    fullPath: f.fullName ?? "", updatedAt: f.updatedAt,
                    lockedForUser: f.lockedForUser ?? false,
                    hiddenForUser: f.hiddenForUser ?? false,
                    unlockAt: nil, lockAt: nil
                ))
            }
        }
        var files: [FileRaw] = []
        if let list = await guardedList("file", key, ledger, {
            try await api.all(canvasReq("courses/\(courseID)/files", [canvasQ("per_page", "100")]),
                              as: CanvasDTO.File.self)
        }) {
            for f in list {
                let filename = f.filename ?? ""
                let ext = URL(fileURLWithPath: filename).pathExtension
                var disk = f.displayName ?? filename
                if !ext.isEmpty, !disk.lowercased().hasSuffix("." + ext.lowercased()) {
                    disk += "." + ext
                }
                files.append(FileRaw(
                    canvasID: f.id.int, name: disk, folderId: f.folderId,
                    contentType: f.contentType, size: f.size ?? 0, url: f.url,
                    updatedAt: f.modifiedAt ?? f.updatedAt,
                    lockedForUser: f.lockedForUser ?? false,
                    hiddenForUser: f.hiddenForUser ?? false,
                    unlockAt: f.unlockAt, lockAt: f.lockAt, md5: f.md5
                ))
            }
        }

        // Mirrors the pages fallback above: some students (all of Griffith) get
        // a 403 on the *folder/file browser* (`GET .../files`) — "user not
        // authorised to perform that action" — while each file a module item or
        // a body links to is still fetchable by id. Without this every file is
        // saved as an extension-less `files/by-id/<id>` that nothing can open.
        let seenFileIDs = Set(files.map(\.canvasID))
        var bodies = pages.compactMap(\.body) + assignments.compactMap(\.description)
            + topics.compactMap(\.message)
        if let syllabus { bodies.append(syllabus) }
        let linkedFileIDs = Set(
            modules.flatMap(\.items)
                .filter { $0.kindRaw == "File" }
                .compactMap(\.contentID)
        ).union(bodies.flatMap(Self.referencedFileIDs(inHTML:)))
            .union(topics.flatMap(\.attachments).map(\.canvasID))
            .subtracting(seenFileIDs)
        var unavailableFileIDs = Set<Int>()
        for fileID in linkedFileIDs.sorted() {
            if cancellation.isCancelled { break }
            let data: Data
            do {
                (data, _) = try await api.data(for: canvasReq("files/\(fileID)"))
            } catch CanvasAPIError.http(let status, _, _) where status == 403 || status == 404 {
                // A page links to a file the teacher has since restricted or deleted.
                unavailableFileIDs.insert(fileID)
                await ledger.recordUnavailable(
                    kind: "file", canvasKey: "\(fileID)",
                    reason: status == 403 ? "Canvas doesn't let you open this file (HTTP 403)"
                                          : "This file no longer exists in Canvas (HTTP 404)")
                continue
            } catch is CancellationError {
                break
            } catch {
                await ledger.record(kind: "file", canvasKey: "\(fileID)", phase: .fetchingMetadata, error: error)
                continue
            }
            guard let f = await guarded("file", "\(fileID)", .fetchingMetadata, ledger, {
                try makeDecoder().decode(CanvasDTO.File.self, from: data)
            }) else { continue }
            let filename = f.filename ?? ""
            let ext = URL(fileURLWithPath: filename).pathExtension
            var disk = f.displayName ?? filename
            if !ext.isEmpty, !disk.lowercased().hasSuffix("." + ext.lowercased()) {
                disk += "." + ext
            }
            files.append(FileRaw(
                canvasID: f.id.int, name: disk, folderId: f.folderId,
                contentType: f.contentType, size: f.size ?? 0, url: f.url,
                updatedAt: f.modifiedAt ?? f.updatedAt,
                lockedForUser: f.lockedForUser ?? false,
                hiddenForUser: f.hiddenForUser ?? false,
                unlockAt: f.unlockAt, lockAt: f.lockAt, md5: f.md5
            ))
        }

        files = Self.disambiguatedNames(files, folderFullNames: folderFullNames)

        // --- quizzes ---
        // Griffith hides the quiz list (404) like Pages and Files, but each quiz
        // a module links to is readable by id. Only full syncs need them.
        var quizzes: [QuizRaw] = []
        if withPageBodies {
            let quizIDs = Set(modules.flatMap(\.items).filter { $0.kindRaw == "Quiz" }.compactMap(\.contentID))
            for quizID in quizIDs.sorted() {
                if cancellation.isCancelled { break }
                guard let (data, _) = await guarded("quiz", "\(quizID)", .fetchingMetadata, ledger, {
                    try await api.data(for: canvasReq("courses/\(courseID)/quizzes/\(quizID)"))
                }), let quiz = await guarded("quiz", "\(quizID)", .fetchingMetadata, ledger, {
                    try makeDecoder().decode(CanvasDTO.Quiz.self, from: data)
                }) else { continue }
                quizzes.append(await fetchQuizQuestions(quiz, courseID: courseID))
            }
        }

        // --- calendar events and the student's groups (full syncs only) ---
        var calendarEvents: [CanvasCalendarEventDTO] = []
        var groups: [GroupRaw] = []
        var gradingScale: [GradingBand]?
        if withPageBodies, courseFetched, !cancellation.isCancelled {
            // Most schools hide these from students: a refusal just means "none shown".
            if let standards = try? await api.all(canvasReq("courses/\(courseID)/grading_standards",
                                                              [canvasQ("per_page", "100")]),
                                                  as: CanvasGradingStandardDTO.self) {
                gradingScale = standards.first.map { $0.bands } ?? []
            }
            calendarEvents = await guardedList("calendar", key, ledger, {
                try await api.all(canvasReq("calendar_events", [
                    canvasQ("context_codes[]", "course_\(courseID)"), canvasQ("type", "event"),
                    canvasQ("all_events", "true"), canvasQ("per_page", "100")
                ]), as: CanvasDTO.CalendarEvent.self)
            }) ?? []
            let mine = await guardedList("group", key, ledger, {
                try await api.all(canvasReq("users/self/groups", [canvasQ("per_page", "100")]), as: CanvasDTO.Group.self)
            }) ?? []
            for g in mine where g.courseID?.int == courseID {
                groups.append(await fetchGroup(g, ledger: ledger))
            }
        }

        return CourseGraph(
            courseFetched: courseFetched, signInRefused: signInRefused, accountName: accountName,
            courseID: courseID, name: name, courseCode: code, term: term,
            defaultView: defaultView, startAt: startAt, endAt: endAt,
            courseUpdatedAt: courseUpdatedAt, syllabusBody: syllabus,
            imageDownloadURL: imageDownloadURL,
            tabs: tabs, modules: modules, pages: pages, assignments: assignments,
            assignmentGroups: assignmentGroups,
            topics: topics, folders: folders, files: files,
            folderFullNames: folderFullNames,
            quizzes: quizzes,
            calendarEvents: calendarEvents,
            gradingScale: gradingScale,
            groups: groups,
            unavailableFileIDs: unavailableFileIDs
        )
    }

    // MARK: DTO → draft projections

    nonisolated static func submissionDraft(from s: CanvasDTO.Submission?) -> SubmissionDraft? {
        guard let s else { return nil }
        let attachments = (s.attachments ?? []).map { att in
            DiscoveredAssetRef(
                kind: .file,
                originalURL: att.url ?? "",
                canvasFileID: att.id.int,
                plannedRelativePath: "submissions/\(att.id)-\(FileNaming.safeStem(att.displayName ?? ""))"
            )
        }
        let comments = (s.submissionComments ?? []).map { c in
            SubmissionCommentDraft(canvasID: c.id?.int, authorName: c.authorName,
                                   comment: c.comment ?? "", createdAt: c.createdAt)
        }
        // Instructor feedback: files attached to a comment (annotated PDFs …) and
        // audio/video comments. They were decoded but silently dropped.
        var feedback: [DiscoveredAssetRef] = []
        for c in s.submissionComments ?? [] {
            for att in c.attachments ?? [] {
                feedback.append(DiscoveredAssetRef(
                    kind: .file, originalURL: att.url ?? "", canvasFileID: att.id.int,
                    plannedRelativePath: "submissions/feedback/\(att.id)-\(FileNaming.safeStem(att.displayName ?? ""))"))
            }
            if let url = c.mediaComment?["url"]?.stringValue, !url.isEmpty {
                let type = (c.mediaComment?["media_type"]?.stringValue ?? "video").lowercased()
                let ext = type == "audio" ? "mp3" : "mp4"
                let key = String(ContentHasher.signature(url).prefix(10))
                feedback.append(DiscoveredAssetRef(
                    kind: .media, originalURL: url, canvasFileID: nil,
                    plannedRelativePath: "submissions/feedback/media-\(key).\(ext)"))
            }
        }
        return SubmissionDraft(
            canvasID: s.id?.int, submittedAt: s.submittedAt, workflowState: s.workflowState,
            score: s.score, grade: s.grade, gradedAt: s.gradedAt, bodyHTML: s.body,
            submissionType: s.submissionType, attempt: s.attempt,
            late: s.late ?? false, excused: s.excused ?? false,
            attachmentRefs: attachments + feedback, comments: comments,
            annotatable: (s.attachments ?? []).compactMap { att in
                att.previewURL.map { AnnotatableFile(canvasID: att.id.int,
                                                     name: att.displayName ?? att.filename ?? "submission",
                                                     previewURL: $0) }
            }
        )
    }

}

// =============================================================================
// MARK: - Private: plan builder
// =============================================================================

extension IncrementalSyncEngine {

    /// Diff one course. Read-only: fetches current metadata and compares it to
    /// `prior`, emitting `PlannedItem`s. No disk writes, no downloads.
    func buildCoursePlan(courseID: Int, prior: CoursePriorState) async throws -> CoursePlan {
        let scratchLedger = FailureLedger()
        let noToken = SyncCancellationToken()
        let graph = await fetchCourseGraph(courseID: courseID, withPageBodies: false,
                                           ledger: scratchLedger, cancellation: noToken)
        // An expired sign-in is the same for every course: say so before a run
        // is even offered, rather than planning a sync that cannot work.
        if graph.signInRefused { throw SyncError.signInExpired }

        var items: [PlannedItem] = []
        var newAssets = 0, updatedAssets = 0, orphans = 0

        func htmlItem(_ kind: String, _ key: String, _ prior: EntityPrior?,
                      updatedAt: Date?, body: String?,
                      locked: Bool, unlockAt: Date?, lockAt: Date?) {
            let v = SyncDiff.decide(
                local: prior?.local() ?? SyncDiff.Local(exists: false),
                remote: SyncDiff.Remote(updatedAt: updatedAt, etag: nil,
                                        contentHash: body.flatMap { $0.isEmpty ? nil : ContentHasher.hashHTML($0) },
                                        lockedForUser: locked, unlockAt: unlockAt, lockAt: lockAt))
            items.append(PlannedItem(kind: kind, canvasKey: key, action: v.action,
                                     reason: v.reason, bytesEstimate: 0))
        }

        // syllabus
        if let body = graph.syllabusBody, !body.isEmpty {
            htmlItem("syllabus", "syllabus", prior.syllabus,
                     updatedAt: graph.courseUpdatedAt, body: body,
                     locked: false, unlockAt: nil, lockAt: nil)
        }

        // pages
        var seenPages = Set<String>()
        for p in graph.pages {
            seenPages.insert(p.slug)
            htmlItem("page", p.slug, prior.pages[p.slug], updatedAt: p.updatedAt, body: nil,
                     locked: p.lockedForUser, unlockAt: p.unlockAt, lockAt: p.lockAt)
        }
        for (slug, ep) in prior.pages where !seenPages.contains(slug) && ep.state != .orphaned {
            items.append(PlannedItem(kind: "page", canvasKey: slug, action: .orphan,
                                     reason: SyncDiff.orphanVerdict(revision: ep.revision).reason, bytesEstimate: 0))
            orphans += 1
        }

        // assignments
        var seenAssignments = Set<Int>()
        for a in graph.assignments {
            seenAssignments.insert(a.canvasID)
            htmlItem("assignment", String(a.canvasID), prior.assignments[a.canvasID],
                     updatedAt: a.updatedAt, body: a.description,
                     locked: a.lockedForUser, unlockAt: a.unlockAt, lockAt: a.lockAt)
        }
        for (id, ep) in prior.assignments where !seenAssignments.contains(id) && ep.state != .orphaned {
            items.append(PlannedItem(kind: "assignment", canvasKey: String(id), action: .orphan,
                                     reason: "absent from Canvas fetch", bytesEstimate: 0))
            orphans += 1
        }

        // announcements + discussions
        var seenTopics = Set<Int>()
        for t in graph.topics {
            seenTopics.insert(t.canvasID)
            let kind = t.isAnnouncement ? "announcement" : "discussion"
            let ep = t.isAnnouncement ? prior.announcements[t.canvasID] : prior.discussions[t.canvasID]
            htmlItem(kind, String(t.canvasID), ep, updatedAt: t.updatedAt, body: t.message,
                     locked: t.lockedForUser, unlockAt: t.unlockAt, lockAt: t.lockAt)
        }
        for (id, ep) in prior.announcements where !seenTopics.contains(id) && ep.state != .orphaned {
            items.append(PlannedItem(kind: "announcement", canvasKey: String(id), action: .orphan,
                                     reason: "absent from Canvas fetch", bytesEstimate: 0)); orphans += 1
        }
        for (id, ep) in prior.discussions where !seenTopics.contains(id) && ep.state != .orphaned {
            items.append(PlannedItem(kind: "discussion", canvasKey: String(id), action: .orphan,
                                     reason: "absent from Canvas fetch", bytesEstimate: 0)); orphans += 1
        }

        // modules + module items
        var seenModules = Set<Int>(), seenItems = Set<Int>()
        for m in graph.modules {
            seenModules.insert(m.canvasID)
            let v = SyncDiff.decide(
                local: prior.modules[m.canvasID]?.local() ?? SyncDiff.Local(exists: false),
                remote: SyncDiff.Remote(updatedAt: m.updatedAt, contentHash: m.contentHash))
            items.append(PlannedItem(kind: "module", canvasKey: String(m.canvasID),
                                     action: v.action, reason: v.reason, bytesEstimate: 0))
            for it in m.items {
                seenItems.insert(it.canvasID)
                let iv = SyncDiff.decide(
                    local: prior.moduleItems[it.canvasID]?.local() ?? SyncDiff.Local(exists: false),
                    remote: SyncDiff.Remote(updatedAt: it.updatedAt, contentHash: it.contentHash,
                                            lockedForUser: it.lockedForUser, unlockAt: it.unlockAt, lockAt: it.lockAt))
                items.append(PlannedItem(kind: "moduleItem", canvasKey: String(it.canvasID),
                                         action: iv.action, reason: iv.reason, bytesEstimate: 0))
            }
        }

        // files
        var seenFiles = Set<Int>()
        for f in graph.files {
            seenFiles.insert(f.canvasID)
            let ep = prior.fileNodes[f.canvasID]
            let v = SyncDiff.decide(
                local: ep?.local() ?? SyncDiff.Local(exists: false),
                remote: SyncDiff.Remote(updatedAt: f.updatedAt, etag: ep?.etag, contentHash: f.md5,
                                        sizeBytes: f.size, priorSizeBytes: ep?.sizeBytes,
                                        lockedForUser: f.lockedForUser, unlockAt: f.unlockAt, lockAt: f.lockAt))
            let willTransfer = v.action == .create || v.action == .updateRevision || v.action == .retryFailed
            if v.action == .create { newAssets += 1 }
            if v.action == .updateRevision { updatedAssets += 1 }
            items.append(PlannedItem(kind: "file", canvasKey: String(f.canvasID), action: v.action,
                                     reason: v.reason, bytesEstimate: willTransfer ? f.size : 0))
        }
        for (id, ep) in prior.fileNodes where !seenFiles.contains(id) && ep.state != .orphaned {
            items.append(PlannedItem(kind: "file", canvasKey: String(id), action: .orphan,
                                     reason: "absent from Canvas fetch — kept on disk", bytesEstimate: 0))
            orphans += 1
        }

        // A course Canvas didn't return keeps the name the archive already has.
        let name = graph.courseFetched ? graph.name : (prior.courseName ?? graph.name)
        return CoursePlan(courseCanvasID: courseID, courseName: name, items: items,
                          newAssetCount: newAssets, updatedAssetCount: updatedAssets, orphanCount: orphans)
    }
}

// =============================================================================
// MARK: - Private: per-course execution (nonisolated — runs in the TaskGroup)
// =============================================================================

extension IncrementalSyncEngine {

    /// Localize one HTML body, write it to its section file, and return the
    /// draft + discovered assets + media outcomes. Skips the localize+write
    /// entirely when the pre-computed diff says the body is unchanged and the
    /// prior file is still on disk — that skip is what makes the sync
    /// incremental for text content.
    nonisolated func localizeSection(kind: String,
                                     canvasKey: String,
                                     canvasID: Int?,
                                     title: String,
                                     rawBody: String?,
                                     section: ArchiveHTMLSection,
                                     stem: String,
                                     updatedAt: Date?,
                                     lockedForUser: Bool,
                                     unlockAt: Date?,
                                     lockAt: Date?,
                                     lockExplanation: String?,
                                     authorName: String?,
                                     postedAt: Date?,
                                     courseID: Int,
                                     courseDir: URL,
                                     media: MediaPreferences,
                                     prior: EntityPrior?,
                                     fileIndex: [Int: FileNameHint] = [:],
                                     ledger: FailureLedger)
    async -> (HTMLSectionDraft, [DiscoveredAssetRef], [MediaRewriteOutcome]) {

        func draft(hash: String?, localPath: String?, wrote: Bool, plain: String) -> HTMLSectionDraft {
            HTMLSectionDraft(
                kind: kind, canvasKey: canvasKey, canvasID: canvasID, title: title,
                rawBodyHash: hash, etag: nil, updatedAt: updatedAt,
                localRelativePath: localPath, wroteFile: wrote, plainText: plain,
                deepLinkPath: localPath ?? "", lockedForUser: lockedForUser,
                unlockAt: unlockAt, lockAt: lockAt, lockExplanation: lockExplanation,
                authorName: authorName, postedAt: postedAt)
        }

        guard let body = rawBody, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (draft(hash: nil, localPath: prior?.localPath, wrote: false, plain: ""), [], [])
        }

        // How the page was localized is part of the hash, so that improving
        // how pages are saved (link rewriting, video handling…) or changing a
        // media setting reaches pages saved earlier, not only ones Canvas changed.
        let hash = ContentHasher.hashHTML(body) + Self.localizerKey(media)
        let verdict = SyncDiff.decide(
            local: prior?.local() ?? SyncDiff.Local(exists: false),
            remote: SyncDiff.Remote(updatedAt: updatedAt, etag: nil, contentHash: hash,
                                    lockedForUser: lockedForUser, unlockAt: unlockAt, lockAt: lockAt))

        let htmlDir = layout.htmlDirectory(forCourseDir: courseDir, section: section)
        let fileURL = htmlDir.appendingPathComponent("\(FileNaming.safeStem(stem)).html")
        let onDisk = FileManager.default.fileExists(atPath: (layout.root.appendingPathComponent(prior?.localPath ?? "___none___")).path)

        // `decide` trusts an unchanged Canvas `updated_at` over a differing hash,
        // so a page saved by an older localizer or other media settings is
        // rewritten here explicitly.
        if (verdict.action == .unchanged || verdict.action == .relock),
           Self.savedWithCurrentLocalizer(prior?.contentHash, media: media),
           let lp = prior?.localPath, onDisk {
            return (draft(hash: hash, localPath: lp, wrote: false,
                          plain: HTMLStripper.plainText(from: body)), [], [])
        }

        guard let result = await guarded(kind, canvasKey, .localizingHTML, ledger, {
            try await pipeline.localize(html: body, baseCourseID: courseID,
                                        destinationHTMLDir: htmlDir, media: media,
                                        fileIndex: fileIndex)
        }) else {
            return (draft(hash: hash, localPath: prior?.localPath, wrote: false,
                          plain: HTMLStripper.plainText(from: body)), [], [])
        }

        do {
            try FileManager.default.createDirectory(at: htmlDir, withIntermediateDirectories: true)
            try Data(result.html.utf8).write(to: fileURL, options: .atomic)
        } catch {
            await ledger.record(kind: kind, canvasKey: canvasKey, phase: .localizingHTML, error: error)
            return (draft(hash: hash, localPath: prior?.localPath, wrote: false,
                          plain: HTMLStripper.plainText(from: result.html)), result.assetRefs, result.mediaOutcomes)
        }

        let rel = layout.relativePath(for: fileURL)
        // A video that failed to download (yt-dlp, network) leaves a link card;
        // a hash that doesn't match the current localizer key gets the page
        // redone on the next sync, so the download is retried.
        let mediaFailed = result.mediaOutcomes.contains { if case .failed = $0 { true } else { false } }
        return (draft(hash: mediaFailed ? hash + Self.retryMarker : hash, localPath: rel, wrote: true,
                      plain: HTMLStripper.plainText(from: result.html)),
                result.assetRefs, result.mediaOutcomes)
    }

    /// Fetch + localize + download one course. Never throws — every fallible
    /// step is `guarded` into the ledger — so the `TaskGroup` only ever
    /// surfaces cancellation. Cooperative: every loop checks the token.
    nonisolated func syncCourse(courseID: Int,
                                prior: CoursePriorState,
                                media: MediaPreferences,
                                ledger: FailureLedger,
                                cancellation: SyncCancellationToken) async -> CourseSyncResult {

        await report(.fetchingMetadata, courseID: courseID, detail: "Fetching course \(courseID)")
        let graph = await fetchCourseGraph(courseID: courseID, withPageBodies: true,
                                           ledger: ledger, cancellation: cancellation)

        guard graph.courseFetched else {
            return .skipped(courseID: courseID, signInRefused: graph.signInRefused)
        }
        let code = graph.courseCode.isEmpty ? "course-\(courseID)" : graph.courseCode
        let courseDir = layout.courseDirectory(courseCode: code, canvasID: courseID)
        let launches = media.canvasStudio == .downloadWhenPermitted ? Self.studioLaunches(in: graph) : []
        let progress = CourseProgress(
            courseDir: courseDir,
            total: (graph.syllabusBody?.isEmpty == false ? 1 : 0) + graph.pages.count + graph.assignments.count
                + graph.quizzes.count + graph.topics.count + launches.count)
        try? FileManager.default.createDirectory(at: courseDir, withIntermediateDirectories: true)

        // Studio videos dominate a course's time. Fetch them a few at a time up
        // front; page localization then finds each one already saved.
        if !launches.isEmpty, !cancellation.isCancelled {
            await withTaskGroup(of: Void.self) { group in
                var pending = launches.makeIterator()
                func addNext() -> Bool {
                    guard !cancellation.isCancelled, let l = pending.next() else { return false }
                    group.addTask {
                        let saved = await self.pipeline.localizeStudioVideo(
                            courseID: courseID, launchURL: l.url, mediaID: l.mediaID, title: l.title,
                            courseDir: courseDir, maxHeight: media.maxVideoHeight, saveAudio: media.saveLectureAudio,
                            transcribe: media.transcribeLectures)
                        let outcomes: [MediaRewriteOutcome] = (try? saved.get()).map { [.localizedVideo(relativePath: $0)] } ?? []
                        await self.itemDone(progress, courseID: courseID, outcomes: outcomes,
                                            detail: "Lecture video: \(l.title ?? "untitled")")
                    }
                    return true
                }
                for _ in 0..<Self.parallelVideoDownloads { _ = addNext() }
                while await group.next() != nil { _ = addNext() }
            }
        }

        var refs: [DiscoveredAssetRef] = []
        var mediaOutcomes: [MediaRewriteOutcome] = []
        var placeholders: [PlaceholderDraft] = []
        var seen: [String: Set<String>] = [:]
        func mark(_ k: String, _ v: String) { seen[k, default: []].insert(v) }

        // Real name + Canvas folder for every file id seen this run, so a
        // `/files/:id` link inside any body is repointed at
        // `files/<folder>/<name.ext>` (which the viewer can open) instead of an
        // extension-less `files/by-id/<id>`.
        var fileIndex: [Int: FileNameHint] = Dictionary(
            graph.files.map { f in
                (f.canvasID, FileNameHint(displayName: f.name,
                                          folderPath: graph.folderFullNames[f.folderId ?? -1]))
            },
            uniquingKeysWith: { a, _ in a })
        for g in graph.groups {
            for f in g.files where fileIndex[f.id.int] == nil {
                fileIndex[f.id.int] = FileNameHint(displayName: f.displayName ?? f.filename ?? "file-\(f.id.int)",
                                                   folderPath: g.filesFolder)
            }
        }
        // Topic attachments usually live outside the course's Files tab (which
        // Griffith hides from students), so give them a named home too.
        for t in graph.topics {
            for a in t.attachments where fileIndex[a.canvasID] == nil {
                fileIndex[a.canvasID] = FileNameHint(displayName: a.name, folderPath: Self.attachmentsFolder)
            }
        }

        // --- course banner image ---
        // Not routed through the generic ref/asset-outcome pipeline: it's a
        // course-level attribute (one small image, no incremental-diff
        // bookkeeping needed), not a piece of page content, so a direct
        // fetch-and-write is simpler than a `LocalAsset` round-trip.
        var bannerRelativePath: String?
        if let urlString = graph.imageDownloadURL, let imageURL = URL(string: urlString) {
            if let (data, response) = await guarded("courseBanner", "banner", .downloadingAssets, ledger, {
                try await api.data(for: CanvasRequest(absoluteURL: imageURL))
            }) {
                let ext = Self.inferredImageExtension(
                    contentType: response.value(forHTTPHeaderField: "Content-Type"), url: imageURL)
                let dest = courseDir.appendingPathComponent("banner.\(ext)")
                if (try? data.write(to: dest, options: .atomic)) != nil {
                    bannerRelativePath = layout.relativePath(for: dest)
                }
            }
        }

        await report(.localizingHTML, courseID: courseID, detail: graph.name)

        // --- syllabus ---
        var syllabus: HTMLSectionDraft?
        var courseContentHash: String?
        if let body = graph.syllabusBody, !body.isEmpty {
            let (sec, r, mo) = await localizeSection(
                kind: "syllabus", canvasKey: "syllabus", canvasID: nil, title: "Syllabus",
                rawBody: body, section: .syllabus, stem: "syllabus",
                updatedAt: graph.courseUpdatedAt, lockedForUser: false, unlockAt: nil, lockAt: nil,
                lockExplanation: nil, authorName: nil, postedAt: nil,
                courseID: courseID, courseDir: courseDir, media: media, prior: prior.syllabus, fileIndex: fileIndex, ledger: ledger)
            syllabus = sec; refs += r; mediaOutcomes += mo
            await itemDone(progress, courseID: courseID, outcomes: mo, detail: "Syllabus")
            courseContentHash = sec.rawBodyHash
        }

        // --- pages ---
        var pageDrafts: [PageDraft] = []
        for p in graph.pages {
            if cancellation.isCancelled { break }
            mark("page", p.slug)
            let (sec, r, mo) = await localizeSection(
                kind: "page", canvasKey: p.slug, canvasID: p.canvasID, title: p.title,
                rawBody: p.body, section: .pages,
                stem: PathSanitizer.component(p.slug.removingPercentEncoding ?? p.slug),
                updatedAt: p.updatedAt, lockedForUser: p.lockedForUser, unlockAt: p.unlockAt, lockAt: p.lockAt,
                lockExplanation: p.lockExplanation, authorName: nil, postedAt: nil,
                courseID: courseID, courseDir: courseDir, media: media, prior: prior.pages[p.slug], fileIndex: fileIndex, ledger: ledger)
            refs += r; mediaOutcomes += mo
            await itemDone(progress, courseID: courseID, outcomes: mo, detail: graph.name)
            pageDrafts.append(PageDraft(slug: p.slug, canvasID: p.canvasID,
                                        isFrontPage: p.frontPage, editedAt: p.updatedAt, section: sec))
        }

        // --- assignments ---
        var assignmentDrafts: [AssignmentDraft] = []
        for a in graph.assignments {
            if cancellation.isCancelled { break }
            mark("assignment", String(a.canvasID))
            let (sec, r, mo) = await localizeSection(
                kind: "assignment", canvasKey: String(a.canvasID), canvasID: a.canvasID, title: a.name,
                rawBody: a.description, section: .assignments, stem: String(a.canvasID),
                updatedAt: a.updatedAt, lockedForUser: a.lockedForUser, unlockAt: a.unlockAt, lockAt: a.lockAt,
                lockExplanation: a.lockExplanation, authorName: nil, postedAt: nil,
                courseID: courseID, courseDir: courseDir, media: media, prior: prior.assignments[a.canvasID], fileIndex: fileIndex, ledger: ledger)
            refs += r; mediaOutcomes += mo
            await itemDone(progress, courseID: courseID, outcomes: mo, detail: graph.name)
            var submission = a.submission
            if var sub = submission {
                // The marker's annotated copy of each submitted file, when they
                // drew on it. Checked only until it has been saved once.
                for file in sub.annotatable {
                    let local = courseDir.appendingPathComponent(file.plannedRelativePath)
                    if FileManager.default.fileExists(atPath: local.path) { continue }
                    guard let marked = await guarded("annotations", "\(file.canvasID)", .downloadingAssets, ledger, {
                        try await CanvasDocViewer(api: api).hasAnnotations(previewURL: file.previewURL)
                    }), marked else { continue }
                    guard let preview = CanvasDocViewer.absolute(file.previewURL, base: api.environment.baseURL) else { continue }
                    sub.attachmentRefs.append(DiscoveredAssetRef(
                        kind: .annotatedPDF, originalURL: preview.absoluteString,
                        canvasFileID: nil, plannedRelativePath: file.plannedRelativePath))
                }
                submission = sub
                // A submitted file never changes: don't re-download it every run.
                refs += sub.attachmentRefs.filter { ref in
                    let local = courseDir.appendingPathComponent(ref.plannedRelativePath)
                    let key = layout.relativePath(for: local)
                    let done = prior.assetsByPath[key]?.downloadState == .complete
                    return !(done && FileManager.default.fileExists(atPath: local.path))
                }
            }
            assignmentDrafts.append(AssignmentDraft(
                canvasID: a.canvasID, name: a.name, dueAt: a.dueAt, lockAt: a.lockAt, unlockAt: a.unlockAt,
                pointsPossible: a.pointsPossible, submissionTypes: a.submissionTypes, htmlURL: a.htmlURL,
                section: sec, submission: submission, rubric: a.rubric,
                assignmentGroupCanvasID: a.assignmentGroupCanvasID, classStatistics: a.classStatistics))
        }

        // --- quizzes ---
        // Written as pages only (no store entity): the module item opens them.
        for q in graph.quizzes {
            if cancellation.isCancelled { break }
            let id = q.quiz.id.int
            mark("quiz", String(id))
            let (_, r, mo) = await localizeSection(
                kind: "quiz", canvasKey: String(id), canvasID: id, title: q.quiz.title ?? "Quiz",
                rawBody: QuizPage.html(q), section: .quizzes, stem: String(id),
                updatedAt: nil, lockedForUser: false, unlockAt: nil, lockAt: nil,
                lockExplanation: nil, authorName: nil, postedAt: nil,
                courseID: courseID, courseDir: courseDir, media: media, prior: nil, fileIndex: fileIndex, ledger: ledger)
            refs += r; mediaOutcomes += mo
            await itemDone(progress, courseID: courseID, outcomes: mo, detail: graph.name)
        }

        // --- links to other websites: one page ---
        let links = OutsideLinks.collect(
            sources: [("Syllabus", graph.syllabusBody ?? "")]
                + graph.pages.map { ($0.title, $0.body ?? "") }
                + graph.assignments.map { ($0.name, $0.description ?? "") }
                + graph.topics.map { ($0.title, $0.message ?? "") },
            moduleLinks: graph.modules.flatMap { $0.items }.compactMap { item in
                guard item.kindRaw == "ExternalUrl" || item.kindRaw == "ExternalTool", let url = item.externalURL
                else { return nil }
                return (item.title, url)
            },
            canvasHost: api.environment.baseURL.host() ?? "")
        _ = await localizeSection(
            kind: "links", canvasKey: "links", canvasID: nil, title: "Outside links",
            rawBody: OutsideLinks.html(courseName: graph.name, links: links),
            section: .links, stem: "index",
            updatedAt: nil, lockedForUser: false, unlockAt: nil, lockAt: nil,
            lockExplanation: nil, authorName: nil, postedAt: nil,
            courseID: courseID, courseDir: courseDir, media: media, prior: nil, fileIndex: fileIndex, ledger: ledger)

        // --- calendar events and groups: pages only, like quizzes ---
        if !graph.calendarEvents.isEmpty {
            let (_, r, mo) = await localizeSection(
                kind: "calendar", canvasKey: "calendar", canvasID: nil, title: "Calendar",
                rawBody: CalendarPage.html(courseName: graph.name, events: graph.calendarEvents),
                section: .calendar, stem: "events",
                updatedAt: nil, lockedForUser: false, unlockAt: nil, lockAt: nil,
                lockExplanation: nil, authorName: nil, postedAt: nil,
                courseID: courseID, courseDir: courseDir, media: media, prior: nil, fileIndex: fileIndex, ledger: ledger)
            refs += r; mediaOutcomes += mo
        }
        for g in graph.groups {
            if cancellation.isCancelled { break }
            let (_, r, mo) = await localizeSection(
                kind: "group", canvasKey: String(g.group.id.int), canvasID: g.group.id.int, title: g.group.name ?? "Group",
                rawBody: GroupPage.html(g), section: .groups, stem: String(g.group.id.int),
                updatedAt: nil, lockedForUser: false, unlockAt: nil, lockAt: nil,
                lockExplanation: nil, authorName: nil, postedAt: nil,
                courseID: courseID, courseDir: courseDir, media: media, prior: nil, fileIndex: fileIndex, ledger: ledger)
            refs += r; mediaOutcomes += mo
        }
        if !graph.groups.isEmpty {
            let index = layout.htmlDirectory(forCourseDir: courseDir, section: .groups).appendingPathComponent("index.html")
            try? Data(GroupPage.indexHTML(graph.groups).utf8).write(to: index, options: .atomic)
        }

        // --- announcements + discussions ---
        var announcementDrafts: [AnnouncementDraft] = []
        var discussionDrafts: [DiscussionDraft] = []
        for t in graph.topics {
            if cancellation.isCancelled { break }
            if t.isAnnouncement {
                mark("announcement", String(t.canvasID))
                let (sec, r, mo) = await localizeSection(
                    kind: "announcement", canvasKey: String(t.canvasID), canvasID: t.canvasID, title: t.title,
                    rawBody: Self.withAttachments(t.message, t.attachments, courseID: courseID),
                    section: .announcements, stem: String(t.canvasID),
                    updatedAt: t.updatedAt, lockedForUser: t.lockedForUser, unlockAt: t.unlockAt, lockAt: t.lockAt,
                    lockExplanation: nil, authorName: t.authorName, postedAt: t.postedAt,
                    courseID: courseID, courseDir: courseDir, media: media, prior: prior.announcements[t.canvasID], fileIndex: fileIndex, ledger: ledger)
                refs += r; mediaOutcomes += mo
                await itemDone(progress, courseID: courseID, outcomes: mo, detail: graph.name)
                announcementDrafts.append(AnnouncementDraft(canvasID: t.canvasID, section: sec))
            } else {
                mark("discussion", String(t.canvasID))
                var entries: [DiscussionEntryDraft] = []
                if let (data, _) = await guarded("discussion", String(t.canvasID), .fetchingMetadata, ledger, {
                    try await api.data(for: canvasReq("courses/\(courseID)/discussion_topics/\(t.canvasID)/view"))
                }), let view = await guarded("discussion", String(t.canvasID), .fetchingMetadata, ledger, {
                    try makeDecoder().decode(DiscussionViewPayload.self, from: data)
                }) {
                    entries = Self.flattenEntries(view.view ?? [], depth: 0, parent: nil)
                }
                var topicIndex = fileIndex
                for a in entries.flatMap(\.attachments) where topicIndex[a.canvasID] == nil {
                    topicIndex[a.canvasID] = FileNameHint(displayName: a.name, folderPath: Self.attachmentsFolder)
                }
                var doc = Self.withAttachments(t.message, t.attachments, courseID: courseID) ?? ""
                for e in entries {
                    doc += "\n<article class=\"discussion-entry\" data-depth=\"\(e.depth)\" data-entry-id=\"\(e.canvasID)\">"
                    if let who = e.authorName, !who.isEmpty { doc += "<p class=\"discussion-entry-author\">\(who)</p>" }
                    doc += Self.withAttachments(e.messageHTML, e.attachments, courseID: courseID) ?? ""
                    doc += "</article>"
                }
                let (sec, r, mo) = await localizeSection(
                    kind: "discussion", canvasKey: String(t.canvasID), canvasID: t.canvasID, title: t.title,
                    rawBody: doc.isEmpty ? nil : doc, section: .discussions, stem: String(t.canvasID),
                    updatedAt: t.updatedAt, lockedForUser: t.lockedForUser, unlockAt: t.unlockAt, lockAt: t.lockAt,
                    lockExplanation: nil, authorName: t.authorName, postedAt: t.postedAt,
                    courseID: courseID, courseDir: courseDir, media: media, prior: prior.discussions[t.canvasID], fileIndex: topicIndex, ledger: ledger)
                refs += r; mediaOutcomes += mo
                await itemDone(progress, courseID: courseID, outcomes: mo, detail: graph.name)
                discussionDrafts.append(DiscussionDraft(canvasID: t.canvasID,
                                                        lockedForUser: t.lockedForUser,
                                                        entries: entries, section: sec))
            }
        }

        // --- modules: external-tool placeholders ---
        for m in graph.modules {
            mark("module", String(m.canvasID))
            // Body links to `/modules/:id` resolve to this page.
            let modulePage = courseDir.appendingPathComponent(DefaultPathPlanner().module(id: m.canvasID))
            try? FileManager.default.createDirectory(at: modulePage.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? Data(ModuleItemStub.moduleHTML(name: m.name, items: m.items.map {
                (id: $0.canvasID, title: $0.title, indent: $0.indent)
            }).utf8).write(to: modulePage, options: .atomic)
            for it in m.items {
                mark("moduleItem", String(it.canvasID))
                // Body links to `/modules/items/:id` resolve to this stub.
                let stub = courseDir.appendingPathComponent(ModuleItemStub.relativePath(itemID: it.canvasID))
                try? FileManager.default.createDirectory(at: stub.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                // A Studio video linked straight from a module is saved like a page embed.
                var localVideo: String?
                if it.kindRaw == "ExternalTool", media.canvasStudio == .downloadWhenPermitted,
                   let url = it.externalURL,
                   let studio = YouTubeAndMediaDetector.studioLaunch(from: url) {
                    if case .success(let rel) = await pipeline.localizeStudioVideo(
                        courseID: courseID, launchURL: studio.url, mediaID: studio.mediaID,
                        title: it.title, courseDir: courseDir, maxHeight: media.maxVideoHeight,
                        saveAudio: media.saveLectureAudio, transcribe: media.transcribeLectures) {
                        localVideo = rel
                        await progress.countVideo(rel)
                    }
                }
                try? Data(ModuleItemStub.html(kind: it.kindRaw, title: it.title,
                                              contentID: it.contentID, pageSlug: it.pageURLSlug,
                                              externalURL: it.externalURL,
                                              fileIndex: fileIndex, localVideo: localVideo,
                                              captions: localVideo.map { Captions.saved(forVideo: $0, courseDir: courseDir) } ?? [],
                                              audio: localVideo.flatMap { Captions.savedAudio(forVideo: $0, courseDir: courseDir) }).utf8)
                    .write(to: stub, options: .atomic)
                let isExternal = it.kindRaw == "ExternalTool" || it.kindRaw == "ExternalUrl"
                if localVideo == nil, isExternal, let url = it.externalURL, !url.isEmpty {
                    placeholders.append(PlaceholderDraft(
                        canvasID: "module_item_\(it.canvasID)",
                        vendor: externalVendor(for: url),
                        title: it.title, launchURL: url,
                        contextDescription: m.name, weblocRelativePath: nil))
                }
            }
        }

        // --- files: verdict, pre-download supersede-copy, synthetic refs ---
        var fileDrafts: [FileDraft] = []
        var unchangedFileIDs = Set<Int>()
        var supersededByPlanned: [String: String] = [:]
        var tooBig = Set<Int>()   // over the size limit: not fetched through page links either
        let filesDir = layout.filesDirectory(forCourseDir: courseDir)
        for f in graph.files {
            if cancellation.isCancelled { break }
            mark("file", String(f.canvasID))
            let planned = Self.plannedFilePath(for: f, filesDir: filesDir, courseDir: courseDir,
                                               folderFullNames: graph.folderFullNames, layout: layout)
            let ep = prior.fileNodes[f.canvasID]
            let v = SyncDiff.decide(
                local: ep?.local() ?? SyncDiff.Local(exists: false),
                remote: SyncDiff.Remote(updatedAt: f.updatedAt, etag: ep?.etag, contentHash: f.md5,
                                        sizeBytes: f.size, priorSizeBytes: ep?.sizeBytes,
                                        lockedForUser: f.lockedForUser, unlockAt: f.unlockAt, lockAt: f.lockAt))
            // Over the size limit and not saved yet: neither this list nor a
            // page's link fetches it, and its draft keeps no date or hash so
            // a later sync with a higher limit downloads it.
            let wanted: Set<SyncAction> = [.create, .updateRevision, .retryFailed]
            let savedBefore = ep?.localPath.map { FileManager.default.fileExists(atPath: layout.root.appendingPathComponent($0).path) } ?? false
            if media.maxFileBytes > 0, f.size > media.maxFileBytes, wanted.contains(v.action), !savedBefore {
                tooBig.insert(f.canvasID)
                let reason = "not downloaded: \(ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file)) is over your size limit"
                await ledger.recordSkipped(kind: "file", canvasKey: String(f.canvasID), reason: "\(f.name): \(reason)")
                fileDrafts.append(FileDraft(
                    canvasID: f.canvasID, name: f.name, parentCanvasID: f.folderId,
                    fullPath: (graph.folderFullNames[f.folderId ?? -1].map { $0 + "/" } ?? "") + f.name,
                    // Size 0: nothing saved; with no date either, the next sync's
                    // diff can't read it as "unchanged" and fetches it once allowed.
                    contentType: f.contentType, sizeBytes: 0, canvasUpdatedAt: nil,
                    canvasURL: f.url, lockedForUser: f.lockedForUser, hiddenForUser: f.hiddenForUser,
                    unlockAt: f.unlockAt, lockAt: f.lockAt, md5: nil,
                    plannedRelativePath: planned, verdict: v.action, reason: reason))
                continue
            }
            // The student's own edits: kept beside the file before a new version
            // takes its place (pages link to the live path), whatever the
            // keep-old-versions setting says, and not kept twice.
            var keptEdits: String?
            if v.action == .updateRevision, let lp = ep?.localPath {
                do {
                    keptEdits = try RetentionPolicy.keepStudentEdits(live: layout.root.appendingPathComponent(lp),
                                                                    recordedSHA256: prior.assetsByPath[lp]?.sha256)
                } catch {
                    // Couldn't keep their copy: leave the file as it is this time.
                    await ledger.record(kind: "file", canvasKey: String(f.canvasID), phase: .downloadingAssets,
                                        message: "\(f.name) has a new version, but your edited copy couldn't be kept "
                                            + "(\(error.localizedDescription)), so it wasn't replaced")
                    continue
                }
            }
            switch v.action {
            case .create, .updateRevision, .retryFailed:
                if let kept = keptEdits {
                    await ledger.recordKeptEdit(canvasKey: String(f.canvasID),
                                                message: "\(f.name) has a new version; your edited copy is kept as \(kept)")
                } else if v.action == .updateRevision, media.keepSupersededRevisions, let lp = ep?.localPath {
                    let sp = RetentionPolicy.supersededRelativePath(forLive: lp, revision: ep?.revision ?? 0)
                    let src = layout.root.appendingPathComponent(lp)
                    let dst = layout.root.appendingPathComponent(sp)
                    if FileManager.default.fileExists(atPath: src.path) {
                        try? FileManager.default.createDirectory(at: dst.deletingLastPathComponent(),
                                                                 withIntermediateDirectories: true)
                        try? FileManager.default.removeItem(at: dst)
                        try? FileManager.default.copyItem(at: src, to: dst)
                        supersededByPlanned[planned] = sp
                    }
                }
                // `f.url` is often empty for locked / restricted files; the
                // downloader synthesises `/files/:id/download?download_frd=1`
                // from `canvasFileID` anyway, so a missing URL must not drop
                // the file silently.
                refs.append(DiscoveredAssetRef(kind: .file, originalURL: f.url ?? "",
                                               canvasFileID: f.canvasID, plannedRelativePath: planned))
            case .unchanged, .relock:
                unchangedFileIDs.insert(f.canvasID)
            case .orphan:
                break
            }
            fileDrafts.append(FileDraft(
                canvasID: f.canvasID, name: f.name, parentCanvasID: f.folderId,
                fullPath: (graph.folderFullNames[f.folderId ?? -1].map { $0 + "/" } ?? "") + f.name,
                contentType: f.contentType, sizeBytes: f.size, canvasUpdatedAt: f.updatedAt,
                canvasURL: f.url, lockedForUser: f.lockedForUser, hiddenForUser: f.hiddenForUser,
                unlockAt: f.unlockAt, lockAt: f.lockAt, md5: f.md5,
                plannedRelativePath: planned, verdict: v.action, reason: v.reason))
        }

        // --- download assets (bounded concurrency lives inside the pipeline) ---
        var assetOutcomes: [AssetOutcome] = []
        var bytes: Int64 = 0
        var batchFailures: [FailureEntry] = []
        if !refs.isEmpty, !cancellation.isCancelled {
            // Files already reported unavailable would only fail again, and a
            // redone page's links to unchanged files already on disk need nothing.
            let deduped = Self.dedupeRefs(refs).filter { ref in
                guard let id = ref.canvasFileID else { return true }
                if graph.unavailableFileIDs.contains(id) || tooBig.contains(id) { return false }
                return !(unchangedFileIDs.contains(id)
                         && FileManager.default.fileExists(
                            atPath: courseDir.appendingPathComponent(ref.plannedRelativePath).path))
            }
            // One Canvas file can be wanted at two paths (a group file that is
            // also the student's submission): it downloads once, then is copied.
            let otherPaths = Self.otherPlannedPaths(refs, kept: deduped)
            await report(.downloadingAssets, courseID: courseID, total: deduped.count,
                         detail: "\(deduped.count) asset(s)", bytes: await progress.bytes)
            let byOriginal = Dictionary(deduped.map { ($0.originalURL, $0) }, uniquingKeysWith: { a, _ in a })
            let byPlanned = Dictionary(deduped.map { ($0.plannedRelativePath, $0) }, uniquingKeysWith: { a, _ in a })
            let results = await pipeline.fetchAssets(deduped, courseID: courseID, into: courseDir)
            for (key, res) in results {
                switch res {
                case .success(let df):
                    let rel = layout.relativePath(for: df.url)
                    let ref = byPlanned[rel] ?? byOriginal[key] ?? byPlanned[key]
                    let planned = ref?.plannedRelativePath ?? (rel.isEmpty ? key : rel)
                    bytes += max(0, df.bytes)
                    assetOutcomes.append(AssetOutcome(
                        relativePath: rel.isEmpty ? planned : rel,
                        sourceURL: ref?.originalURL ?? key, canvasFileID: ref?.canvasFileID,
                        originRole: Self.role(for: ref?.kind),
                        sha256: df.sha256, etag: df.etag, mimeType: df.mimeType,
                        bytes: max(0, df.bytes), state: .complete, lastError: nil,
                        isPresignedRedirect: df.followedPresignedRedirect, canvasUpdatedAt: nil,
                        supersedesRelativePath: supersededByPlanned[planned]))
                    for other in ref?.canvasFileID.flatMap({ otherPaths[$0] }) ?? [] {
                        let dest = courseDir.appendingPathComponent(other)
                        if !FileManager.default.fileExists(atPath: dest.path) {
                            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                                     withIntermediateDirectories: true)
                            // APFS clones the file: a second path costs no extra space.
                            try? FileManager.default.copyItem(at: df.url, to: dest)
                        }
                        guard FileManager.default.fileExists(atPath: dest.path) else { continue }
                        assetOutcomes.append(AssetOutcome(
                            relativePath: layout.relativePath(for: dest),
                            sourceURL: ref?.originalURL ?? key, canvasFileID: ref?.canvasFileID,
                            originRole: Self.role(for: ref?.kind),
                            sha256: df.sha256, etag: df.etag, mimeType: df.mimeType,
                            bytes: max(0, df.bytes), state: .complete, lastError: nil,
                            isPresignedRedirect: df.followedPresignedRedirect, canvasUpdatedAt: nil,
                            supersedesRelativePath: nil))
                    }
                case .failure(let err):
                    let ref = byOriginal[key] ?? byPlanned[key]
                    // `plannedRelativePath` is course-dir-relative; every other
                    // `AssetOutcome.relativePath` (and `LocalAsset.relativePath`)
                    // is archive-root-relative. Remap so a failed row points
                    // where a later `verifyOnDisk` / retry will actually look.
                    let planned = ref.map {
                        layout.relativePath(for: courseDir.appendingPathComponent($0.plannedRelativePath))
                    } ?? key
                    let msg = FailureLedger.redact("\(err)")
                    batchFailures.append(FailureEntry(kind: "asset", canvasKey: key,
                                                      phase: SyncProgress.Phase.downloadingAssets.rawValue,
                                                      message: msg))
                    assetOutcomes.append(AssetOutcome(
                        relativePath: planned, sourceURL: ref?.originalURL ?? key,
                        canvasFileID: ref?.canvasFileID, originRole: Self.role(for: ref?.kind),
                        sha256: nil, etag: nil, mimeType: nil, bytes: 0, state: .failed,
                        lastError: msg, isPresignedRedirect: false, canvasUpdatedAt: nil,
                        supersedesRelativePath: nil))
                }
            }
        }

        // Lecture videos are saved during page localization, outside the asset batch.
        let videoBytes = await progress.bytes
        if !refs.isEmpty {
            await report(.downloadingAssets, courseID: courseID, completed: assetOutcomes.count,
                         total: assetOutcomes.count, detail: "\(assetOutcomes.count) asset(s)",
                         bytes: videoBytes + bytes)
        }
        bytes += videoBytes

        // --- video / placeholder accounting (pipeline already did the work) ---
        if !mediaOutcomes.isEmpty {
            await report(.localizingVideos, courseID: courseID, detail: "\(mediaOutcomes.count) media outcome(s)")
            for (i, mo) in mediaOutcomes.enumerated() {
                switch mo {
                case let .placeholderCard(vendor, rel):
                    placeholders.append(PlaceholderDraft(
                        canvasID: "media_\(courseID)_\(i)", vendor: externalVendor(for: vendor),
                        title: vendor, launchURL: "", contextDescription: graph.name,
                        weblocRelativePath: rel))
                case let .failed(reason):
                    batchFailures.append(FailureEntry(kind: "media", canvasKey: "\(courseID)#\(i)",
                                                      phase: SyncProgress.Phase.localizingVideos.rawValue,
                                                      message: reason))
                default:
                    break
                }
            }
        }

        if !batchFailures.isEmpty { await ledger.record(contentsOf: batchFailures) }

        return CourseSyncResult(
            courseCanvasID: courseID, accountName: graph.accountName, gradingScale: graph.gradingScale,
            name: graph.name, courseCode: code, term: graph.term,
            defaultView: graph.defaultView, startAt: graph.startAt, endAt: graph.endAt,
            courseUpdatedAt: graph.courseUpdatedAt, courseContentHash: courseContentHash,
            bannerRelativePath: bannerRelativePath,
            syllabus: syllabus, tabs: graph.tabs, modules: graph.modules, pages: pageDrafts,
            assignments: assignmentDrafts, assignmentGroups: graph.assignmentGroups,
            announcements: announcementDrafts,
            discussions: discussionDrafts, folders: graph.folders, files: fileDrafts,
            assetOutcomes: assetOutcomes, placeholders: placeholders, bytesDownloaded: bytes,
            perItemFailures: batchFailures, seenKeys: seen)
    }

    // MARK: Static leaf helpers

    /// Writes `inbox/index.html` with every Inbox conversation (received, sent
    /// and archived) and saves message attachments beside it, once each.
    nonisolated func syncInbox(ledger: FailureLedger) async {
        var byID: [Int: Int] = [:]
        for scope in ["", "sent", "archived"] {
            let query = [canvasQ("per_page", "100")] + (scope.isEmpty ? [] : [canvasQ("scope", scope)])
            for c in await guardedList("inbox", scope.isEmpty ? "inbox" : scope, ledger, {
                try await api.all(canvasReq("conversations", query), as: CanvasDTO.Conversation.self)
            }) ?? [] { byID[c.id.int] = c.id.int }
        }
        var conversations: [CanvasConversationDTO] = []
        for id in byID.keys.sorted() {
            guard let (data, _) = await guarded("inbox", "\(id)", .fetchingMetadata, ledger, {
                try await api.data(for: canvasReq("conversations/\(id)"))
            }), let c = await guarded("inbox", "\(id)", .fetchingMetadata, ledger, {
                try makeDecoder().decode(CanvasDTO.Conversation.self, from: data)
            }) else { continue }
            conversations.append(c)
        }
        // Lists refused as signed out come back empty; writing them would
        // replace the saved inbox with an empty one.
        if signInWatch.signedOut { return }

        let inbox = layout.root.appendingPathComponent("inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox.appendingPathComponent("attachments"),
                                                 withIntermediateDirectories: true)
        var saved: [Int: String] = [:]
        let base = api.environment.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for a in conversations.flatMap({ ($0.messages ?? []).flatMap { $0.attachments ?? [] } }) where saved[a.id.int] == nil {
            let rel = "attachments/\(a.id.int)-\(PathSanitizer.component(a.displayName ?? a.filename ?? "attachment"))"
            let dest = inbox.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: dest.path) { saved[a.id.int] = rel; continue }
            guard let url = URL(string: "\(base)/files/\(a.id.int)/download?download_frd=1") else { continue }
            if await guarded("inboxAttachment", "\(a.id.int)", .downloadingAssets, ledger, {
                try await api.downloadFile(canvasFileID: a.id.int, downloadURL: url, into: dest,
                                           expectedETag: nil, progress: nil)
            }) != nil { saved[a.id.int] = rel }
        }
        let html = InboxPage.html(conversations) { saved[$0.id.int] }
        do { try Data(html.utf8).write(to: inbox.appendingPathComponent("index.html"), options: .atomic) }
        catch { await ledger.record(kind: "inbox", canvasKey: "index", phase: .localizingHTML, error: error) }
    }

    /// Files, pages and discussions the student can see in one of their groups.
    /// Lists a group hides from students are skipped, not failures.
    nonisolated func fetchGroup(_ g: CanvasGroupDTO, ledger: FailureLedger) async -> GroupRaw {
        let gid = g.id.int
        let key = "group-\(gid)"
        let files = await guardedList("groupFile", key, ledger, {
            try await api.all(canvasReq("groups/\(gid)/files", [canvasQ("per_page", "100")]), as: CanvasDTO.File.self)
        }) ?? []
        var pages: [(title: String, body: String)] = []
        for p in await guardedList("groupPage", key, ledger, {
            try await api.all(canvasReq("groups/\(gid)/pages", [canvasQ("per_page", "100")]), as: CanvasDTO.Page.self)
        }) ?? [] {
            let slug = p.url
            guard let (data, _) = await guarded("groupPage", "\(key)/\(slug)", .fetchingMetadata, ledger, {
                try await api.data(for: canvasReq("groups/\(gid)/pages/\(slug)"))
            }), let full = try? makeDecoder().decode(CanvasDTO.Page.self, from: data) else { continue }
            pages.append((title: full.title ?? slug, body: full.body ?? ""))
        }
        let topics = (await guardedList("groupDiscussion", key, ledger, {
            try await api.all(canvasReq("groups/\(gid)/discussion_topics", [canvasQ("per_page", "100")]),
                              as: CanvasDTO.DiscussionTopic.self)
        }) ?? []).map { (title: $0.title ?? "Discussion", message: $0.message ?? "") }
        return GroupRaw(group: g, files: files, pages: pages, topics: topics)
    }

    /// A quiz's questions, or why there are none. A refusal is the normal case
    /// for students, so it is a note on the page, not a sync failure.
    nonisolated func fetchQuizQuestions(_ quiz: CanvasQuizDTO, courseID: Int) async -> QuizRaw {
        do {
            let questions = try await api.all(
                canvasReq("courses/\(courseID)/quizzes/\(quiz.id.int)/questions", [canvasQ("per_page", "100")]),
                as: CanvasDTO.QuizQuestion.self)
            return QuizRaw(quiz: quiz, questions: questions, questionsUnavailable: nil)
        } catch CanvasAPIError.http(let status, _, _) where status == 401 || status == 403 {
            return QuizRaw(quiz: quiz, questions: [],
                           questionsUnavailable: "Canvas doesn't let students download this quiz's questions, so they aren't in the archive.")
        } catch {
            return QuizRaw(quiz: quiz, questions: [],
                           questionsUnavailable: "The questions couldn't be downloaded (\(error)).")
        }
    }

    /// Bump when a change to the asset pipeline or link resolver should
    /// re-localize every page once. 2 (2026-10-28): Studio/uploaded videos,
    /// real file names, attachments, module pages, offline link cards.
    /// 3 (2026-10-29): caption tracks and transcripts under Studio videos.
    /// 4 (2026-10-29): YouTube downloads (an invalid yt-dlp flag made every
    /// one fail, and those pages were stored as done).
    nonisolated static let localizerRevision = ":r4"

    /// The part of a page's hash that says how it was localized: the media
    /// settings that change a page's HTML, and the localizer revision.
    nonisolated static func localizerKey(_ media: MediaPreferences) -> String {
        "|yt=\(media.youtube.rawValue),studio=\(media.canvasStudio.rawValue),"
            + "tools=\(media.externalTools.rawValue)" + localizerRevision
    }

    /// Appended to a page's hash when one of its videos failed to download.
    nonisolated static let retryMarker = "|retry"

    /// Whether a stored page hash was made by this localizer with these settings.
    nonisolated static func savedWithCurrentLocalizer(_ storedHash: String?, media: MediaPreferences) -> Bool {
        storedHash?.hasSuffix(localizerKey(media)) ?? false
    }

    /// Lecture videos downloaded at once during a sync's prefetch.
    nonisolated static let parallelVideoDownloads = 3

    /// Every Studio video a course's bodies and module items launch, once each
    /// (by media id), with the title the page or item gives it.
    nonisolated static func studioLaunches(in graph: CourseGraph) -> [(url: URL, mediaID: String, title: String?)] {
        var bodies = graph.pages.compactMap(\.body) + graph.assignments.compactMap(\.description)
            + graph.topics.compactMap(\.message)
        if let syllabus = graph.syllabusBody { bodies.append(syllabus) }
        let links = graph.modules.flatMap(\.items).filter { $0.kindRaw == "ExternalTool" }
            .compactMap { item in item.externalURL.map { (url: $0, title: item.title) } }
        return studioLaunches(bodies: bodies, moduleLinks: links)
    }

    nonisolated static func studioLaunches(bodies: [String], moduleLinks: [(url: String, title: String)])
        -> [(url: URL, mediaID: String, title: String?)] {
        var seen = Set<String>()
        var out: [(url: URL, mediaID: String, title: String?)] = []
        func add(_ url: URL, _ mediaID: String, _ title: String?) {
            if seen.insert(mediaID).inserted { out.append((url, mediaID, title)) }
        }
        let detector = YouTubeAndMediaDetector(canvasHost: nil)
        for body in bodies {
            for m in detector.matches(in: body) {
                if let launch = m.studioLaunchURL, let id = m.studioMediaID { add(launch, id, m.title) }
            }
        }
        for link in moduleLinks {
            if let studio = YouTubeAndMediaDetector.studioLaunch(from: link.url) { add(studio.url, studio.mediaID, link.title) }
        }
        return out
    }

    /// Reports one more page / assignment / quiz / topic finished, with the
    /// bytes of lecture videos it saved.
    nonisolated func itemDone(_ progress: CourseProgress, courseID: Int,
                              outcomes: [MediaRewriteOutcome], detail: String) async {
        for case let .localizedVideo(rel) in outcomes { await progress.countVideo(rel) }
        let (done, total, bytes) = await progress.itemDone()
        await report(.localizingHTML, courseID: courseID, completed: done, total: total,
                     detail: detail, bytes: bytes)
    }

    /// Gives files that would be saved to the same path a unique name by adding
    /// their Canvas id (`Week 1 (9311773).pdf`). Canvas never allows two files of
    /// one name in a folder, but files found by id carry no folder, so without
    /// this one would silently overwrite the other on disk.
    nonisolated static func disambiguatedNames(_ files: [FileRaw],
                                               folderFullNames: [Int: String]) -> [FileRaw] {
        func key(_ f: FileRaw) -> String {
            DefaultPathPlanner().file(id: f.canvasID, displayName: f.name,
                                      folderPath: f.folderId.flatMap { folderFullNames[$0] }).lowercased()
        }
        let counts = Dictionary(files.map { (key($0), 1) }, uniquingKeysWith: +)
        return files.map { f in
            guard counts[key(f), default: 0] > 1 else { return f }
            var g = f
            let url = URL(fileURLWithPath: f.name)
            let ext = url.pathExtension
            let stem = ext.isEmpty ? f.name : url.deletingPathExtension().lastPathComponent
            g.name = ext.isEmpty ? "\(stem) (\(f.canvasID))" : "\(stem) (\(f.canvasID)).\(ext)"
            return g
        }
    }

    /// Canvas file ids a body links to (`/files/123`, `/files/123/download`,
    /// `/courses/9/files/123?wrap=1`, an uploaded video's `/media_attachments_iframe/123`).
    nonisolated static func referencedFileIDs(inHTML html: String) -> [Int] {
        guard let re = try? NSRegularExpression(pattern: #"/(?:files|media_attachments_iframe)/([0-9]+)(?![0-9])"#)
        else { return [] }
        let ns = html as NSString
        return re.matches(in: html, range: NSRange(location: 0, length: ns.length))
            .compactMap { Int(ns.substring(with: $0.range(at: 1))) }
    }

    /// Course-relative folder (under `files/`) for topic and reply attachments.
    nonisolated static let attachmentsFolder = "attachments"

    /// `body` followed by an "Attachments" list of `/files/:id/download` links.
    /// The body localizer resolves each link like any other Canvas file
    /// reference: it downloads the file and repoints the link at the local copy.
    nonisolated static func withAttachments(_ body: String?, _ attachments: [AttachmentRaw],
                                            courseID: Int) -> String? {
        guard !attachments.isEmpty else { return body }
        let items = attachments.map { a in
            "<li><a href=\"/courses/\(courseID)/files/\(a.canvasID)/download\">"
                + HTMLParsing.encodeText(a.name) + "</a></li>"
        }.joined()
        return (body ?? "") + "\n<div class=\"canvas-attachments\"><p><strong>Attachments</strong></p><ul>"
            + items + "</ul></div>"
    }

    nonisolated static func flattenEntries(_ nodes: [DiscussionViewPayload.Node],
                                           depth: Int, parent: Int?) -> [DiscussionEntryDraft] {
        var out: [DiscussionEntryDraft] = []
        for n in nodes {
            out.append(DiscussionEntryDraft(
                canvasID: n.id, parentID: parent, authorName: n.userName,
                messageHTML: (n.deleted ?? false) ? "<p><em>[deleted]</em></p>" : n.message,
                createdAt: n.createdAt, updatedAt: n.updatedAt, depth: depth,
                attachments: (n.deleted ?? false) ? []
                    : ((n.attachments ?? []) + (n.attachment.map { [$0] } ?? [])).compactMap(AttachmentRaw.init)))
            if let kids = n.replies, !kids.isEmpty {
                out += flattenEntries(kids, depth: depth + 1, parent: n.id)
            }
        }
        return out
    }

    /// - Important: Returns a path **relative to `courseDir`**, matching
    ///   `DiscoveredAssetRef.plannedRelativePath`'s contract
    ///   (`AssetPipeline.downloadOne` does `courseDir.appendingPathComponent(ref.plannedRelativePath)`).
    ///   `layout.relativePath(for:)` returns an *archive-root*-relative path
    ///   (e.g. `"courses/Foo-123/files/Readings/x.pdf"`), so using it directly
    ///   here and feeding the result into `plannedRelativePath` double-nests
    ///   the course directory when `AssetPipeline` appends it onto `courseDir`
    ///   a second time — strip the course-dir prefix back off before
    ///   returning.
    nonisolated static func plannedFilePath(for f: FileRaw, filesDir: URL, courseDir: URL,
                                            folderFullNames: [Int: String],
                                            layout: any ArchiveLayoutProviding) -> String {
        // Same planner `CanvasReferenceResolver` uses for `/files/:id` links in
        // bodies, so a link and the file it points at can never disagree (the
        // two used different sanitizers: `a:b.pdf` was `ab.pdf` in the link and
        // `a-b.pdf` on disk). Course-dir-relative, like `plannedRelativePath`.
        DefaultPathPlanner().file(id: f.canvasID, displayName: f.name,
                                  folderPath: f.folderId.flatMap { folderFullNames[$0] })
    }

    /// For each Canvas file id, the planned paths other than the one `kept` downloads to.
    nonisolated static func otherPlannedPaths(_ refs: [DiscoveredAssetRef],
                                              kept: [DiscoveredAssetRef]) -> [Int: [String]] {
        let keptPath = Dictionary(kept.compactMap { r in r.canvasFileID.map { ($0, r.plannedRelativePath) } },
                                  uniquingKeysWith: { a, _ in a })
        var out: [Int: [String]] = [:]
        for r in refs {
            guard let id = r.canvasFileID, !r.plannedRelativePath.isEmpty,
                  r.plannedRelativePath != keptPath[id],
                  !(out[id] ?? []).contains(r.plannedRelativePath) else { continue }
            out[id, default: []].append(r.plannedRelativePath)
        }
        return out
    }

    nonisolated static func dedupeRefs(_ refs: [DiscoveredAssetRef]) -> [DiscoveredAssetRef] {
        var seen = Set<String>()
        var out: [DiscoveredAssetRef] = []
        for r in refs {
            let k = r.canvasFileID.map { "id:\($0)" } ?? "url:\(r.originalURL)"
            if seen.insert(k).inserted { out.append(r) }
        }
        return out
    }

    nonisolated static func role(for kind: DiscoveredAssetRef.Kind?) -> LocalAsset.OriginRole {
        switch kind {
        case .image: return .embeddedImage
        case .file: return .courseFile
        case .annotatedPDF: return .submissionUpload
        case .media: return .localizedVideo
        case .stylesheet, .script: return .viewerAsset
        case .canvasObjectReference, .internalDocumentLink, .none: return .embeddedImage
        }
    }

    nonisolated static func inferredImageExtension(contentType: String?, url: URL) -> String {
        if let ct = contentType?.lowercased() {
            if ct.contains("png") { return "png" }
            if ct.contains("jpeg") || ct.contains("jpg") { return "jpg" }
            if ct.contains("gif") { return "gif" }
            if ct.contains("webp") { return "webp" }
        }
        let ext = url.pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "gif", "webp"].contains(ext) ? ext : "jpg"
    }
}

// =============================================================================
// MARK: - Private: apply results to SwiftData (actor-isolated writes only)
// =============================================================================

struct AppliedCourse {
    var indexDocs: [IndexDocument] = []
    var orphanedIndexIDs: [String] = []
    var bytesDownloaded: Int64 = 0
    var itemsDiscovered: Int = 0
    var itemsUpdated: Int = 0
}

extension IncrementalSyncEngine {

    /// Turn one `CourseSyncResult` into SwiftData rows. Runs on the engine's
    /// isolated context; every `@Model` touched here stays here.
    func applyCourseResult(_ r: CourseSyncResult,
                           into archive: Archive,
                           prior: CoursePriorState,
                           ledger: FailureLedger) -> AppliedCourse {
        var out = AppliedCourse()
        let now = Date.now

        // ---- course row + scalars ----
        let course: Course
        if let c = archive.courses.first(where: { $0.canvasID == r.courseCanvasID }) {
            course = c
        } else {
            let c = Course(canvasID: r.courseCanvasID, name: r.name, courseCode: r.courseCode)
            c.archive = archive
            archive.courses.append(c)
            context.insert(c)
            course = c
        }
        course.name = r.name
        course.accountName = r.accountName
        if let scale = r.gradingScale { course.gradingScale = scale }
        course.courseCode = r.courseCode
        course.term = r.term
        course.defaultView = r.defaultView
        course.startAt = r.startAt
        course.endAt = r.endAt
        if let banner = r.bannerRelativePath { course.bannerImageLocalPath = banner }
        var cMeta = course.syncMeta
        cMeta.state = .fresh
        cMeta.lastFetchedAt = now
        cMeta.canvasUpdatedAt = r.courseUpdatedAt ?? cMeta.canvasUpdatedAt
        if let h = r.courseContentHash { cMeta.contentHash = h }
        cMeta.lastError = nil
        course.syncMeta = cMeta

        // ---- asset row index (single fetch) ----
        var assetIndex: [String: LocalAsset] = [:]
        if let all = try? context.fetch(FetchDescriptor<LocalAsset>()) {
            for a in all { assetIndex[a.relativePath] = a }
        }

        // ---- syllabus ----
        if let sec = r.syllabus {
            let action = Self.sectionAction(sec, prior: prior.syllabus)
            if sec.wroteFile { course.syllabusBodyLocalPath = sec.localRelativePath }
            out.itemsDiscovered += 1
            if action == .create || action == .updateRevision || action == .retryFailed { out.itemsUpdated += 1 }
            if let dp = sec.localRelativePath ?? prior.syllabus?.localPath, !dp.isEmpty {
                out.indexDocs.append(IndexDocument(id: "syllabus:\(r.courseCanvasID)",
                                                   courseCanvasID: r.courseCanvasID, kind: "syllabus",
                                                   title: "Syllabus", body: sec.plainText, deepLinkPath: dp))
            }
        }

        // ---- pages ----
        for pd in r.pages {
            let sec = pd.section
            let page = course.pages.first(where: { $0.urlSlug == pd.slug }) ?? {
                let p = Page(urlSlug: pd.slug, title: sec.title)
                p.course = course; course.pages.append(p); context.insert(p); return p
            }()
            page.title = sec.title
            page.canvasID = pd.canvasID
            page.isFrontPage = pd.isFrontPage
            page.editedAt = pd.editedAt
            if sec.wroteFile { page.localPath = sec.localRelativePath }
            applyLock(&page.lockStatus, locked: sec.lockedForUser, unlockAt: sec.unlockAt,
                      lockAt: sec.lockAt, explanation: sec.lockExplanation)
            var m = page.syncMeta
            let action = Self.sectionAction(sec, prior: prior.pages[pd.slug])
            Self.applyMeta(action, sec: sec, to: &m, now: now)
            page.syncMeta = m
            out.itemsDiscovered += 1
            if action == .create || action == .updateRevision || action == .retryFailed { out.itemsUpdated += 1 }
            if action != .orphan, let dp = page.localPath, !dp.isEmpty {
                out.indexDocs.append(IndexDocument(id: "page:\(pd.slug)", courseCanvasID: r.courseCanvasID,
                                                   kind: "page", title: sec.title, body: sec.plainText,
                                                   deepLinkPath: dp))
            }
        }

        // ---- assignment groups (weights) ----
        // Upserted before assignments so each assignment can link to its group
        // in the same pass. Weight-only data — no HTML/asset localization, no
        // separate sync-diff verdict needed; just kept current every run.
        var groupsByCanvasID: [Int: AssignmentGroup] = [:]
        for gd in r.assignmentGroups {
            let group = course.assignmentGroups.first(where: { $0.canvasID == gd.canvasID }) ?? {
                let g = AssignmentGroup(canvasID: gd.canvasID, name: gd.name,
                                        weightPercent: gd.weightPercent, position: gd.position)
                g.course = course; course.assignmentGroups.append(g); context.insert(g); return g
            }()
            group.name = gd.name
            group.weightPercent = gd.weightPercent
            group.position = gd.position
            groupsByCanvasID[gd.canvasID] = group
        }

        // ---- assignments (+ submission + rubric) ----
        for ad in r.assignments {
            let sec = ad.section
            let asg = course.assignments.first(where: { $0.canvasID == ad.canvasID }) ?? {
                let a = Assignment(canvasID: ad.canvasID, name: ad.name)
                a.course = course; course.assignments.append(a); context.insert(a); return a
            }()
            asg.name = ad.name
            asg.dueAt = ad.dueAt
            asg.lockAt = ad.lockAt
            asg.unlockAt = ad.unlockAt
            asg.pointsPossible = ad.pointsPossible
            asg.classMean = ad.classStatistics?.mean
            asg.classLow = ad.classStatistics?.min
            asg.classHigh = ad.classStatistics?.max
            asg.submissionTypes = ad.submissionTypes
            asg.htmlURL = ad.htmlURL
            asg.assignmentGroup = ad.assignmentGroupCanvasID.flatMap { groupsByCanvasID[$0] }
            if sec.wroteFile { asg.localPath = sec.localRelativePath }
            applyLock(&asg.lockStatus, locked: sec.lockedForUser, unlockAt: sec.unlockAt,
                      lockAt: sec.lockAt, explanation: sec.lockExplanation)
            applySubmission(ad.submission, to: asg, assetIndex: assetIndex)
            applyRubric(ad.rubric, to: asg)
            var m = asg.syncMeta
            let action = Self.sectionAction(sec, prior: prior.assignments[ad.canvasID])
            Self.applyMeta(action, sec: sec, to: &m, now: now)
            asg.syncMeta = m
            out.itemsDiscovered += 1
            if action == .create || action == .updateRevision || action == .retryFailed { out.itemsUpdated += 1 }
            if action != .orphan, let dp = asg.localPath, !dp.isEmpty {
                out.indexDocs.append(IndexDocument(id: "assignment:\(ad.canvasID)",
                                                   courseCanvasID: r.courseCanvasID, kind: "assignment",
                                                   title: ad.name, body: sec.plainText, deepLinkPath: dp))
            }
        }

        // ---- announcements ----
        for an in r.announcements {
            let sec = an.section
            let row = course.announcements.first(where: { $0.canvasID == an.canvasID }) ?? {
                let a = Announcement(canvasID: an.canvasID, title: sec.title)
                a.course = course; course.announcements.append(a); context.insert(a); return a
            }()
            row.title = sec.title
            row.authorName = sec.authorName
            row.postedAt = sec.postedAt
            if sec.wroteFile { row.localPath = sec.localRelativePath }
            var m = row.syncMeta
            let action = Self.sectionAction(sec, prior: prior.announcements[an.canvasID])
            Self.applyMeta(action, sec: sec, to: &m, now: now)
            row.syncMeta = m
            out.itemsDiscovered += 1
            if action == .create || action == .updateRevision || action == .retryFailed { out.itemsUpdated += 1 }
            if action != .orphan, let dp = row.localPath, !dp.isEmpty {
                out.indexDocs.append(IndexDocument(id: "announcement:\(an.canvasID)",
                                                   courseCanvasID: r.courseCanvasID, kind: "announcement",
                                                   title: sec.title, body: sec.plainText, deepLinkPath: dp))
            }
        }

        // ---- discussions (+ entries) ----
        for dd in r.discussions {
            let sec = dd.section
            let row = course.discussions.first(where: { $0.canvasID == dd.canvasID }) ?? {
                let d = DiscussionTopic(canvasID: dd.canvasID, title: sec.title)
                d.course = course; course.discussions.append(d); context.insert(d); return d
            }()
            row.title = sec.title
            row.authorName = sec.authorName
            row.postedAt = sec.postedAt
            row.lockedForUser = dd.lockedForUser
            if sec.wroteFile { row.localPath = sec.localRelativePath }
            applyEntries(dd.entries, to: row)
            var m = row.syncMeta
            let action = Self.sectionAction(sec, prior: prior.discussions[dd.canvasID])
            Self.applyMeta(action, sec: sec, to: &m, now: now)
            row.syncMeta = m
            out.itemsDiscovered += 1
            if action == .create || action == .updateRevision || action == .retryFailed { out.itemsUpdated += 1 }
            if action != .orphan, let dp = row.localPath, !dp.isEmpty {
                out.indexDocs.append(IndexDocument(id: "discussion:\(dd.canvasID)",
                                                   courseCanvasID: r.courseCanvasID, kind: "discussion",
                                                   title: sec.title, body: sec.plainText, deepLinkPath: dp))
            }
        }

        // ---- course tabs ----
        for td in r.tabs {
            let tab = course.tabs.first(where: { $0.canvasID == td.canvasID }) ?? {
                let t = CourseTab(canvasID: td.canvasID, label: td.label, position: td.position)
                t.course = course; course.tabs.append(t); context.insert(t); return t
            }()
            tab.label = td.label
            tab.position = td.position
            tab.isHidden = td.isHidden
            tab.isUnused = td.isUnused
            tab.externalURL = td.externalURL
        }

        // ---- modules + items ----
        for md in r.modules {
            let mod = course.modules.first(where: { $0.canvasID == md.canvasID }) ?? {
                let m = Module(canvasID: md.canvasID, name: md.name, position: md.position)
                m.course = course; course.modules.append(m); context.insert(m); return m
            }()
            mod.name = md.name
            mod.position = md.position
            mod.unlockAt = md.unlockAt
            mod.requireSequentialProgress = md.requireSequentialProgress
            mod.publishedState = md.publishedState
            mod.completedState = md.completedState
            var mm = mod.syncMeta
            let prev = prior.modules[md.canvasID]
            let mv = SyncDiff.decide(local: prev?.local() ?? SyncDiff.Local(exists: false),
                                     remote: SyncDiff.Remote(updatedAt: md.updatedAt, contentHash: md.contentHash))
            mm.lastFetchedAt = now
            switch mv.action {
            case .create: mm.state = .updated
            case .updateRevision, .retryFailed: mm.state = .updated; mm.revision += 1
            case .unchanged, .relock: mm.state = .fresh
            case .orphan: mm.state = .orphaned
            }
            if let h = md.contentHash { mm.contentHash = h }
            if let u = md.updatedAt { mm.canvasUpdatedAt = u }
            mod.syncMeta = mm
            out.itemsDiscovered += 1

            for itd in md.items {
                let item = mod.items.first(where: { $0.canvasID == itd.canvasID }) ?? {
                    let i = ModuleItem(canvasID: itd.canvasID, title: itd.title, position: itd.position,
                                       kind: ModuleItem.Kind(rawValue: itd.kindRaw) ?? .externalURL)
                    i.module = mod; mod.items.append(i); context.insert(i); return i
                }()
                item.title = itd.title
                item.position = itd.position
                item.indent = itd.indent
                item.kindRaw = itd.kindRaw
                item.contentID = itd.contentID
                item.pageURLSlug = itd.pageURLSlug
                item.externalURL = itd.externalURL
                item.completionRequirement = itd.completionRequirement
                item.completed = itd.completed
                applyLock(&item.lockStatus, locked: itd.lockedForUser, unlockAt: itd.unlockAt,
                          lockAt: itd.lockAt, explanation: itd.lockExplanation)
                var im = item.syncMeta
                let prevItem = prior.moduleItems[itd.canvasID]
                let iv = SyncDiff.decide(local: prevItem?.local() ?? SyncDiff.Local(exists: false),
                                         remote: SyncDiff.Remote(updatedAt: itd.updatedAt, contentHash: itd.contentHash,
                                                                 lockedForUser: itd.lockedForUser,
                                                                 unlockAt: itd.unlockAt, lockAt: itd.lockAt))
                im.lastFetchedAt = now
                switch iv.action {
                case .create: im.state = .updated
                case .updateRevision, .retryFailed: im.state = .updated; im.revision += 1
                case .unchanged, .relock: im.state = .fresh
                case .orphan: im.state = .orphaned
                }
                if let h = itd.contentHash { im.contentHash = h }
                if let u = itd.updatedAt { im.canvasUpdatedAt = u }
                item.syncMeta = im
                out.itemsDiscovered += 1
            }
        }

        // ---- folders ----
        for fd in r.folders {
            let node = course.fileTree.first(where: { $0.isFolder && $0.canvasID == fd.canvasID }) ?? {
                let n = FileNode(canvasID: fd.canvasID, isFolder: true, name: fd.name, fullPath: fd.fullPath)
                n.course = course; course.fileTree.append(n); context.insert(n); return n
            }()
            node.name = fd.name
            node.parentCanvasID = fd.parentCanvasID
            node.fullPath = fd.fullPath
            node.canvasUpdatedAt = fd.updatedAt
            node.lockedForUser = fd.lockedForUser
            node.hiddenForUser = fd.hiddenForUser
        }

        // ---- assets ----
        for o in r.assetOutcomes {
            out.bytesDownloaded += max(0, o.bytes)
            if let a = assetIndex[o.relativePath] {
                if let sp = o.supersedesRelativePath { a.supersedesRelativePath = sp }
                let shaChanged = o.sha256 != nil && a.sha256 != nil && o.sha256 != a.sha256
                if o.state == .complete, (o.supersedesRelativePath != nil || shaChanged) {
                    a.revision += 1
                    out.itemsUpdated += 1
                }
                if o.state == .complete {
                    if let s = o.sha256 { a.sha256 = s }
                    if let e = o.etag { a.etag = e }
                    if let mt = o.mimeType { a.mimeType = mt }
                    if o.bytes > 0 { a.sizeBytes = o.bytes }
                    a.lastDownloadedAt = now
                    a.downloadState = .complete
                    a.lastError = nil
                } else {
                    a.downloadState = o.state
                    a.lastError = o.lastError
                }
                a.isPresignedRedirect = a.isPresignedRedirect || o.isPresignedRedirect
            } else {
                let a = LocalAsset(role: o.originRole, relativePath: o.relativePath, sourceURL: o.sourceURL)
                a.sha256 = o.sha256
                a.etag = o.etag
                a.mimeType = o.mimeType
                a.sizeBytes = max(0, o.bytes)
                a.downloadState = o.state
                a.lastError = o.lastError
                a.lastDownloadedAt = (o.state == .complete) ? now : nil
                a.isPresignedRedirect = o.isPresignedRedirect
                a.supersedesRelativePath = o.supersedesRelativePath
                context.insert(a)
                assetIndex[o.relativePath] = a
                if o.state == .complete { out.itemsUpdated += 1 }
            }
        }

        // ---- file nodes (+ link asset) ----
        for fdr in r.files {
            let node = course.fileTree.first(where: { !$0.isFolder && $0.canvasID == fdr.canvasID }) ?? {
                let n = FileNode(canvasID: fdr.canvasID, isFolder: false, name: fdr.name, fullPath: fdr.fullPath)
                n.course = course; course.fileTree.append(n); context.insert(n); return n
            }()
            node.name = fdr.name
            node.parentCanvasID = fdr.parentCanvasID
            node.fullPath = fdr.fullPath
            node.contentType = fdr.contentType
            node.sizeBytes = fdr.sizeBytes
            node.canvasUpdatedAt = fdr.canvasUpdatedAt
            node.canvasURL = fdr.canvasURL
            node.lockedForUser = fdr.lockedForUser
            node.hiddenForUser = fdr.hiddenForUser
            node.unlockAt = fdr.unlockAt
            node.lockAt = fdr.lockAt
            applyLock(&node.lockStatus, locked: fdr.lockedForUser, unlockAt: fdr.unlockAt,
                      lockAt: fdr.lockAt, explanation: nil)
            if let asset = assetIndex[fdr.plannedRelativePath] {
                node.asset = asset
                if asset.role != .courseFile { asset.originRole = LocalAsset.OriginRole.courseFile.rawValue }
                if let dp = Optional(asset.relativePath), !dp.isEmpty, asset.downloadState == .complete {
                    out.indexDocs.append(IndexDocument(id: "file:\(fdr.canvasID)",
                                                       courseCanvasID: r.courseCanvasID, kind: "file",
                                                       title: fdr.name, body: fdr.name, deepLinkPath: dp))
                }
            }
        }

        // ---- external placeholders ----
        for pdr in r.placeholders {
            let row = course.placeholders.first(where: { $0.canvasID == pdr.canvasID }) ?? {
                let e = ExternalPlaceholder(canvasID: pdr.canvasID, vendor: pdr.vendor,
                                            title: pdr.title, launchURL: pdr.launchURL)
                e.course = course; course.placeholders.append(e); context.insert(e); return e
            }()
            row.vendorRaw = pdr.vendor.rawValue
            row.title = pdr.title
            row.launchURL = pdr.launchURL
            row.contextDescription = pdr.contextDescription
            row.weblocRelativePath = pdr.weblocRelativePath
        }

        // ---- orphan reconciliation (never hard-delete) ----
        reconcileOrphans(kind: "page", seen: r.seenKeys["page"] ?? [],
                         allKeys: course.pages.map { $0.urlSlug },
                         mark: { key in
            if let p = course.pages.first(where: { $0.urlSlug == key }) {
                var m = p.syncMeta
                if m.state != .orphaned { m.state = .orphaned; p.syncMeta = m; out.orphanedIndexIDs.append("page:\(key)") }
            }
        })
        reconcileOrphans(kind: "assignment", seen: r.seenKeys["assignment"] ?? [],
                         allKeys: course.assignments.map { String($0.canvasID) },
                         mark: { key in
            if let a = course.assignments.first(where: { String($0.canvasID) == key }) {
                var m = a.syncMeta
                if m.state != .orphaned { m.state = .orphaned; a.syncMeta = m; out.orphanedIndexIDs.append("assignment:\(key)") }
            }
        })
        reconcileOrphans(kind: "announcement", seen: r.seenKeys["announcement"] ?? [],
                         allKeys: course.announcements.map { String($0.canvasID) },
                         mark: { key in
            if let a = course.announcements.first(where: { String($0.canvasID) == key }) {
                var m = a.syncMeta
                if m.state != .orphaned { m.state = .orphaned; a.syncMeta = m; out.orphanedIndexIDs.append("announcement:\(key)") }
            }
        })
        reconcileOrphans(kind: "discussion", seen: r.seenKeys["discussion"] ?? [],
                         allKeys: course.discussions.map { String($0.canvasID) },
                         mark: { key in
            if let d = course.discussions.first(where: { String($0.canvasID) == key }) {
                var m = d.syncMeta
                if m.state != .orphaned { m.state = .orphaned; d.syncMeta = m; out.orphanedIndexIDs.append("discussion:\(key)") }
            }
        })
        // Files: keep the row + bytes; only stop surfacing the search hit.
        let seenFiles = r.seenKeys["file"] ?? []
        for node in course.fileTree where !node.isFolder {
            if !seenFiles.contains(String(node.canvasID)) {
                out.orphanedIndexIDs.append("file:\(node.canvasID)")
            }
        }

        return out
    }

    // MARK: apply helpers

    func applyLock(_ slot: inout LockStatus?, locked: Bool, unlockAt: Date?, lockAt: Date?, explanation: String?) {
        if let ls = slot {
            ls.lockedForUser = locked
            ls.unlockAt = unlockAt
            ls.lockAt = lockAt
            ls.lockExplanation = explanation
            ls.capturedAt = .now
        } else {
            let ls = LockStatus(lockedForUser: locked)
            ls.unlockAt = unlockAt
            ls.lockAt = lockAt
            ls.lockExplanation = explanation
            context.insert(ls)
            slot = ls
        }
    }

    func applySubmission(_ draft: SubmissionDraft?, to assignment: Assignment, assetIndex: [String: LocalAsset]) {
        guard let d = draft else { return }
        let sub = assignment.submission ?? {
            let s = Submission()
            s.assignment = assignment
            assignment.submission = s
            context.insert(s)
            return s
        }()
        sub.canvasID = d.canvasID
        sub.submittedAt = d.submittedAt
        sub.workflowState = d.workflowState
        sub.score = d.score
        sub.grade = d.grade
        sub.gradedAt = d.gradedAt
        sub.bodyHTML = d.bodyHTML
        sub.submissionType = d.submissionType
        sub.attempt = d.attempt
        sub.late = d.late
        sub.excused = d.excused
        for ref in d.attachmentRefs {
            guard let asset = assetIndex[ref.plannedRelativePath] else { continue }
            if !sub.attachments.contains(where: { $0.relativePath == asset.relativePath }) {
                asset.originRole = LocalAsset.OriginRole.submissionUpload.rawValue
                sub.attachments.append(asset)
            }
        }

        // Comments are small and effectively append-only on Canvas's side —
        // simplest correct approach is replace-in-place rather than trying to
        // diff by id (a comment has no local uniqueness constraint to diff on).
        for old in sub.comments { context.delete(old) }
        sub.comments = d.comments.map { c in
            let row = SubmissionComment(comment: c.comment)
            row.canvasID = c.canvasID
            row.authorName = c.authorName
            row.createdAt = c.createdAt
            row.submission = sub
            context.insert(row)
            return row
        }
    }

    func applyRubric(_ drafts: [RubricCriterionDraft], to assignment: Assignment) {
        guard !drafts.isEmpty else { return }
        for d in drafts {
            let crit = assignment.rubric.first(where: { $0.canvasID == d.canvasID }) ?? {
                let c = RubricCriterion(canvasID: d.canvasID, descriptionText: d.descriptionText,
                                        points: d.points, position: d.position)
                c.assignment = assignment
                assignment.rubric.append(c)
                context.insert(c)
                return c
            }()
            crit.descriptionText = d.descriptionText
            crit.longDescription = d.longDescription
            crit.points = d.points
            crit.earnedPoints = d.earnedPoints
            crit.earnedComments = d.earnedComments
            crit.position = d.position
        }
    }

    func applyEntries(_ drafts: [DiscussionEntryDraft], to topic: DiscussionTopic) {
        for d in drafts {
            let entry = topic.entries.first(where: { $0.canvasID == d.canvasID }) ?? {
                let e = DiscussionEntry(canvasID: d.canvasID, depth: d.depth)
                e.topic = topic
                topic.entries.append(e)
                context.insert(e)
                return e
            }()
            entry.parentID = d.parentID
            entry.authorName = d.authorName
            entry.messageHTML = d.messageHTML
            entry.createdAt = d.createdAt
            entry.updatedAt = d.updatedAt
            entry.depth = d.depth
        }
    }

    func reconcileOrphans(kind: String, seen: Set<String>, allKeys: [String], mark: (String) -> Void) {
        for key in Set(allKeys) where !seen.contains(key) {
            mark(key)
        }
    }

    static func sectionAction(_ sec: HTMLSectionDraft, prior: EntityPrior?) -> SyncAction {
        guard let p = prior, p.exists else { return .create }
        if p.state == .failed { return .retryFailed }
        if !sec.wroteFile { return .unchanged }
        if let ph = p.contentHash, let nh = sec.rawBodyHash, ph == nh { return .unchanged }
        return .updateRevision
    }

    static func applyMeta(_ action: SyncAction, sec: HTMLSectionDraft, to meta: inout SyncMeta, now: Date) {
        meta.lastFetchedAt = now
        switch action {
        case .create:
            meta.state = .updated
        case .updateRevision, .retryFailed:
            meta.state = .updated
            meta.revision += 1
        case .unchanged, .relock:
            meta.state = .fresh
        case .orphan:
            meta.state = .orphaned
        }
        if action != .orphan {
            if let h = sec.rawBodyHash { meta.contentHash = h }
            if let e = sec.etag { meta.etag = e }
            if let u = sec.updatedAt { meta.canvasUpdatedAt = u }
            meta.lastError = nil
        }
    }

    // MARK: Retention

    /// Verify every asset on disk, then — only when the archive is configured
    /// *not* to keep superseded revisions — remove the superseded files we hold
    /// and clear the pointer. With `keepSupersededRevisions` on (the default)
    /// nothing is ever removed.
    func applyRetention() {
        _ = try? verifyOnDisk()
        guard !media.keepSupersededRevisions else { return }
        guard let assets = try? context.fetch(FetchDescriptor<LocalAsset>()) else { return }
        let policy = RetentionPolicy(media: media)
        for a in assets {
            guard let sp = a.supersedesRelativePath else { continue }
            let files = [RetentionPolicy.RevisionFile(relativePath: sp, revision: a.revision,
                                                      supersededAt: a.lastDownloadedAt)]
            for f in policy.prunableRevisions(for: files) {
                try? FileManager.default.removeItem(at: layout.root.appendingPathComponent(f.relativePath))
            }
            a.supersedesRelativePath = nil
        }
        try? saveContext("retention prune")
    }
}
