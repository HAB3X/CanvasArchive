import Foundation
import SwiftData

// MARK: - Archive (root)

@Model
public final class Archive {
    #Index<Archive>([\.createdAt])

    public var id: UUID
    public var title: String
    public var canvasBaseURL: String          // e.g. https://canvas.school.edu
    public var accountLabel: String           // user-facing "who" label, not a secret
    public var createdAt: Date
    public var lastSyncedAt: Date?

    /// Security-scoped bookmark to the user-chosen export directory (may be nil
    /// while the archive lives only in the app container).
    public var exportBookmark: Data?

    public var mediaPreferencesData: Data     // encoded `MediaPreferences`

    @Relationship(deleteRule: .cascade, inverse: \Course.archive)
    public var courses: [Course]

    @Relationship(deleteRule: .cascade, inverse: \SyncRun.archive)
    public var syncRuns: [SyncRun]

    @Relationship(deleteRule: .cascade, inverse: \TermDefinition.archive)
    public var termDefinitions: [TermDefinition]

    public init(id: UUID = UUID(),
                title: String,
                canvasBaseURL: String,
                accountLabel: String,
                mediaPreferences: MediaPreferences = .default) {
        self.id = id
        self.title = title
        self.canvasBaseURL = canvasBaseURL
        self.accountLabel = accountLabel
        self.createdAt = .now
        self.mediaPreferencesData = (try? JSONEncoder().encode(mediaPreferences)) ?? Data()
        self.courses = []
        self.syncRuns = []
        self.termDefinitions = []
    }

    public var mediaPreferences: MediaPreferences {
        get { (try? JSONDecoder().decode(MediaPreferences.self, from: mediaPreferencesData)) ?? .default }
        set { mediaPreferencesData = (try? JSONEncoder().encode(newValue)) ?? mediaPreferencesData }
    }
}

// MARK: - Course

@Model
public final class Course {
    #Unique<Course>([\.archive, \.canvasID])
    #Index<Course>([\.canvasID], [\.term])

