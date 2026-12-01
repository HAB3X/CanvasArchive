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

/// What to do with `<img>` / `<source>` assets a Canvas body points at a host
/// other than the Canvas API host (S3 upload buckets, CloudFront, inst-fs).
public enum ImageStrategy: String, Codable, Sendable, CaseIterable {
    /// Download Canvas-host assets plus known Instructure CDNs
    /// (`instructure-uploads*` S3, `*.cloudfront.net`, `*.inscloud.net`).
    case localizeCanvasAndKnownCDNs
    /// Download every remote `<img>` / `<source>` regardless of host.
    case localizeAll
    /// Leave remote image URLs untouched (online-only rendering).
    case keepRemote
}

/// How aggressively to pull Canvas Studio / Arc video into the archive.
public enum StudioStrategy: String, Codable, Sendable, CaseIterable {
    /// Localise a Studio `.mp4` whenever the embed carries
    /// `custom_arc_display_download=true` (the content owner enabled saving).
    case downloadWhenPermitted
    /// Never localise Studio video — keep the embed + a placeholder card.
    case embedOnly
}

/// Per-archive defaults; may be overridden per-course on `Course.mediaOverride`.
public struct MediaPreferences: Codable, Sendable, Hashable {
    public var youtube: YouTubeStrategy
    public var externalTools: ExternalToolStrategy
    /// Highest video quality to download (Studio rendition / yt-dlp format), e.g. 720.
    public var maxVideoHeight: Int
    public var downloadCanvasMediaComments: Bool
    public var ytdlpHelperPath: String?     // resolved sandbox-safe path or nil
    public var keepSupersededRevisions: Bool
    /// Remote-image localisation policy (default: Canvas + known Instructure CDNs).
    public var images: ImageStrategy
    /// Canvas Studio video policy (default: download when the owner permits it).
    public var canvasStudio: StudioStrategy
    /// After each sync, re-encode saved lecture videos to HEVC in the
    /// background when that saves space (`VideoCompressor.compressSavedVideos`).
    /// Course files are never touched.
    public var compressVideos: Bool
    /// Also save each Studio lecture's audio-only copy (`<video stem>.m4a`).
    public var saveLectureAudio: Bool
    /// Course files bigger than this aren't downloaded (0: no limit).
    public var maxFileBytes: Int64
    /// Also save pages as Markdown (`markdown/` in each course).
    public var saveMarkdownCopies: Bool
    /// Make captions on this Mac for saved lectures that have none (macOS 26+).
    public var transcribeLectures: Bool
    /// PDF copies of slides and Word files, made by LibreOffice when installed.
    public var officePDFCopies: Bool

    public init(youtube: YouTubeStrategy,
                externalTools: ExternalToolStrategy,
                maxVideoHeight: Int,
                downloadCanvasMediaComments: Bool,
                ytdlpHelperPath: String?,
                keepSupersededRevisions: Bool,
                images: ImageStrategy = .localizeAll,
                canvasStudio: StudioStrategy = .downloadWhenPermitted,
                compressVideos: Bool = true,
                saveLectureAudio: Bool = false,
                maxFileBytes: Int64 = 0,
                saveMarkdownCopies: Bool = false,
                transcribeLectures: Bool = false,
                officePDFCopies: Bool = false) {
        self.youtube = youtube
        self.externalTools = externalTools
        self.maxVideoHeight = maxVideoHeight
        self.downloadCanvasMediaComments = downloadCanvasMediaComments
        self.ytdlpHelperPath = ytdlpHelperPath
        self.keepSupersededRevisions = keepSupersededRevisions
        self.images = images
        self.canvasStudio = canvasStudio
        self.compressVideos = compressVideos
        self.saveLectureAudio = saveLectureAudio
        self.maxFileBytes = maxFileBytes
        self.saveMarkdownCopies = saveMarkdownCopies
        self.transcribeLectures = transcribeLectures
        self.officePDFCopies = officePDFCopies
    }

    public static let `default` = MediaPreferences(
        youtube: .embedLinkOnly,
        externalTools: .placeholderCard,
        maxVideoHeight: 720,
        downloadCanvasMediaComments: true,
        ytdlpHelperPath: nil,
        keepSupersededRevisions: true,
        images: .localizeAll,
        canvasStudio: .downloadWhenPermitted,
        compressVideos: true
    )

    // Tolerant decode: archives written before `images` / `canvasStudio`
    // existed must still load (a hard failure here silently reverts the whole
    // struct to `.default`, dropping the user's yt-dlp path and toggles).
    private enum CodingKeys: String, CodingKey {
        case youtube, externalTools, maxVideoHeight, downloadCanvasMediaComments
        case ytdlpHelperPath, keepSupersededRevisions, images, canvasStudio, compressVideos, saveLectureAudio, maxFileBytes, saveMarkdownCopies
        case transcribeLectures, officePDFCopies
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MediaPreferences.default
        youtube = try c.decodeIfPresent(YouTubeStrategy.self, forKey: .youtube) ?? d.youtube
        externalTools = try c.decodeIfPresent(ExternalToolStrategy.self, forKey: .externalTools) ?? d.externalTools
        maxVideoHeight = try c.decodeIfPresent(Int.self, forKey: .maxVideoHeight) ?? d.maxVideoHeight
        downloadCanvasMediaComments = try c.decodeIfPresent(Bool.self, forKey: .downloadCanvasMediaComments) ?? d.downloadCanvasMediaComments
        ytdlpHelperPath = try c.decodeIfPresent(String.self, forKey: .ytdlpHelperPath)
        keepSupersededRevisions = try c.decodeIfPresent(Bool.self, forKey: .keepSupersededRevisions) ?? d.keepSupersededRevisions
        images = try c.decodeIfPresent(ImageStrategy.self, forKey: .images) ?? d.images
        canvasStudio = try c.decodeIfPresent(StudioStrategy.self, forKey: .canvasStudio) ?? d.canvasStudio
        compressVideos = try c.decodeIfPresent(Bool.self, forKey: .compressVideos) ?? d.compressVideos
        saveLectureAudio = try c.decodeIfPresent(Bool.self, forKey: .saveLectureAudio) ?? d.saveLectureAudio
        maxFileBytes = try c.decodeIfPresent(Int64.self, forKey: .maxFileBytes) ?? d.maxFileBytes
        saveMarkdownCopies = try c.decodeIfPresent(Bool.self, forKey: .saveMarkdownCopies) ?? d.saveMarkdownCopies
        transcribeLectures = try c.decodeIfPresent(Bool.self, forKey: .transcribeLectures) ?? d.transcribeLectures
        officePDFCopies = try c.decodeIfPresent(Bool.self, forKey: .officePDFCopies) ?? d.officePDFCopies
    }
}
