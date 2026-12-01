//
//  SyncErrors.swift
//  CanvasArchiveCore
//
//  Fatal-vs-non-fatal is a first-class distinction in this engine.
//
//  A sync touches hundreds of records across a dozen Canvas endpoints. One
//  discussion that Canvas lists but refuses to GET (observed on real courses —
//  see `tests/test_discussion_resolve.py` in the Python reference), one asset
//  behind a dead S3 redirect, one page the term lock now hides: none of these
//  should abort the run. They are recorded in a `FailureLedger`, surfaced in
//  `SyncRun.failureSummaryJSON`, and the run still finishes and persists every
//  record that *did* succeed.
//
//  `SyncError` is thrown only for conditions that make continuing pointless:
//  the store is unreachable, the plan is stale, or so much failed that the
//  result is not a usable archive.
//

import Foundation
import SwiftData

// MARK: - FailureEntry

/// One non-fatal, per-item failure. `Codable` so a whole batch serializes
/// straight into `SyncRun.failureSummaryJSON`.
public struct FailureEntry: Sendable, Codable, Hashable {
    public var kind: String          // "page", "file", "discussion", …
    public var canvasKey: String     // id or slug of the offending record
    public var phase: String         // SyncProgress.Phase.rawValue at the point of failure
    public var message: String       // human-readable, already redacted of tokens
    public var occurredAt: Date

    public init(kind: String, canvasKey: String, phase: String, message: String, occurredAt: Date = .now) {
        self.kind = kind
        self.canvasKey = canvasKey
        self.phase = phase
        self.message = message
        self.occurredAt = occurredAt
    }
}

// MARK: - SyncError

/// Fatal sync outcomes. Non-fatal per-item problems never surface here; they
/// live in the `FailureLedger` / `SyncRun.failureSummaryJSON`.
public enum SyncError: Error, Sendable {
    /// The run completed but enough items failed that the caller asked (via
    /// `RunOptions.failFastThreshold`) to treat it as a failure. Carries the
    /// full per-item breakdown and the same JSON persisted on the `SyncRun`.
    case partialFailure(entries: [FailureEntry], summaryJSON: String?)
    /// `run(plan:)` was handed a plan that is stale or references courses that
    /// are no longer selected/known. Regenerate with `plan(courseCanvasIDs:)`.
    case planRejected(reason: String)
    /// The archive directory or its security-scoped resource is not currently
    /// reachable.
    case storageUnavailable(path: String)
    /// A SwiftData `ModelContainer` / `ModelContext` operation failed in a way
    /// that leaves persistence unusable for the rest of the run.
    case containerError(String)
    /// Canvas refused every course because the saved sign-in (token or
    /// browser session) is no longer accepted. Nothing was changed.
    case signInExpired
    /// The planned downloads won't fit on the archive's disk. Nothing was changed.
    case notEnoughSpace(needed: Int64, available: Int64)
}

extension SyncError: CustomStringConvertible {
    public var description: String {
        switch self {
        case let .partialFailure(entries, _):
            return "sync finished with \(entries.count) item failure(s)"
        case let .planRejected(reason):
            return "sync plan rejected: \(reason)"
        case let .storageUnavailable(path):
            return "archive storage unavailable at \(path)"
        case let .containerError(detail):
            return "SwiftData container error: \(detail)"
        case .signInExpired:
            return "Your Canvas sign-in has expired. Sign in again in Settings; nothing was changed."
        case let .notEnoughSpace(needed, available):
            let f = ByteCountFormatter()
            return "About \(f.string(fromByteCount: needed)) needs downloading but only \(f.string(fromByteCount: available)) "
                + "is free on the archive's disk. Free some space or move the archive to a bigger disk; nothing was changed."
        }
    }
}

// MARK: - FailureLedger

