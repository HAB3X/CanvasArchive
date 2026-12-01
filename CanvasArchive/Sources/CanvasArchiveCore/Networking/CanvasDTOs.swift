import Foundation

// =============================================================================
// CanvasDTOs.swift
//
// `Decodable & Sendable` wire structs mirroring the subset of the Canvas REST
// JSON this archiver consumes. These are deliberately *transport* types: lenient,
// mostly-optional, snake_case-mapped. The SwiftData `@Model` layer
// (Models/Models.swift) is the source of truth; a sync step maps DTO → model.
//
// Canvas JSON quirks handled here:
//   * `id` is a JSON number for every first-class entity — decoded as `Int64`
//     via `CanvasID` (Canvas IDs comfortably exceed 2^31 on large installs).
//     The `application/json+canvas-string-ids` opt-in is deliberately NOT used.
//   * Timestamps are ISO-8601, usually `…Z` but sometimes with fractional
//     seconds and occasionally date-only. `CanvasJSON.decoder()` tries all three.
//   * `lock_info` / `context_module` are free-form — captured verbatim as
//     ``CanvasCodableValue`` so the UI can show Canvas's own wording.
//   * The `file` object keys its MIME type as `"content-type"` (hyphen), which
//     no key strategy round-trips, so it needs an explicit `CodingKeys` case.
// =============================================================================

// MARK: - Shared decoder

public enum CanvasJSON {

    /// The decoder every Canvas response should be run through.
    ///
    /// Fresh instance per call: `JSONDecoder` is not `Sendable`, and a Canvas
    /// client is `Sendable`, so it cannot cache one. Construction is cheap
    /// relative to a network round-trip.
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                throw DecodingError.valueNotFound(Date.self, .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Nil date"))
            }
            let raw = try container.decode(String.self)
            if let date = parseDate(raw) { return date }
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Unrecognised ISO-8601 date: \(raw)"))
        }
        return decoder
    }

    /// Parse the three date shapes Canvas emits. Public so sync code that reads
    /// dates out of ``CanvasCodableValue`` blobs can reuse it.
    public static func parseDate(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let d = isoFractional.date(from: s) { return d }
        if let d = isoPlain.date(from: s) { return d }
        if s.count == 10, let d = dateOnly.date(from: s) { return d }
        return nil
    }

    // `ISO8601DateFormatter` / `DateFormatter` are thread-safe for concurrent
    // parsing; a shared instance avoids rebuilding one per timestamp.
    nonisolated(unsafe) private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let dateOnly: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

// MARK: - Primitive helpers

/// A Canvas entity identifier. Always a JSON number on the wire; wide enough for
/// large installs. Also tolerates the string form in case a caller opts into
/// `canvas-string-ids` upstream.
public struct CanvasID: Decodable, Sendable, Hashable, CustomStringConvertible {
    public let value: Int64
    public init(_ value: Int64) { self.value = value }
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int64.self) { value = i; return }
        if let s = try? c.decode(String.self), let i = Int64(s) { value = i; return }
        if let d = try? c.decode(Double.self) { value = Int64(d); return }
        throw DecodingError.typeMismatch(Int64.self, .init(
            codingPath: decoder.codingPath, debugDescription: "Not a Canvas id"))
    }
    public var description: String { String(value) }
    /// Narrowing accessor for the many model layers that store `Int`.
    public var int: Int { Int(truncatingIfNeeded: value) }
}

