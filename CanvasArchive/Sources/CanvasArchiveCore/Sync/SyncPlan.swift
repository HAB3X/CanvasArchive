//
//  SyncPlan.swift
//  CanvasArchiveCore
//
//  The *diff*, computed and inspectable before a single byte is written.
//
//  `IncrementalSyncEngine.plan(courseCanvasIDs:)` fetches current Canvas
//  metadata, compares it against the local `SyncMeta` on each record, and
//  returns a `SyncPlanSummary`: a fully `Sendable` value tree the app can show
//  in a review screen ("12 new, 3 updated, 1 no longer on Canvas, ~48 MB") and
//  the user can approve or reject. `run(plan:)` then executes an approved
//  summary.
//
//  Retention stance, stated once and enforced everywhere: Canvas removing an
//  item is **never** a delete on our side. The planner emits `.orphan`, the
//  engine flips `SyncMeta.state` to `.orphaned`, and the bytes on disk are
//  left exactly where they are. The only file that ever moves is a *superseded*
//  revision, and only when `MediaPreferences.keepSupersededRevisions` says to
//  keep it (it is relocated, not removed).
//

import Foundation

// MARK: - SyncAction

/// What the engine intends to do with one record. Ordered roughly by cost.
public enum SyncAction: String, Sendable, Codable, CaseIterable {
    /// No local row (or a discovered-but-never-fetched `.pending` row): fetch,
    /// localize, download, index from scratch.
    case create
    /// Local row exists and the Canvas content genuinely changed: keep the
    /// prior revision per policy, bump `SyncMeta.revision`, re-localize / index.
    case updateRevision
    /// Local row exists and matches Canvas (ETag, content hash, or a
    /// not-newer `updated_at` with an unchanged size): touch `lastFetchedAt`
    /// only.
    case unchanged
    /// Content is byte-for-byte the same but the *lock* state moved
    /// (`locked_for_user`, `unlock_at`, `lock_at`). Update `LockStatus`; do not
    /// spend bytes, do not bump the revision.
    case relock
    /// Present locally, absent from this fetch. Mark `SyncMeta.state =
    /// .orphaned`; keep every file. Search rows for the record are dropped so
    /// stale hits don't surface, but the HTML/asset stays on disk.
    case orphan
    /// Local row is in `SyncMeta.State.failed`: a prior run errored on it.
    /// Retry unconditionally regardless of timestamp comparison.
    case retryFailed
}

// MARK: - PlannedItem

/// One row of the diff.
public struct PlannedItem: Sendable, Codable, Hashable {
    /// Coarse record type: `"page"`, `"assignment"`, `"announcement"`,
    /// `"discussion"`, `"moduleItem"`, `"file"`, `"folder"`, `"syllabus"`,
    /// `"submission"`, `"courseTab"`.
    public let kind: String
    /// Stable Canvas identity within `kind`, as text: numeric id, or a page
    /// slug, or a course-tab id like `"context_external_tool_1234"`.
    public let canvasKey: String
    public let action: SyncAction
    /// Human-readable justification, surfaced in the review UI and the
    /// `SyncRun` audit trail (e.g. `"content hash changed"`, `"updated_at
    /// 2025-03-04 newer, size 812 KB → 990 KB"`, `"absent from fetch"`).
    public let reason: String
    /// Best-effort download cost of executing this item, in bytes. `0` when the
    /// item costs no transfer (`.unchanged`, `.relock`, `.orphan`) or when the
    /// size is genuinely unknown ahead of the fetch.
    public let bytesEstimate: Int64

    public init(kind: String, canvasKey: String, action: SyncAction, reason: String, bytesEstimate: Int64) {
        self.kind = kind
        self.canvasKey = canvasKey
        self.action = action
        self.reason = reason
        self.bytesEstimate = bytesEstimate
    }
}

// MARK: - CoursePlan

/// The diff for a single course.
public struct CoursePlan: Sendable, Codable {
    public let courseCanvasID: Int
    public let courseName: String
    public var items: [PlannedItem]
    public var newAssetCount: Int
    public var updatedAssetCount: Int
    public var orphanCount: Int

    public init(courseCanvasID: Int,
                courseName: String,
                items: [PlannedItem] = [],
                newAssetCount: Int = 0,
                updatedAssetCount: Int = 0,
                orphanCount: Int = 0) {
        self.courseCanvasID = courseCanvasID
        self.courseName = courseName
        self.items = items
        self.newAssetCount = newAssetCount
        self.updatedAssetCount = updatedAssetCount
        self.orphanCount = orphanCount
    }