    public var canvasID: Int
    public var name: String
    public var courseCode: String
    public var term: String?
    public var syllabusBodyHTML: String?          // from include[]=syllabus_body
    public var syllabusBodyLocalPath: String?     // rewritten, archive-relative
    public var bannerImageLocalPath: String?      // downloaded course card image, archive-relative
    /// Name of the Canvas sub-account the course sits in (see `CourseKind`).
    public var accountName: String?
    /// The course's letter-grade bands, as Canvas sent them (JSON), when students may see them.
    public var gradingScaleData: Data?
    public var gradingScale: [GradingBand] {
        get { gradingScaleData.flatMap { try? JSONDecoder().decode([GradingBand].self, from: $0) } ?? [] }
        set { gradingScaleData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue) }
    }
    public var defaultView: String?               // "modules" | "syllabus" | "wiki" ...
    public var startAt: Date?
    public var endAt: Date?
    public var isFavorite: Bool
    /// A group the student filed this course under ("Finance"), instead of its term.
    public var customGroup: String?
    public var selectedForSync: Bool
    public var syncMetaData: Data

    /// User-set outcome — see `CourseOutcome`. Stored raw because SwiftData
    /// enum-typed properties need a fixed non-optional default across schema
    /// changes; `outcome` below is the typed accessor everything else uses.
    public var outcomeRaw: String = CourseOutcome.active.rawValue

    /// Optional per-course override of the archive's `MediaPreferences`.
    public var mediaOverrideData: Data?

    /// Per-course override of when the course runs, for institutions (like
    /// Griffith's trimesters) where Canvas's own `startAt`/`endAt` are
    /// unreliable or absent. `nil` falls back to the archive's `TermDefinition`
    /// for `term`, which itself falls back to `startAt` + the configured term
    /// length — see `CourseTimeline.resolve`.
    public var customStartDate: Date?
    public var customEndDate: Date?
    /// Captured automatically the first time `customEndDate` is pushed later
    /// than a previously-set value — i.e. an extension — so the original
    /// deadline isn't lost. `nil` means never extended.
    public var originalEndDate: Date?

    @Relationship(deleteRule: .nullify)
    public var archive: Archive?

    @Relationship(deleteRule: .cascade, inverse: \CourseTab.course) public var tabs: [CourseTab]
    @Relationship(deleteRule: .cascade, inverse: \Module.course) public var modules: [Module]
    @Relationship(deleteRule: .cascade, inverse: \Page.course) public var pages: [Page]
    @Relationship(deleteRule: .cascade, inverse: \Assignment.course) public var assignments: [Assignment]
    @Relationship(deleteRule: .cascade, inverse: \DiscussionTopic.course) public var discussions: [DiscussionTopic]
    @Relationship(deleteRule: .cascade, inverse: \Announcement.course) public var announcements: [Announcement]
    @Relationship(deleteRule: .cascade, inverse: \FileNode.course) public var fileTree: [FileNode]
    @Relationship(deleteRule: .cascade, inverse: \ExternalPlaceholder.course) public var placeholders: [ExternalPlaceholder]
    @Relationship(deleteRule: .cascade, inverse: \AssignmentGroup.course) public var assignmentGroups: [AssignmentGroup]

    public init(canvasID: Int, name: String, courseCode: String) {
        self.canvasID = canvasID
        self.name = name
        self.courseCode = courseCode
        self.isFavorite = false
        self.selectedForSync = false
        self.outcomeRaw = CourseOutcome.active.rawValue
        self.syncMetaData = Self.encode(SyncMeta())
        self.tabs = []; self.modules = []; self.pages = []; self.assignments = []
        self.discussions = []; self.announcements = []; self.fileTree = []; self.placeholders = []
        self.assignmentGroups = []
    }

    public var syncMeta: SyncMeta {
        get { Self.decode(syncMetaData) }
        set { syncMetaData = Self.encode(newValue) }
    }

    public var outcome: CourseOutcome {
        get { CourseOutcome(rawValue: outcomeRaw) ?? .active }
        set { outcomeRaw = newValue.rawValue }
    }

    /// Excluded from GPA/WAM rollups (a dropped/withdrawn/audited unit),
    /// same as before this became a 3-way `outcome`.
    public var isDropped: Bool { outcome == .dropped }
    /// Included in GPA/WAM rollups like any other graded course — a fail is
    /// a real mark on the transcript, unlike a withdrawal.
    public var isFailed: Bool { outcome == .failed }
    /// User marked the unit as completed successfully. Not excluded from
    /// rollups — if it carries a numeric mark that mark still counts; a
    /// pass/fail unit with no percentage simply contributes nothing.
    public var isPassed: Bool { outcome == .passed }

    /// Pushes `customEndDate` out, capturing the prior value as
    /// `originalEndDate` the first time this happens so the extension is
    /// visible later rather than silently overwritten.
    public func extendEndDate(to newDate: Date) {
        if originalEndDate == nil, let existing = customEndDate {
            originalEndDate = existing
        }
        customEndDate = newDate
    }

    public func effectiveMediaPreferences(archiveDefault: MediaPreferences) -> MediaPreferences {
        guard let data = mediaOverrideData,
              let override = try? JSONDecoder().decode(MediaPreferences.self, from: data)
        else { return archiveDefault }
        return override
    }

    static func encode(_ m: SyncMeta) -> Data { (try? JSONEncoder().encode(m)) ?? Data() }
    static func decode(_ d: Data) -> SyncMeta { (try? JSONDecoder().decode(SyncMeta.self, from: d)) ?? SyncMeta() }
}

public enum CourseOutcome: String, Codable, Sendable, CaseIterable {
    case active, passed, dropped, failed

    public var label: String {
        switch self {
        case .active: "Active"
        case .passed: "Passed"
        case .dropped: "Dropped / Withdrawn"
        case .failed: "Failed"
        }
    }
}

/// Maps a Canvas `term` string (e.g. "Trimester 3 2024") to the dates it
/// actually ran, for institutions whose Canvas courses don't reliably carry
/// `startAt`/`endAt` themselves. One row per distinct term name seen in the
/// archive; created on demand from Settings' term-dates editor, never by
/// sync. A per-course override (`Course.customStartDate`/`customEndDate`)
/// takes precedence over this when both are set — see `CourseTimeline`.
@Model
public final class TermDefinition {
    #Unique<TermDefinition>([\.archive, \.name])