/// Type-erased JSON value for fields Canvas does not schema (`lock_info`,
/// `context_module`, `permissions`, `rubric_assessment` payloads …). Round-trips
/// back to a compact JSON string for verbatim storage.
public enum CanvasCodableValue: Decodable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([CanvasCodableValue])
    case object([String: CanvasCodableValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let v = try? c.decode(Bool.self) { self = .bool(v); return }
        if let v = try? c.decode(Int64.self) { self = .int(v); return }
        if let v = try? c.decode(Double.self) { self = .double(v); return }
        if let v = try? c.decode(String.self) { self = .string(v); return }
        if let v = try? c.decode([CanvasCodableValue].self) { self = .array(v); return }
        if let v = try? c.decode([String: CanvasCodableValue].self) { self = .object(v); return }
        throw DecodingError.dataCorrupted(.init(
            codingPath: decoder.codingPath,
            debugDescription: "Unsupported JSON value"))
    }

    public var jsonObject: Any {
        switch self {
        case .null:            return NSNull()
        case .bool(let b):     return b
        case .int(let i):      return i
        case .double(let d):   return d
        case .string(let s):   return s
        case .array(let a):    return a.map(\.jsonObject)
        case .object(let o):   return o.mapValues(\.jsonObject)
        }
    }

    /// Compact, key-sorted JSON string (for `LockStatus.lockInfoJSON` etc.).
    public var jsonString: String? {
        let obj = jsonObject
        if JSONSerialization.isValidJSONObject(obj) {
            return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) }
        }
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed]))
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    public subscript(key: String) -> CanvasCodableValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }
}

// MARK: - Lock / availability (shared)

/// Canvas's free-form `lock_info`. Well-known fields are surfaced; the whole
/// blob is retained in ``raw`` for the offline "why is this locked" UI.
public struct CanvasLockInfoDTO: Decodable, Sendable {
    public var assetString: String?
    public var unlockAt: Date?
    public var lockAt: Date?
    public var manuallyLocked: Bool?
    public var contextModule: CanvasCodableValue?
    public var raw: CanvasCodableValue?

    private enum CodingKeys: String, CodingKey {
        case assetString = "asset_string"
        case unlockAt = "unlock_at"
        case lockAt = "lock_at"
        case manuallyLocked = "manually_locked"
        case contextModule = "context_module"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        assetString = try c.decodeIfPresent(String.self, forKey: .assetString)
        unlockAt = try c.decodeIfPresent(Date.self, forKey: .unlockAt)
        lockAt = try c.decodeIfPresent(Date.self, forKey: .lockAt)
        manuallyLocked = try c.decodeIfPresent(Bool.self, forKey: .manuallyLocked)
        contextModule = try c.decodeIfPresent(CanvasCodableValue.self, forKey: .contextModule)
        raw = try? CanvasCodableValue(from: decoder)
    }
}

/// The availability trio that rides along on module items, assignments, files
/// and pages under slightly different key names.
public struct CanvasAvailabilityDTO: Decodable, Sendable {
    public var lockedForUser: Bool?
    public var lockExplanation: String?
    public var lockInfo: CanvasLockInfoDTO?
    public var unlockAt: Date?
    public var lockAt: Date?

    private enum CodingKeys: String, CodingKey {
        case lockedForUser = "locked_for_user"
        case lockExplanation = "lock_explanation"
        case lockInfo = "lock_info"
        case unlockAt = "unlock_at"
        case lockAt = "lock_at"
    }
}

// MARK: - Course

public struct CanvasTermDTO: Decodable, Sendable {
    public var id: CanvasID?
    public var name: String?
    public var startAt: Date?
    public var endAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id, name
        case startAt = "start_at"
        case endAt = "end_at"
    }
}

public struct CanvasCourseDTO: Decodable, Sendable {
    public var id: CanvasID
    public var name: String?
    public var courseCode: String?
    public var workflowState: String?
    public var syllabusBody: String?
    public var defaultView: String?
    public var term: CanvasTermDTO?
    public var enrollmentTermID: CanvasID?
    public var startAt: Date?
    public var endAt: Date?
    public var isPublic: Bool?
    public var publicDescription: String?
    public var imageDownloadURL: String?
    public var hideFinalGrades: Bool?
    public var timeZone: String?
    /// The sub-account the course sits in (`include[]=account`).
    public var account: Account?
    public struct Account: Decodable, Sendable { public var name: String? }