    /// Sum of `bytesEstimate` across this course's items.
    public var downloadEstimate: Int64 { items.reduce(0) { $0 + $1.bytesEstimate } }

    /// `true` when nothing needs fetching, localizing or downloading.
    public var isNoOp: Bool {
        items.allSatisfy { $0.action == .unchanged }
    }
}

// MARK: - SyncPlanSummary

/// The whole diff for a `plan(courseCanvasIDs:)` call.
public struct SyncPlanSummary: Sendable, Codable {
    public var plans: [CoursePlan]
    public var totalDownloadsEstimate: Int64
    public let generatedAt: Date

    public init(plans: [CoursePlan], totalDownloadsEstimate: Int64, generatedAt: Date = .now) {
        self.plans = plans
        self.totalDownloadsEstimate = totalDownloadsEstimate
        self.generatedAt = generatedAt
    }

    public var courseCanvasIDs: [Int] { plans.map(\.courseCanvasID) }

    public var totalItems: Int { plans.reduce(0) { $0 + $1.items.count } }

    public func items(_ action: SyncAction) -> Int {
        plans.reduce(0) { $0 + $1.items.filter { $0.action == action }.count }
    }

    /// A plan that has aged past `maxAge` should be regenerated before it is
    /// run — Canvas may have moved on. `run(plan:)` enforces this and throws
    /// `SyncError.planRejected` when it is stale.
    public func isFresh(maxAge: TimeInterval = 900, now: Date = .now) -> Bool {
        now.timeIntervalSince(generatedAt) <= maxAge
    }
}

// MARK: - SyncDiff (the decision table)

/// Pure comparison of one local record against its freshly fetched Canvas
/// counterpart. Kept free of SwiftData and Foundation-heavy types so it can be
/// unit-tested directly and reused verbatim by both `plan()` and `run()`.
///
/// ## Decision table
///
/// | # | Condition (first match wins)                                                             | Action           |
/// |---|-----------------------------------------------------------------------------------------|------------------|
/// | 1 | `!local.exists`                                                                        | `.create`        |
/// | 2 | `local.state == .failed`                                                               | `.retryFailed`   |
/// | 3 | `remote.etag` non-nil and `== local.etag`                                              | `.relock` if lock moved, else `.unchanged` |
/// | 4 | `remote.contentHash` non-nil and `== local.contentHash`                                | `.relock` if lock moved, else `.unchanged` |
/// | 5 | both `updated_at` known and `remote.updatedAt <= local.canvasUpdatedAt`                | `.relock` if lock moved, else `.unchanged` |
/// | 6 | both content hashes known and differ                                                  | `.updateRevision`|
/// | 7 | hashes unavailable, `remote.updatedAt` newer, and size unknown or changed             | `.updateRevision`|
/// | 8 | hashes unavailable, `remote.updatedAt` newer, size **unchanged** (metadata "touch")   | `.relock` if lock moved, else `.unchanged` |
/// | 9 | fallthrough (no timestamp evidence either way)                                         | `.relock` if lock moved, else `.unchanged` |
///
/// Row 8 mirrors `sync_manager.py::_is_canvas_newer`: teachers frequently
/// re-publish or re-permission a file without changing a byte, and a stable
/// size is treated as corroboration that nothing really changed.
public enum SyncDiff: Sendable {

    /// Local side of the comparison, projected off `SyncMeta` + the model row.
    public struct Local: Sendable {
        public var exists: Bool
        public var state: SyncMeta.State
        public var canvasUpdatedAt: Date?
        public var etag: String?
        public var contentHash: String?
        public var revision: Int
        /// Prior lock snapshot, for the metadata-only `.relock` transition.
        public var lockedForUser: Bool
        public var unlockAt: Date?
        public var lockAt: Date?

        public init(exists: Bool,
                    state: SyncMeta.State = .pending,
                    canvasUpdatedAt: Date? = nil,
                    etag: String? = nil,
                    contentHash: String? = nil,
                    revision: Int = 0,
                    lockedForUser: Bool = false,
                    unlockAt: Date? = nil,
                    lockAt: Date? = nil) {
            self.exists = exists
            self.state = state
            self.canvasUpdatedAt = canvasUpdatedAt
            self.etag = etag
            self.contentHash = contentHash
            self.revision = revision
            self.lockedForUser = lockedForUser
            self.unlockAt = unlockAt
            self.lockAt = lockAt
        }
    }