    public var name: String
    public var startDate: Date?
    public var endDate: Date?
    /// Captured automatically the first time `endDate` is pushed later than
    /// a previously-set value — an extension applied at the whole-term level.
    public var originalEndDate: Date?

    @Relationship(deleteRule: .nullify)
    public var archive: Archive?

    public init(name: String) {
        self.name = name
    }

    public func extendEndDate(to newDate: Date) {
        if originalEndDate == nil, let existing = endDate {
            originalEndDate = existing
        }
        endDate = newDate
    }
}

/// Mirrors the Canvas course navigation menu (`/api/v1/courses/:id/tabs`) so the
/// offline sidebar hides tabs the student never had access to.
@Model
public final class CourseTab {
    public var canvasID: String       // "modules", "assignments", "context_external_tool_1234"
    public var label: String
    public var position: Int
    public var isHidden: Bool
    public var isUnused: Bool
    public var externalURL: String?
    @Relationship(deleteRule: .nullify) public var course: Course?

    public init(canvasID: String, label: String, position: Int) {
        self.canvasID = canvasID; self.label = label; self.position = position
        self.isHidden = false; self.isUnused = false
    }
}

// MARK: - Modules

@Model
public final class Module {
    #Index<Module>([\.position])

    public var canvasID: Int
    public var name: String
    public var position: Int
    public var unlockAt: Date?
    public var requireSequentialProgress: Bool
    public var publishedState: Bool
    public var completedState: String?     // "locked" | "unlocked" | "started" | "completed"
    public var syncMetaData: Data

    @Relationship(deleteRule: .nullify) public var course: Course?
    @Relationship(deleteRule: .cascade, inverse: \ModuleItem.module) public var items: [ModuleItem]

    public init(canvasID: Int, name: String, position: Int) {
        self.canvasID = canvasID; self.name = name; self.position = position
        self.requireSequentialProgress = false; self.publishedState = true
        self.syncMetaData = Course.encode(SyncMeta())
        self.items = []
    }

    public var syncMeta: SyncMeta {
        get { Course.decode(syncMetaData) } set { syncMetaData = Course.encode(newValue) }
    }
}

@Model
public final class ModuleItem {
    #Index<ModuleItem>([\.position])

    public enum Kind: String, Codable, Sendable {
        case page = "Page", assignment = "Assignment", quiz = "Quiz"
        case file = "File", discussion = "Discussion", subHeader = "SubHeader"
        case externalURL = "ExternalUrl", externalTool = "ExternalTool"
    }

    public var canvasID: Int
    public var title: String
    public var position: Int
    public var indent: Int
    public var kindRaw: String
    public var contentID: Int?            // page/assignment/file id this item points at
    public var pageURLSlug: String?      // for Page items Canvas keys by slug, not id
    public var externalURL: String?
    public var completionRequirement: String?   // "must_view" | "must_submit" | ...
    public var completed: Bool
    public var syncMetaData: Data

    @Relationship(deleteRule: .nullify) public var module: Module?
    @Relationship(deleteRule: .nullify) public var lockStatus: LockStatus?

    public var kind: Kind { Kind(rawValue: kindRaw) ?? .externalURL }

    public init(canvasID: Int, title: String, position: Int, kind: Kind) {
        self.canvasID = canvasID; self.title = title; self.position = position
        self.indent = 0; self.kindRaw = kind.rawValue; self.completed = false
        self.syncMetaData = Course.encode(SyncMeta())
    }

    public var syncMeta: SyncMeta {
        get { Course.decode(syncMetaData) } set { syncMetaData = Course.encode(newValue) }
    }
}

// MARK: - Pages / Wiki

@Model
public final class Page {
    #Unique<Page>([\.course, \.urlSlug])

    public var canvasID: Int?
    public var urlSlug: String
    public var title: String
    public var bodyHTML: String?
    public var localPath: String?         // rewritten HTML on disk, archive-relative
    public var editedAt: Date?
    public var isFrontPage: Bool
    public var syncMetaData: Data

    @Relationship(deleteRule: .nullify) public var course: Course?
    @Relationship(deleteRule: .cascade) public var assets: [LocalAsset]
    @Relationship(deleteRule: .nullify) public var lockStatus: LockStatus?