    private enum CodingKeys: String, CodingKey {
        case id, name, term
        case courseCode = "course_code"
        case workflowState = "workflow_state"
        case syllabusBody = "syllabus_body"
        case defaultView = "default_view"
        case enrollmentTermID = "enrollment_term_id"
        case startAt = "start_at"
        case endAt = "end_at"
        case isPublic = "is_public"
        case publicDescription = "public_description"
        case imageDownloadURL = "image_download_url"
        case hideFinalGrades = "hide_final_grades"
        case timeZone = "time_zone"
        case account
    }
}

/// `GET /courses/:id/tabs`
public struct CanvasTabDTO: Decodable, Sendable {
    public var id: String
    public var label: String?
    public var position: Int?
    public var visibility: String?
    public var hidden: Bool?
    public var type: String?
    public var htmlURL: String?
    public var fullURL: String?
    public var url: String?

    private enum CodingKeys: String, CodingKey {
        case id, label, position, visibility, hidden, type, url
        case htmlURL = "html_url"
        case fullURL = "full_url"
    }
}

// MARK: - Modules

public struct CanvasModuleDTO: Decodable, Sendable {
    public var id: CanvasID
    public var name: String?
    public var position: Int?
    public var unlockAt: Date?
    public var requireSequentialProgress: Bool?
    public var publishFinalGrade: Bool?
    public var published: Bool?
    public var state: String?            // "locked" | "unlocked" | "started" | "completed"
    public var completedAt: Date?
    public var itemsCount: Int?
    public var itemsURL: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, position, published, state
        case unlockAt = "unlock_at"
        case requireSequentialProgress = "require_sequential_progress"
        case publishFinalGrade = "publish_final_grade"
        case completedAt = "completed_at"
        case itemsCount = "items_count"
        case itemsURL = "items_url"
    }
}

public struct CanvasCompletionRequirementDTO: Decodable, Sendable {
    public var type: String?            // "must_view" | "must_submit" | "min_score" | …
    public var minScore: Double?
    public var completed: Bool?

    private enum CodingKeys: String, CodingKey {
        case type, completed
        case minScore = "min_score"
    }
}

/// `content_details` — the extra block Canvas adds when the module-items request
/// includes `include[]=content_details`.
public struct CanvasContentDetailsDTO: Decodable, Sendable {
    public var pointsPossible: Double?
    public var dueAt: Date?
    public var unlockAt: Date?
    public var lockAt: Date?
    public var lockedForUser: Bool?
    public var lockExplanation: String?
    public var lockInfo: CanvasLockInfoDTO?

    private enum CodingKeys: String, CodingKey {
        case pointsPossible = "points_possible"
        case dueAt = "due_at"
        case unlockAt = "unlock_at"
        case lockAt = "lock_at"
        case lockedForUser = "locked_for_user"
        case lockExplanation = "lock_explanation"
        case lockInfo = "lock_info"
    }
}

public struct CanvasModuleItemDTO: Decodable, Sendable {
    public var id: CanvasID
    public var moduleID: CanvasID?
    public var position: Int?
    public var title: String?
    public var indent: Int?
    /// "Page" | "Assignment" | "Quiz" | "File" | "Discussion" | "SubHeader" |
    /// "ExternalUrl" | "ExternalTool"
    public var type: String?
    /// Present for Assignment/Quiz/File/Discussion items; absent for Page/SubHeader.
    public var contentID: CanvasID?
    /// Pages are addressed by slug, not numeric id.
    public var pageURL: String?
    public var externalURL: String?
    public var newTab: Bool?
    public var htmlURL: String?
    public var url: String?             // API URL of the underlying content
    public var published: Bool?
    public var completionRequirement: CanvasCompletionRequirementDTO?
    public var contentDetails: CanvasContentDetailsDTO?

    private enum CodingKeys: String, CodingKey {
        case id, position, title, indent, type, url, published
        case moduleID = "module_id"
        case contentID = "content_id"
        case pageURL = "page_url"
        case externalURL = "external_url"
        case newTab = "new_tab"
        case htmlURL = "html_url"
        case completionRequirement = "completion_requirement"
        case contentDetails = "content_details"
    }
}

// MARK: - Pages / Wiki