/// Actor-isolated sink for non-fatal per-item errors gathered across the
/// per-course `TaskGroup`. Concurrency-safe by construction: parallel course
/// tasks `await ledger.record(...)`, and the engine drains it once at the end
/// to build `SyncRun.failureSummaryJSON`.
public actor FailureLedger {

    private var entries: [FailureEntry] = []
    /// Items Canvas says the student can't have (refused or deleted). Kept
    /// apart from failures: nothing went wrong, and a re-sync won't change them.
    private var unavailableEntries: [FailureEntry] = []
    /// Files the student had edited when Canvas sent a new version: their copy
    /// was kept beside the new one. `message` names the kept copy.
    private var keptEditEntries: [FailureEntry] = []

    public init() {}

    public func recordUnavailable(kind: String, canvasKey: String, reason: String) {
        unavailableEntries.append(FailureEntry(kind: kind, canvasKey: canvasKey,
                                               phase: SyncProgress.Phase.fetchingMetadata.rawValue,
                                               message: reason))
    }

    // MARK: Record

    public func record(_ entry: FailureEntry) {
        entries.append(entry)
    }

    public func record(kind: String,
                       canvasKey: String,
                       phase: SyncProgress.Phase,
                       error: Error) {
        entries.append(
            FailureEntry(kind: kind,
                         canvasKey: canvasKey,
                         phase: phase.rawValue,
                         message: Self.redact(String(describing: error)))
        )
    }

    public func record(kind: String,
                       canvasKey: String,
                       phase: SyncProgress.Phase,
                       message: String) {
        entries.append(
            FailureEntry(kind: kind,
                         canvasKey: canvasKey,
                         phase: phase.rawValue,
                         message: Self.redact(message))
        )
    }

    /// Merge a batch produced off-actor (e.g. inside one course task that
    /// accumulated its own list before returning).
    public func record(contentsOf batch: [FailureEntry]) {
        entries.append(contentsOf: batch)
    }

    // MARK: Drain

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }
    public func all() -> [FailureEntry] { entries }
    public func unavailable() -> [FailureEntry] { unavailableEntries }

    public func recordKeptEdit(canvasKey: String, message: String) {
        keptEditEntries.append(FailureEntry(kind: "keptEdits", canvasKey: canvasKey,
                                            phase: SyncProgress.Phase.downloadingAssets.rawValue, message: message))
    }

    public func keptEdits() -> [FailureEntry] { keptEditEntries }

    /// Files deliberately not downloaded (over the size limit).
    private var skippedEntries: [FailureEntry] = []
    public func recordSkipped(kind: String, canvasKey: String, reason: String) {
        skippedEntries.append(FailureEntry(kind: kind, canvasKey: canvasKey,
                                           phase: SyncProgress.Phase.downloadingAssets.rawValue, message: reason))
    }
    public func skipped() -> [FailureEntry] { skippedEntries }

    public func byKind() -> [String: Int] {
        entries.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 }
    }

    /// Serialized form for `SyncRun.failureSummaryJSON`. Returns `nil` when
    /// nothing failed so a clean run stores a `NULL` column rather than `"[]"`.
    public func serialized() -> String? {
        guard !entries.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else {
            // Last-ditch: never let a serialization hiccup lose the fact that
            // things failed.
            return "{\"failureCount\":\(entries.count),\"note\":\"failed to encode detail\"}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Redaction

    /// Strip anything that looks like a bearer token or a signed-URL verifier
    /// out of an error string before it is persisted.
    nonisolated static func redact(_ s: String) -> String {
        var out = s
        for pattern in [
            #"(verifier=)[^&\s"']+"#,
            #"(access_token=)[^&\s"']+"#,
            #"(Bearer\s+)[A-Za-z0-9._~+/\-]+=*"#
        ] {
            if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                out = re.stringByReplacingMatches(
                    in: out,
                    range: NSRange(out.startIndex..<out.endIndex, in: out),
                    withTemplate: "$1<redacted>"
                )
            }
        }
        return out
    }
}
