//
//  RetentionPolicy.swift
//  CanvasArchiveCore
//
//  The archive never hard-deletes. This file is where that stance is turned
//  into concrete, testable rules.
//
//  Two jobs:
//
//   1. **Superseded revisions.** When a course file changes, the engine keeps
//      the prior bytes by relocating them next to the live file with a
//      `.rN` infix and recording the path in
//      `LocalAsset.supersedesRelativePath`. `RetentionPolicy` decides how many
//      of those historical revisions to keep. Default (`keepSupersededRevisions
//      == true`, no cap) keeps every one. A cap keeps the newest N and reports
//      the older ones as prunable — the engine, not this type, does the FS
//      delete, and only for files it created under the archive root.
//
//   2. **Verify on disk.** Reconcile `LocalAsset` rows against the bytes that
//      are actually present. A row whose file has gone missing (iCloud
//      eviction that failed to materialize, user tidy-up, interrupted write)
//      is reported so the engine can set `downloadState = .planned` and pick it
//      up on the next run. Missing bytes are re-fetched, never dropped.
//

import Foundation
import SwiftData

// MARK: - RetentionPolicy

public struct RetentionPolicy: Sendable {

    /// Mirror of `MediaPreferences.keepSupersededRevisions`.
    public var keepSupersededRevisions: Bool
    /// When set, keep at most this many *superseded* revision files per asset
    /// (the live revision is never counted and never pruned). `nil` = unbounded.
    public var maxSupersededRevisionsPerAsset: Int?

    public init(keepSupersededRevisions: Bool, maxSupersededRevisionsPerAsset: Int? = nil) {
        self.keepSupersededRevisions = keepSupersededRevisions
        self.maxSupersededRevisionsPerAsset = maxSupersededRevisionsPerAsset
    }

    public init(media: MediaPreferences, maxSupersededRevisionsPerAsset: Int? = nil) {
        self.keepSupersededRevisions = media.keepSupersededRevisions
        self.maxSupersededRevisionsPerAsset = maxSupersededRevisionsPerAsset
    }

    // MARK: Superseded-revision retention

    /// One historical revision file for an asset.
    public struct RevisionFile: Sendable, Hashable {
        public var relativePath: String
        public var revision: Int
        public var supersededAt: Date?
        public init(relativePath: String, revision: Int, supersededAt: Date? = nil) {
            self.relativePath = relativePath
            self.revision = revision
            self.supersededAt = supersededAt
        }
    }

    /// Given every superseded revision file recorded for a single asset, return
    /// the subset that policy allows to be pruned. Newest (highest `revision`,
    /// then most recent `supersededAt`) are kept.
    ///
    /// * `keepSupersededRevisions == false` → prune all of them (the engine
    ///   should not have kept any; this cleans up history from a period when
    ///   the preference was on).
    /// * `keepSupersededRevisions == true`, no cap → prune none.
    /// * cap set → keep the newest `maxSupersededRevisionsPerAsset`, prune the
    ///   rest.
    public func prunableRevisions(for asset: [RevisionFile]) -> [RevisionFile] {
        guard keepSupersededRevisions else { return asset }
        guard let cap = maxSupersededRevisionsPerAsset, cap >= 0 else { return [] }
        guard asset.count > cap else { return [] }
        let ordered = asset.sorted {
            if $0.revision != $1.revision { return $0.revision > $1.revision }
            return ($0.supersededAt ?? .distantPast) > ($1.supersededAt ?? .distantPast)
        }
        return Array(ordered.dropFirst(cap))
    }

    /// Convenience over the whole archive: `assetKey → its revision files`.
    public func prunableRevisions(
        byAsset: [String: [RevisionFile]]
    ) -> [String: [RevisionFile]] {
        byAsset.compactMapValues { files in
            let prunable = prunableRevisions(for: files)
            return prunable.isEmpty ? nil : prunable
        }
    }

    // MARK: Verify on disk

    /// A `LocalAsset` row projected to the two things the reconciler needs.
    /// `id` is carried opaquely (`PersistentIdentifier`) so no `@Model`
    /// instance crosses a concurrency boundary.
    public struct DiskCheck: Sendable {
        public var id: PersistentIdentifier
        public var relativePath: String
        public var expectedState: LocalAsset.DownloadState
        public init(id: PersistentIdentifier,
                    relativePath: String,
                    expectedState: LocalAsset.DownloadState) {
            self.id = id
            self.relativePath = relativePath
            self.expectedState = expectedState
        }
    }