public struct CanvasUserStubDTO: Decodable, Sendable {
    public var id: CanvasID?
    public var displayName: String?
    public var anonymousID: String?
    public var avatarImageURL: String?
    public var htmlURL: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case anonymousID = "anonymous_id"
        case avatarImageURL = "avatar_image_url"
        case htmlURL = "html_url"
    }
}

public struct CanvasPageDTO: Decodable, Sendable {
    public var pageID: CanvasID?
    public var url: String              // slug
    public var title: String?
    public var body: String?
    public var createdAt: Date?
    public var updatedAt: Date?
    public var editedAt: Date?
    public var published: Bool?
    public var frontPage: Bool?
    public var lockedForUser: Bool?
    public var lockInfo: CanvasLockInfoDTO?
    public var lockExplanation: String?
    public var editingRoles: String?
    public var lastEditedBy: CanvasUserStubDTO?

    private enum CodingKeys: String, CodingKey {
        case url, title, body, published
        case pageID = "page_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case editedAt = "edited_at"
        case frontPage = "front_page"
        case lockedForUser = "locked_for_user"
        case lockInfo = "lock_info"
        case lockExplanation = "lock_explanation"
        case editingRoles = "editing_roles"
        case lastEditedBy = "last_edited_by"
    }
}

// MARK: - Assignments

public struct CanvasRubricRatingDTO: Decodable, Sendable {
    public var id: String?
    public var description: String?
    public var longDescription: String?
    public var points: Double?

    private enum CodingKeys: String, CodingKey {
        case id, description, points
        case longDescription = "long_description"
    }
}

/// One row of an assignment's rubric (`rubric[]`). Canvas keys rubric criteria
/// by **string** ids, unlike every other entity.
public struct CanvasRubricCriterionDTO: Decodable, Sendable {
    public var id: String
    public var description: String?
    public var longDescription: String?
    public var points: Double?
    public var criterionUseRange: Bool?
    public var ratings: [CanvasRubricRatingDTO]?

    private enum CodingKeys: String, CodingKey {
        case id, description, points, ratings
        case longDescription = "long_description"
        case criterionUseRange = "criterion_use_range"
    }
}

public struct CanvasRubricSettingsDTO: Decodable, Sendable {
    public var id: CanvasID?
    public var title: String?
    public var pointsPossible: Double?
    public var freeFormCriterionComments: Bool?
    public var hidePoints: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, title
        case pointsPossible = "points_possible"
        case freeFormCriterionComments = "free_form_criterion_comments"
        case hidePoints = "hide_points"
    }
}

/// One letter-grade band of a grading scale: `name` from `value` (0–1) up.
public struct GradingBand: Codable, Sendable, Equatable {
    public var name: String
    public var value: Double
    public init(name: String, value: Double) { self.name = name; self.value = value }
}

/// `GET /courses/:id/grading_standards` entry.
public struct CanvasGradingStandardDTO: Decodable, Sendable {
    public var title: String?
    public var gradingScheme: [GradingBand]?
    public var bands: [GradingBand] { gradingScheme ?? [] }
    private enum CodingKeys: String, CodingKey {
        case title
        case gradingScheme = "grading_scheme"
    }
}

/// `score_statistics` on an assignment: the class's mean, lowest and highest mark.
public struct CanvasScoreStatisticsDTO: Codable, Sendable, Equatable {
    public var mean: Double?
    public var min: Double?
    public var max: Double?
}

/// An entry of `all_dates[]` — per-section/override due & availability windows.
public struct CanvasAssignmentDateDTO: Decodable, Sendable {
    public var id: CanvasID?
    public var base: Bool?
    public var title: String?
    public var dueAt: Date?
    public var unlockAt: Date?
    public var lockAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id, base, title
        case dueAt = "due_at"
        case unlockAt = "unlock_at"
        case lockAt = "lock_at"
    }
}