    /// Remote side, projected off the fetched DTO (+ hash computed by the
    /// engine over its raw body/fields).
    public struct Remote: Sendable {
        public var updatedAt: Date?
        public var etag: String?
        public var contentHash: String?
        public var sizeBytes: Int64?
        public var priorSizeBytes: Int64?
        public var lockedForUser: Bool
        public var unlockAt: Date?
        public var lockAt: Date?

        public init(updatedAt: Date? = nil,
                    etag: String? = nil,
                    contentHash: String? = nil,
                    sizeBytes: Int64? = nil,
                    priorSizeBytes: Int64? = nil,
                    lockedForUser: Bool = false,
                    unlockAt: Date? = nil,
                    lockAt: Date? = nil) {
            self.updatedAt = updatedAt
            self.etag = etag
            self.contentHash = contentHash
            self.sizeBytes = sizeBytes
            self.priorSizeBytes = priorSizeBytes
            self.lockedForUser = lockedForUser
            self.unlockAt = unlockAt
            self.lockAt = lockAt
        }
    }

    /// Result of `decide`: the action plus its one-line justification.
    public struct Verdict: Sendable {
        public var action: SyncAction
        public var reason: String
    }

    /// Apply the decision table above.
    public static func decide(local: Local, remote: Remote) -> Verdict {
        // 1 — brand new.
        guard local.exists else {
            return Verdict(action: .create, reason: "no local record")
        }
        // 2 — a previous run failed on this record; always retry.
        if local.state == .failed {
            return Verdict(action: .retryFailed, reason: "previous sync left it in .failed")
        }

        let lockMoved = lockChanged(local: local, remote: remote)
        func settled(_ why: String) -> Verdict {
            lockMoved
                ? Verdict(action: .relock, reason: "content unchanged (\(why)); lock state moved")
                : Verdict(action: .unchanged, reason: why)
        }

        // 3 — HTTP ETag match: authoritative "same representation".
        if let re = remote.etag, !re.isEmpty, re == local.etag {
            return settled("ETag match")
        }
        // 4 — content-hash match: immune to Canvas timestamp churn.
        if let rh = remote.contentHash, !rh.isEmpty, rh == local.contentHash {
            return settled("content hash match")
        }
        // 5 — Canvas is not newer than what we hold.
        if let lu = local.canvasUpdatedAt, let ru = remote.updatedAt, ru <= lu {
            return settled("updated_at not newer (\(iso(ru)) ≤ \(iso(lu)))")
        }
        // 6 — both hashes present and different: real content change.
        if let rh = remote.contentHash, let lh = local.contentHash, !rh.isEmpty, !lh.isEmpty, rh != lh {
            return Verdict(action: .updateRevision, reason: "content hash changed")
        }
        // 7/8 — no hash evidence; lean on updated_at + size.
        if let ru = remote.updatedAt {
            let newer = local.canvasUpdatedAt.map { ru > $0 } ?? true
            if newer {
                if let rs = remote.sizeBytes, let ps = remote.priorSizeBytes, rs == ps {
                    return settled("updated_at newer but size unchanged (\(rs) B) — metadata touch")
                }
                let sizeNote: String
                if let rs = remote.sizeBytes, let ps = remote.priorSizeBytes {
                    sizeNote = "size \(ps) B → \(rs) B"
                } else {
                    sizeNote = "size unknown"
                }
                return Verdict(action: .updateRevision,
                               reason: "updated_at \(iso(ru)) newer, \(sizeNote)")
            }
        }
        // 9 — nothing says it changed.
        return settled("no change signal")
    }

    /// Verdict for a record that is present locally but was not in the fetch.
    public static func orphanVerdict(revision: Int) -> Verdict {
        Verdict(action: .orphan, reason: "absent from Canvas fetch — kept on disk, state → .orphaned")
    }

    // MARK: Lock comparison

    static func lockChanged(local: Local, remote: Remote) -> Bool {
        local.lockedForUser != remote.lockedForUser
            || local.unlockAt != remote.unlockAt
            || local.lockAt != remote.lockAt
    }

    private static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}