    /// Outcome for one row.
    public struct DiskFinding: Sendable {
        public enum Kind: String, Sendable {
            /// Row says `.complete` but no file is present → engine sets
            /// `.planned`.
            case missingOnDisk
            /// Row points at a path that resolves outside the archive root →
            /// engine sets `.planned` and logs; never followed.
            case escapesRoot
            /// File present and non-empty → nothing to do.
            case present
        }
        public var id: PersistentIdentifier
        public var relativePath: String
        public var kind: Kind
    }

    /// Pure reconciliation. `root` is `ArchiveLayoutProviding.root`.
    public static func reconcileOnDisk(
        _ checks: [DiskCheck],
        root: URL,
        fileManager: FileManager = .default
    ) -> [DiskFinding] {
        let rootStd = root.standardizedFileURL.path
        return checks.map { check in
            let resolved = root.appendingPathComponent(check.relativePath).standardizedFileURL
            if !resolved.path.hasPrefix(rootStd) {
                return DiskFinding(id: check.id, relativePath: check.relativePath, kind: .escapesRoot)
            }
            var isDir: ObjCBool = false
            let exists = fileManager.fileExists(atPath: resolved.path, isDirectory: &isDir)
            let size = (try? fileManager.attributesOfItem(atPath: resolved.path)[.size] as? Int) ?? nil
            if exists, !isDir.boolValue, (size ?? 0) > 0 {
                return DiskFinding(id: check.id, relativePath: check.relativePath, kind: .present)
            }
            return DiskFinding(id: check.id, relativePath: check.relativePath, kind: .missingOnDisk)
        }
    }

    /// Just the rows the engine must flip back to `.planned`.
    public static func rowsNeedingRedownload(
        _ checks: [DiskCheck],
        root: URL,
        fileManager: FileManager = .default
    ) -> [PersistentIdentifier] {
        reconcileOnDisk(checks, root: root, fileManager: fileManager)
            .filter { $0.kind != .present }
            .map(\.id)
    }

    // MARK: Superseded path naming

    /// Where a revision is relocated when it is superseded. `media/lecture.pdf`
    /// at revision 3 → `media/lecture.r3.pdf`. Stable and reversible so the
    /// viewer can offer "previous versions".
    public static func supersededRelativePath(forLive livePath: String, revision: Int) -> String {
        let url = URL(fileURLWithPath: livePath)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent().path
        let name = ext.isEmpty ? "\(stem).r\(revision)" : "\(stem).r\(revision).\(ext)"
        return dir.isEmpty || dir == "." ? name : "\(dir)/\(name)"
    }
}

// MARK: - The student's own edits

extension RetentionPolicy {

    /// Where the student's edited copy goes: `Slides (my edits).pdf`, then
    /// `Slides (my edits 2).pdf` and on, never over an earlier one. Same names
    /// as the Windows/Linux port's `edited_copy_path`.
    public static func editedCopyURL(forLive live: URL) -> URL {
        let stem = live.deletingPathExtension().lastPathComponent
        let ext = live.pathExtension.isEmpty ? "" : "." + live.pathExtension
        var n = 1
        while true {
            let label = n == 1 ? "my edits" : "my edits \(n)"
            let candidate = live.deletingLastPathComponent().appendingPathComponent("\(stem) (\(label))\(ext)")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    /// If the saved file no longer has the bytes the app downloaded (the
    /// student annotated or changed it), copies it to `editedCopyURL` and
    /// returns that file's name; otherwise nil. A new version then replaces
    /// the live file without losing the student's work.
    /// Throws when the copy can't be made; the caller must then leave the
    /// live file alone.
    public static func keepStudentEdits(live: URL, recordedSHA256: String?) throws -> String? {
        guard let recordedSHA256, FileManager.default.fileExists(atPath: live.path) else { return nil }
        guard try StreamingSHA256.hexDigest(ofFileAt: live) != recordedSHA256 else { return nil }
        let kept = editedCopyURL(forLive: live)
        try FileManager.default.copyItem(at: live, to: kept)
        return kept.lastPathComponent
    }
}