public struct CanvasAssignmentDTO: Decodable, Sendable {
    public var id: CanvasID
    public var courseID: CanvasID?
    public var name: String?
    public var description: String?
    public var dueAt: Date?
    public var lockAt: Date?
    public var unlockAt: Date?
    public var allDates: [CanvasAssignmentDateDTO]?
    public var pointsPossible: Double?
    public var gradingType: String?
    public var submissionTypes: [String]?
    public var allowedExtensions: [String]?
    public var htmlURL: String?
    public var published: Bool?
    public var omitFromFinalGrade: Bool?
    public var isQuizAssignment: Bool?
    /// A Canvas New Quiz (the quiz lives in the New Quizzes service).
    public var isQuizLTIAssignment: Bool?
    public var quizID: CanvasID?
    public var lockedForUser: Bool?
    public var lockInfo: CanvasLockInfoDTO?
    public var lockExplanation: String?
    public var rubric: [CanvasRubricCriterionDTO]?
    public var rubricSettings: CanvasRubricSettingsDTO?
    public var hasSubmittedSubmissions: Bool?
    public var submission: CanvasSubmissionDTO?     // when include[]=submission
    public var assignmentGroupID: CanvasID?
    public var updatedAt: Date?
    /// The class's marks, when the teacher shows them (`include[]=score_statistics`).
    public var scoreStatistics: CanvasScoreStatisticsDTO?

    private enum CodingKeys: String, CodingKey {
        case id, name, description, rubric, published, submission
        case scoreStatistics = "score_statistics"
        case updatedAt = "updated_at"
        case courseID = "course_id"
        case dueAt = "due_at"
        case lockAt = "lock_at"
        case unlockAt = "unlock_at"
        case allDates = "all_dates"
        case pointsPossible = "points_possible"
        case gradingType = "grading_type"
        case submissionTypes = "submission_types"
        case allowedExtensions = "allowed_extensions"
        case htmlURL = "html_url"
        case omitFromFinalGrade = "omit_from_final_grade"
        case isQuizAssignment = "is_quiz_assignment"
        case isQuizLTIAssignment = "is_quiz_lti_assignment"
        case quizID = "quiz_id"
        case lockedForUser = "locked_for_user"
        case lockInfo = "lock_info"
        case lockExplanation = "lock_explanation"
        case rubricSettings = "rubric_settings"
        case hasSubmittedSubmissions = "has_submitted_submissions"
        case assignmentGroupID = "assignment_group_id"
    }
}

/// `GET /courses/:id/assignment_groups` — the weight (percentage of the
/// course total) each group of assignments contributes to the final grade.
public struct CanvasAssignmentGroupDTO: Decodable, Sendable {
    public var id: CanvasID
    public var name: String?
    public var position: Int?
    public var groupWeight: Double?

    private enum CodingKeys: String, CodingKey {
        case id, name, position
        case groupWeight = "group_weight"
    }
}

// MARK: - Submissions

public struct CanvasSubmissionCommentDTO: Decodable, Sendable {
    public var id: CanvasID?
    public var authorID: CanvasID?
    public var authorName: String?
    public var comment: String?
    public var createdAt: Date?
    public var editedAt: Date?
    public var mediaComment: CanvasCodableValue?
    public var attachments: [CanvasFileDTO]?

    private enum CodingKeys: String, CodingKey {
        case id, comment, attachments
        case authorID = "author_id"
        case authorName = "author_name"
        case createdAt = "created_at"
        case editedAt = "edited_at"
        case mediaComment = "media_comment"
    }
}

public struct CanvasSubmissionDTO: Decodable, Sendable {
    public var id: CanvasID?
    public var assignmentID: CanvasID?
    public var userID: CanvasID?
    public var submittedAt: Date?
    public var workflowState: String?
    public var score: Double?
    public var grade: String?
    public var gradedAt: Date?
    public var attempt: Int?
    public var late: Bool?
    public var missing: Bool?
    public var excused: Bool?
    public var body: String?
    public var submissionType: String?
    public var previewURL: String?
    public var url: String?             // for url-entry submissions
    public var attachments: [CanvasFileDTO]?
    public var submissionComments: [CanvasSubmissionCommentDTO]?
    /// `{ "<criterionID>": { "points": …, "comments": …, "rating_id": … } }`
    public var rubricAssessment: CanvasCodableValue?