    public init(urlSlug: String, title: String) {
        self.urlSlug = urlSlug; self.title = title; self.isFrontPage = false
        self.syncMetaData = Course.encode(SyncMeta()); self.assets = []
    }

    public var syncMeta: SyncMeta {
        get { Course.decode(syncMetaData) } set { syncMetaData = Course.encode(newValue) }
    }
}

// MARK: - Assignments / Submissions

@Model
public final class Assignment {
    #Index<Assignment>([\.dueAt])

    public var canvasID: Int
    public var name: String
    public var descriptionHTML: String?
    public var localPath: String?
    public var dueAt: Date?
    public var lockAt: Date?
    public var unlockAt: Date?
    public var pointsPossible: Double?
    public var submissionTypes: [String]
    public var htmlURL: String?
    public var syncMetaData: Data

    /// User-set: the instructor granted a deadline extension, so a late
    /// submission shouldn't read as an overdue/late penalty in the timeline.
    public var hasApprovedExtension: Bool = false
    /// The class's mean, lowest and highest mark, when the teacher shows them.
    public var classMean: Double?
    public var classLow: Double?
    public var classHigh: Double?

    @Relationship(deleteRule: .nullify) public var course: Course?
    @Relationship(deleteRule: .cascade, inverse: \Submission.assignment) public var submission: Submission?
    @Relationship(deleteRule: .cascade, inverse: \RubricCriterion.assignment) public var rubric: [RubricCriterion]
    @Relationship(deleteRule: .cascade) public var assets: [LocalAsset]
    @Relationship(deleteRule: .nullify) public var lockStatus: LockStatus?
    @Relationship(deleteRule: .nullify) public var assignmentGroup: AssignmentGroup?

    public init(canvasID: Int, name: String) {
        self.canvasID = canvasID; self.name = name
        self.submissionTypes = []
        self.hasApprovedExtension = false
        self.syncMetaData = Course.encode(SyncMeta()); self.rubric = []; self.assets = []
    }

    public var syncMeta: SyncMeta {
        get { Course.decode(syncMetaData) } set { syncMetaData = Course.encode(newValue) }
    }
}

@Model
public final class Submission {
    public var canvasID: Int?
    public var submittedAt: Date?
    public var workflowState: String?         // "submitted" | "graded" | "unsubmitted"
    public var score: Double?
    public var grade: String?
    public var gradedAt: Date?
    public var bodyHTML: String?             // text-entry submissions
    public var submissionType: String?
    public var attempt: Int?
    public var late: Bool
    public var excused: Bool

    @Relationship(deleteRule: .nullify) public var assignment: Assignment?
    /// The student's own uploaded attachments for this submission.
    @Relationship(deleteRule: .cascade) public var attachments: [LocalAsset]
    /// Marker/instructor feedback thread (`include[]=submission_comments`).
    @Relationship(deleteRule: .cascade, inverse: \SubmissionComment.submission) public var comments: [SubmissionComment]

    public init() { self.late = false; self.excused = false; self.attachments = []; self.comments = [] }
}

/// One entry in a submission's feedback thread — instructor or peer-review
/// comments, from `submission_comments` on the submissions API.
@Model
public final class SubmissionComment {
    public var canvasID: Int?
    public var authorName: String?
    public var comment: String
    public var createdAt: Date?
    @Relationship(deleteRule: .nullify) public var submission: Submission?

    public init(comment: String) { self.comment = comment }
}

@Model
public final class RubricCriterion {
    public var canvasID: String
    public var descriptionText: String
    public var longDescription: String?
    public var points: Double
    public var earnedPoints: Double?          // from the rubric assessment, if graded
    public var earnedComments: String?
    public var position: Int
    @Relationship(deleteRule: .nullify) public var assignment: Assignment?

    public init(canvasID: String, descriptionText: String, points: Double, position: Int) {
        self.canvasID = canvasID; self.descriptionText = descriptionText
        self.points = points; self.position = position
    }
}

