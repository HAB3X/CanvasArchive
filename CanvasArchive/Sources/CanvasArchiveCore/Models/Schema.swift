import Foundation
import SwiftData

// MARK: - Schema registration
//
// One `ModelContainer` per archive on disk. The SQLite store lives *inside* the
// archive directory (see `ArchiveLayout.metadataStoreURL`) so the archive is a
// single portable folder: move it, and its relational index travels with it.

public enum CanvasArchiveSchema {
    public static let all: [any PersistentModel.Type] = [
        Archive.self,
        Course.self,
        CourseTab.self,
        TermDefinition.self,
        Module.self,
        ModuleItem.self,
        Page.self,
        Assignment.self,
        AssignmentGroup.self,
        Submission.self,
        SubmissionComment.self,
        RubricCriterion.self,
        DiscussionTopic.self,
        DiscussionEntry.self,
        Announcement.self,
        FileNode.self,
        LocalAsset.self,
        LockStatus.self,
        ExternalPlaceholder.self,
        SyncRun.self
    ]

    public static func container(at url: URL) throws -> ModelContainer {
        let schema = Schema(all)
        let config = ModelConfiguration(
            "CanvasArchive",
            schema: schema,
            url: url,
            allowsSave: true,
            cloudKitDatabase: .none          // strictly local-first, no sync
        )
        return try ModelContainer(for: schema, configurations: [config])
    }
}

// MARK: - Sync bookkeeping shared by most records

/// Embedded value type tracking incremental-sync state for a single record.
/// Stored inline on each model (SwiftData flattens `Codable` structs).
public struct SyncMeta: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable {
        case pending        // discovered, not yet fetched
        case fresh          // fetched this run, unchanged vs. local
        case updated        // fetched this run, content changed → new revision kept
        case failed         // fetch attempted and errored
        case orphaned       // present locally but no longer returned by Canvas
    }

    public var state: State
    public var canvasUpdatedAt: Date?      // Canvas `updated_at`
    public var lastFetchedAt: Date?
    public var etag: String?               // HTTP ETag of the representation
    public var contentHash: String?        // SHA-256 of normalized body/JSON
    public var revision: Int               // bumped every time content changes
    public var lastError: String?

    public init(state: State = .pending,
                canvasUpdatedAt: Date? = nil,
                lastFetchedAt: Date? = nil,
                etag: String? = nil,
                contentHash: String? = nil,
                revision: Int = 0,
                lastError: String? = nil) {
        self.state = state
        self.canvasUpdatedAt = canvasUpdatedAt
        self.lastFetchedAt = lastFetchedAt
        self.etag = etag
        self.contentHash = contentHash
        self.revision = revision
        self.lastError = lastError
    }
}

// MARK: - Media configuration preferences

public enum YouTubeStrategy: String, Codable, Sendable, CaseIterable {
    case embedLinkOnly       // keep the responsive <iframe> / link to youtube.com
    case downloadAndLocalize // extract an .mp4 and rewrite to <video controls>
}

public enum ExternalToolStrategy: String, Codable, Sendable, CaseIterable {
    case placeholderCard     // native card + .webloc shortcut
    case placeholderOnly     // card only, no shortcut file
}

/// Per-archive defaults; may be overridden per-course on `Course.mediaOverride`.
public struct MediaPreferences: Codable, Sendable, Hashable {
    public var youtube: YouTubeStrategy
    public var externalTools: ExternalToolStrategy
    public var maxVideoHeight: Int          // cap yt-dlp format selection, e.g. 720
    public var downloadCanvasMediaComments: Bool
    public var ytdlpHelperPath: String?     // resolved sandbox-safe path or nil
    public var keepSupersededRevisions: Bool

    public static let `default` = MediaPreferences(
        youtube: .embedLinkOnly,
        externalTools: .placeholderCard,
        maxVideoHeight: 720,
        downloadCanvasMediaComments: true,
        ytdlpHelperPath: nil,
        keepSupersededRevisions: true
    )
}