    private enum CodingKeys: String, CodingKey {
        case id, score, grade, attempt, late, missing, excused, body, url, attachments
        case assignmentID = "assignment_id"
        case userID = "user_id"
        case submittedAt = "submitted_at"
        case workflowState = "workflow_state"
        case gradedAt = "graded_at"
        case submissionType = "submission_type"
        case previewURL = "preview_url"
        case submissionComments = "submission_comments"
        case rubricAssessment = "rubric_assessment"
    }
}

// MARK: - Discussions & Announcements

/// One node of a discussion's threaded `view` (`GET …/discussion_topics/:id/view`).
/// Recursive: `replies` holds the same shape.
public struct CanvasDiscussionEntryDTO: Decodable, Sendable {
    public var id: CanvasID?
    public var userID: CanvasID?
    public var parentID: CanvasID?
    public var editorID: CanvasID?
    public var createdAt: Date?
    public var updatedAt: Date?
    public var ratingCount: Int?
    public var ratingSum: Int?
    public var message: String?
    public var deleted: Bool?
    public var attachment: CanvasFileDTO?
    public var attachments: [CanvasFileDTO]?
    public var replies: [CanvasDiscussionEntryDTO]?

    private enum CodingKeys: String, CodingKey {
        case id, message, deleted, attachment, attachments, replies
        case userID = "user_id"
        case parentID = "parent_id"
        case editorID = "editor_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case ratingCount = "rating_count"
        case ratingSum = "rating_sum"
    }
}

/// Wrapper returned by the `/view` endpoint.
public struct CanvasDiscussionViewDTO: Decodable, Sendable {
    public var view: [CanvasDiscussionEntryDTO]?
    public var participants: [CanvasUserStubDTO]?
    public var unreadEntries: [CanvasID]?
    public var newEntries: [CanvasID]?

    private enum CodingKeys: String, CodingKey {
        case view, participants
        case unreadEntries = "unread_entries"
        case newEntries = "new_entries"
    }
}

public struct CanvasDiscussionTopicDTO: Decodable, Sendable {
    public var id: CanvasID
    public var title: String?
    public var message: String?
    public var htmlURL: String?
    public var postedAt: Date?
    public var lastReplyAt: Date?
    public var delayedPostAt: Date?
    public var requireInitialPost: Bool?
    public var discussionType: String?           // "side_comment" | "threaded"
    public var discussionSubentryCount: Int?
    public var published: Bool?
    public var locked: Bool?
    public var lockedForUser: Bool?
    public var lockInfo: CanvasLockInfoDTO?
    public var lockExplanation: String?
    public var isAnnouncement: Bool?
    public var pinned: Bool?
    public var authorName: String?               // "user_name"
    public var author: CanvasUserStubDTO?
    public var attachments: [CanvasFileDTO]?
    public var permissions: CanvasCodableValue?
    public var todoDate: Date?
    public var groupTopicChildren: CanvasCodableValue?
    /// Only populated when this archiver folds the `/view` response in.
    public var view: [CanvasDiscussionEntryDTO]?
    /// Not documented for topics, but sent by some Canvas builds; absent is fine.
    public var updatedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id, title, message, published, locked, pinned, author, attachments, permissions, view
        case updatedAt = "updated_at"
        case htmlURL = "html_url"
        case postedAt = "posted_at"
        case lastReplyAt = "last_reply_at"
        case delayedPostAt = "delayed_post_at"
        case requireInitialPost = "require_initial_post"
        case discussionType = "discussion_type"
        case discussionSubentryCount = "discussion_subentry_count"
        case lockedForUser = "locked_for_user"
        case lockInfo = "lock_info"
        case lockExplanation = "lock_explanation"
        case isAnnouncement = "is_announcement"
        case authorName = "user_name"
        case todoDate = "todo_date"
        case groupTopicChildren = "group_topic_children"
    }
}

/// `GET /announcements` returns the discussion-topic shape with
/// `is_announcement == true`, so the DTO is identical.
public typealias CanvasAnnouncementDTO = CanvasDiscussionTopicDTO

// MARK: - Files & Folders