/// `GET /courses/:id/assignment_groups?include[]=assignments` — the weight
/// (percentage of the course total) each group of assignments contributes.
/// Needed to compute a real weighted course percentage rather than a naive
/// points-earned/points-possible ratio.
@Model
public final class AssignmentGroup {
    public var canvasID: Int
    public var name: String
    public var weightPercent: Double     // e.g. 20.0 == 20% of the course total
    public var position: Int

    @Relationship(deleteRule: .nullify) public var course: Course?
    @Relationship(deleteRule: .nullify, inverse: \Assignment.assignmentGroup) public var assignments: [Assignment]

    public init(canvasID: Int, name: String, weightPercent: Double, position: Int) {
        self.canvasID = canvasID; self.name = name
        self.weightPercent = weightPercent; self.position = position
        self.assignments = []
    }
}

// MARK: - Discussions & Announcements
//
// Canvas models both as `discussion_topics`; announcements are the subset with
// `is_announcement == true`. We keep separate models for a cleaner sidebar.

@Model
public final class DiscussionTopic {
    public var canvasID: Int
    public var title: String
    public var messageHTML: String?
    public var localPath: String?
    public var authorName: String?
    public var postedAt: Date?
    public var lockedForUser: Bool
    public var syncMetaData: Data

    @Relationship(deleteRule: .nullify) public var course: Course?
    @Relationship(deleteRule: .cascade, inverse: \DiscussionEntry.topic) public var entries: [DiscussionEntry]
    @Relationship(deleteRule: .cascade) public var assets: [LocalAsset]

    public init(canvasID: Int, title: String) {
        self.canvasID = canvasID; self.title = title; self.lockedForUser = false
        self.syncMetaData = Course.encode(SyncMeta()); self.entries = []; self.assets = []
    }

    public var syncMeta: SyncMeta {
        get { Course.decode(syncMetaData) } set { syncMetaData = Course.encode(newValue) }
    }
}

@Model
public final class DiscussionEntry {
    public var canvasID: Int
    public var parentID: Int?                 // nil == top-level reply
    public var authorName: String?
    public var messageHTML: String?
    public var createdAt: Date?
    public var updatedAt: Date?
    public var depth: Int
    @Relationship(deleteRule: .nullify) public var topic: DiscussionTopic?
    @Relationship(deleteRule: .cascade) public var assets: [LocalAsset]

    public init(canvasID: Int, depth: Int) {
        self.canvasID = canvasID; self.depth = depth; self.assets = []
    }
}

@Model
public final class Announcement {
    #Index<Announcement>([\.postedAt])

    public var canvasID: Int
    public var title: String
    public var messageHTML: String?
    public var localPath: String?
    public var authorName: String?
    public var postedAt: Date?
    public var syncMetaData: Data

    @Relationship(deleteRule: .nullify) public var course: Course?
    @Relationship(deleteRule: .cascade) public var assets: [LocalAsset]

    public init(canvasID: Int, title: String) {
        self.canvasID = canvasID; self.title = title
        self.syncMetaData = Course.encode(SyncMeta()); self.assets = []
    }

    public var syncMeta: SyncMeta {
        get { Course.decode(syncMetaData) } set { syncMetaData = Course.encode(newValue) }
    }
}

// MARK: - Files & folders

@Model
public final class FileNode {
    #Index<FileNode>([\.isFolder], [\.canvasID])

    public var canvasID: Int
    public var isFolder: Bool
    public var name: String
    public var parentCanvasID: Int?
    public var fullPath: String              // Canvas "full_name" folder path
    public var contentType: String?
    public var sizeBytes: Int64
    public var canvasUpdatedAt: Date?
    public var canvasURL: String?           // /files/:id/download?verifier=...
    public var lockedForUser: Bool
    public var unlockAt: Date?
    public var lockAt: Date?
    public var hiddenForUser: Bool

    @Relationship(deleteRule: .nullify) public var course: Course?
    @Relationship(deleteRule: .cascade) public var asset: LocalAsset?
    @Relationship(deleteRule: .nullify) public var lockStatus: LockStatus?

    public init(canvasID: Int, isFolder: Bool, name: String, fullPath: String) {
        self.canvasID = canvasID; self.isFolder = isFolder; self.name = name
        self.fullPath = fullPath; self.sizeBytes = 0
        self.lockedForUser = false; self.hiddenForUser = false
    }
}

