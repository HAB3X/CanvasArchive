//
//  CanvasDTO+SyncBridge.swift
//  CanvasArchiveCore
//
//  The Canvas API engine and the sync engine were built in parallel against a
//  frozen protocol seam, so their DTO field names drifted (casing: `contentID`
//  vs `contentId`; and a few fields the projection wants that the wire payload
//  never carries). This file bridges the gap on the sync side so the canonical
//  `CanvasDTOs.swift` stays a faithful mirror of the Canvas JSON.
//
//  Everything here is a computed alias — no stored state, no decoding change.
//

import Foundation

// MARK: - `updated_at` that Canvas does not emit
//
// `/courses`, `/modules`, and `/modules/:id/items` responses have no
// `updated_at`. The projection still asks for `.updatedAt`; returning `nil`
// makes change-detection fall through to the field-derived `contentHash`, which
// is the real signal for these three resources anyway.

extension CanvasCourseDTO      { var updatedAt: Date? { nil } }
extension CanvasModuleDTO      { var updatedAt: Date? { nil } }
extension CanvasModuleItemDTO  { var updatedAt: Date? { nil } }

// `CanvasAssignmentDTO` / `CanvasDiscussionTopicDTO` DO have `updated_at` on the
// wire, but the canonical structs did not decode it. Rather than change their
// `CodingKeys`, expose `nil` here and let the `contentHash` carry change
// detection — a redecode pass can promote these to real fields later.
extension CanvasAssignmentDTO      { var updatedAt: Date? { nil } }
extension CanvasDiscussionTopicDTO { var updatedAt: Date? { nil } }

// MARK: - Casing / name aliases

extension CanvasModuleItemDTO {
    var contentId: Int?    { contentID?.int }
    var pageUrl: String?   { pageURL }
    var externalUrl: String? { externalURL }
}

extension CanvasPageDTO {
    var pageId: Int?       { pageID?.int }
    /// Pages carry `lock_info`, not a bare `unlock_at`.
    var unlockAt: Date?    { nil }
}

extension CanvasAssignmentDTO {
    var htmlUrl: String?   { htmlURL }
}

extension CanvasDiscussionTopicDTO {
    /// Topics/announcements gate on `delayed_post_at`, not `unlock_at`.
    var unlockAt: Date?    { delayedPostAt }
    var lockAt: Date?      { nil }
    var userName: String?  { authorName }   // decoded from the wire key "user_name"
}

extension CanvasFolderDTO {
    var parentFolderId: Int? { parentFolderID?.int }
}

extension CanvasFileDTO {
    var folderId: Int?     { folderID?.int }
    /// Canvas exposes `uuid`, not an MD5 digest; it is still a stable
    /// per-revision identity for hashing.
    var md5: String?       { uuid }
}

extension CanvasTabDTO {
    var fullUrl: String?   { fullURL }
}

// MARK: - Scalar extraction from unschema'd blobs (rubric_assessment entries)

extension CanvasCodableValue {
    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i):    return Double(i)
        case .string(let s): return Double(s)
        default:             return nil
        }
    }
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}