public struct CanvasFileDTO: Decodable, Sendable {
    public var id: CanvasID
    public var uuid: String?
    public var folderID: CanvasID?
    public var displayName: String?
    public var filename: String?
    public var contentType: String?              // wire key is "content-type"
    public var url: String?                      // download URL (verifier-signed)
    public var size: Int64?
    public var createdAt: Date?
    public var updatedAt: Date?
    public var modifiedAt: Date?
    public var locked: Bool?
    public var hidden: Bool?
    public var lockAt: Date?
    public var unlockAt: Date?
    public var lockedForUser: Bool?
    public var lockInfo: CanvasLockInfoDTO?
    public var lockExplanation: String?
    public var hiddenForUser: Bool?
    public var thumbnailURL: String?
    public var mimeClass: String?
    public var mediaEntryID: String?
    public var previewURL: String?

    private enum CodingKeys: String, CodingKey {
        case id, uuid, filename, url, size, locked, hidden
        case folderID = "folder_id"
        case displayName = "display_name"
        case contentType = "content-type"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case modifiedAt = "modified_at"
        case lockAt = "lock_at"
        case unlockAt = "unlock_at"
        case lockedForUser = "locked_for_user"
        case lockInfo = "lock_info"
        case lockExplanation = "lock_explanation"
        case hiddenForUser = "hidden_for_user"
        case thumbnailURL = "thumbnail_url"
        case mimeClass = "mime_class"
        case mediaEntryID = "media_entry_id"
        case previewURL = "preview_url"
    }
}

public struct CanvasFolderDTO: Decodable, Sendable {
    public var id: CanvasID
    public var name: String?
    public var fullName: String?                 // "course files/Unit 1/Slides"
    public var parentFolderID: CanvasID?
    public var contextID: CanvasID?
    public var contextType: String?
    public var position: Int?
    public var filesCount: Int?
    public var foldersCount: Int?
    public var createdAt: Date?
    public var updatedAt: Date?
    public var lockedForUser: Bool?
    public var locked: Bool?
    public var hidden: Bool?
    public var hiddenForUser: Bool?
    public var forSubmissions: Bool?
    public var filesURL: String?
    public var foldersURL: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, position, locked, hidden
        case fullName = "full_name"
        case parentFolderID = "parent_folder_id"
        case contextID = "context_id"
        case contextType = "context_type"
        case filesCount = "files_count"
        case foldersCount = "folders_count"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lockedForUser = "locked_for_user"
        case hiddenForUser = "hidden_for_user"
        case forSubmissions = "for_submissions"
        case filesURL = "files_url"
        case foldersURL = "folders_url"
    }
}

// MARK: - Namespace

/// Short-name namespace over the `Canvas*DTO` structs, so call sites can read
/// `CanvasDTO.Course` / `CanvasDTO.ModuleItem`. Every alias is
/// `Decodable & Sendable`.
/// `GET /api/v1/courses/:course_id/quizzes/:id` — a classic quiz.
public struct CanvasQuizDTO: Decodable, Sendable {
    public var id: CanvasID
    public var title: String?
    public var description: String?
    public var quizType: String?            // "assignment" | "practice_quiz" | "graded_survey" | "survey"
    public var questionCount: Int?
    public var pointsPossible: Double?
    public var timeLimit: Int?              // minutes
    public var allowedAttempts: Int?        // -1 = unlimited
    public var dueAt: Date?
    public var lockedForUser: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, title, description
        case quizType = "quiz_type"
        case questionCount = "question_count"
        case pointsPossible = "points_possible"
        case timeLimit = "time_limit"
        case allowedAttempts = "allowed_attempts"
        case dueAt = "due_at"
        case lockedForUser = "locked_for_user"
    }
}

/// `GET /api/v1/courses/:course_id/quizzes/:quiz_id/questions` — usually
/// refused (403) for students.
public struct CanvasQuizQuestionDTO: Decodable, Sendable {
    public var id: CanvasID
    public var questionName: String?
    public var questionText: String?
    public var questionType: String?
    public var pointsPossible: Double?
    public var answers: [Answer]?