// MARK: - Local assets (the bytes on disk)

@Model
public final class LocalAsset {
    #Unique<LocalAsset>([\.relativePath])
    #Index<LocalAsset>([\.sha256], [\.originRole])

    public enum OriginRole: String, Codable, Sendable {
        case courseFile, embeddedImage, htmlBody, syllabus
        case submissionUpload, discussionAttachment
        case localizedVideo, mathAsset, viewerAsset, weblocShortcut, courseBanner
    }

    public enum DownloadState: String, Codable, Sendable {
        case planned, downloading, complete, failed, skippedLocked, skippedByPolicy
    }

    public var id: UUID
    public var originRole: String
    public var sourceURL: String?            // absolute Canvas/S3/YouTube URL
    public var relativePath: String          // archive-root-relative POSIX path
    public var mimeType: String?
    public var sizeBytes: Int64
    public var sha256: String?
    public var etag: String?
    public var downloadStateRaw: String
    public var revision: Int
    public var supersedesRelativePath: String?   // prior revision kept on disk
    public var lastDownloadedAt: Date?
    public var lastError: String?
    public var isPresignedRedirect: Bool     // saw a 302 → S3/Cloudflare

    public var role: OriginRole { OriginRole(rawValue: originRole) ?? .courseFile }
    public var downloadState: DownloadState {
        get { DownloadState(rawValue: downloadStateRaw) ?? .planned }
        set { downloadStateRaw = newValue.rawValue }
    }

    public init(id: UUID = UUID(),
                role: OriginRole,
                relativePath: String,
                sourceURL: String? = nil) {
        self.id = id
        self.originRole = role.rawValue
        self.relativePath = relativePath
        self.sourceURL = sourceURL
        self.sizeBytes = 0
        self.downloadStateRaw = DownloadState.planned.rawValue
        self.revision = 0
        self.isPresignedRedirect = false
    }
}

// MARK: - Lock status (shared, normalized)

@Model
public final class LockStatus {
    public var lockedForUser: Bool
    public var lockExplanation: String?
    public var unlockAt: Date?
    public var lockAt: Date?
    /// Raw `lock_info` payload (module/context) preserved verbatim for the UI.
    public var lockInfoJSON: String?
    public var capturedAt: Date

    public init(lockedForUser: Bool) {
        self.lockedForUser = lockedForUser
        self.capturedAt = .now
    }
}

// MARK: - External / LTI placeholders

@Model
public final class ExternalPlaceholder {
    public enum Vendor: String, Codable, Sendable {
        case gradescope, edstem, panopto, perusall, zoom, youtube, drmVideo, genericLTI
    }

    public var canvasID: String              // module-item / tab id it came from
    public var vendorRaw: String
    public var title: String
    public var launchURL: String
    public var contextDescription: String?   // where it appeared: module name, tab...
    public var weblocRelativePath: String?   // exported .webloc / .url shortcut

    @Relationship(deleteRule: .nullify) public var course: Course?

    public var vendor: Vendor { Vendor(rawValue: vendorRaw) ?? .genericLTI }

    public init(canvasID: String, vendor: Vendor, title: String, launchURL: String) {
        self.canvasID = canvasID; self.vendorRaw = vendor.rawValue
        self.title = title; self.launchURL = launchURL
    }
}

// MARK: - Sync run log

@Model
public final class SyncRun {
    public var id: UUID
    public var startedAt: Date
    public var finishedAt: Date?
    public var courseCanvasIDs: [Int]
    public var itemsDiscovered: Int
    public var itemsUpdated: Int
    public var bytesDownloaded: Int64
    public var requestCount: Int
    public var throttleWaitSeconds: Double
    public var failureSummaryJSON: String?
    public var wasCancelled: Bool

    @Relationship(deleteRule: .nullify) public var archive: Archive?

    public init(courseCanvasIDs: [Int]) {
        self.id = UUID()
        self.startedAt = .now
        self.courseCanvasIDs = courseCanvasIDs
        self.itemsDiscovered = 0; self.itemsUpdated = 0
        self.bytesDownloaded = 0; self.requestCount = 0
        self.throttleWaitSeconds = 0; self.wasCancelled = false
    }
}