    public struct Answer: Decodable, Sendable {
        public var text: String?
        public var html: String?
    }

    private enum CodingKeys: String, CodingKey {
        case id, answers
        case questionName = "question_name"
        case questionText = "question_text"
        case questionType = "question_type"
        case pointsPossible = "points_possible"
    }
}

/// `GET /api/v1/calendar_events?context_codes[]=course_:id&type=event&all_events=true`.
public struct CanvasCalendarEventDTO: Decodable, Sendable {
    public var id: CanvasID
    public var title: String?
    public var startAt: Date?
    public var endAt: Date?
    public var allDay: Bool?
    public var locationName: String?
    public var locationAddress: String?
    public var description: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, description
        case startAt = "start_at"
        case endAt = "end_at"
        case allDay = "all_day"
        case locationName = "location_name"
        case locationAddress = "location_address"
    }
}

/// `GET /api/v1/users/self/groups` — the student's own groups.
public struct CanvasGroupDTO: Decodable, Sendable {
    public var id: CanvasID
    public var name: String?
    public var courseID: CanvasID?

    private enum CodingKeys: String, CodingKey {
        case id, name
        case courseID = "course_id"
    }
}

/// `GET /api/v1/conversations/:id` — an Inbox conversation with its messages.
public struct CanvasConversationDTO: Decodable, Sendable {
    public var id: CanvasID
    public var subject: String?
    public var contextName: String?
    public var lastMessageAt: Date?
    public var participants: [Participant]?
    public var messages: [Message]?

    public struct Participant: Decodable, Sendable {
        public var id: CanvasID
        public var name: String?
    }

    public struct Message: Decodable, Sendable {
        public var id: CanvasID
        public var authorID: CanvasID?
        public var createdAt: Date?
        public var body: String?
        public var attachments: [CanvasFileDTO]?

        private enum CodingKeys: String, CodingKey {
            case id, body, attachments
            case authorID = "author_id"
            case createdAt = "created_at"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, subject, participants, messages
        case contextName = "context_name"
        case lastMessageAt = "last_message_at"
    }
}

public enum CanvasDTO {
    public typealias Course = CanvasCourseDTO
    public typealias Term = CanvasTermDTO
    public typealias Tab = CanvasTabDTO
    public typealias Module = CanvasModuleDTO
    public typealias ModuleItem = CanvasModuleItemDTO
    public typealias CompletionRequirement = CanvasCompletionRequirementDTO
    public typealias ContentDetails = CanvasContentDetailsDTO
    public typealias Page = CanvasPageDTO
    public typealias Assignment = CanvasAssignmentDTO
    public typealias AssignmentDate = CanvasAssignmentDateDTO
    public typealias AssignmentGroup = CanvasAssignmentGroupDTO
    public typealias RubricCriterion = CanvasRubricCriterionDTO
    public typealias RubricRating = CanvasRubricRatingDTO
    public typealias RubricSettings = CanvasRubricSettingsDTO
    public typealias Submission = CanvasSubmissionDTO
    public typealias SubmissionComment = CanvasSubmissionCommentDTO
    public typealias DiscussionTopic = CanvasDiscussionTopicDTO
    public typealias DiscussionEntry = CanvasDiscussionEntryDTO
    public typealias DiscussionView = CanvasDiscussionViewDTO
    public typealias Announcement = CanvasAnnouncementDTO
    public typealias File = CanvasFileDTO
    public typealias Folder = CanvasFolderDTO
    public typealias LockInfo = CanvasLockInfoDTO
    public typealias Availability = CanvasAvailabilityDTO
    public typealias UserStub = CanvasUserStubDTO
    public typealias CodableValue = CanvasCodableValue
    public typealias ID = CanvasID
    public typealias Quiz = CanvasQuizDTO
    public typealias CalendarEvent = CanvasCalendarEventDTO
    public typealias Group = CanvasGroupDTO
    public typealias Conversation = CanvasConversationDTO
    public typealias QuizQuestion = CanvasQuizQuestionDTO
}
