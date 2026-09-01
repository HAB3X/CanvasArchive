//
//  ResumeStore.swift
//  CanvasArchiveApp
//
//  Remembers the last module item the reader opened, per course, so
//  `CourseHomeView` can offer a one-tap "Continue" jump back in. Kept in
//  `UserDefaults` (observed on the reading side by `@AppStorage`) rather than
//  SwiftData: it is a lightweight, per-device UI convenience, not archive data,
//  and must not touch the synced model schema.
//

import Foundation
import CanvasArchiveCore

enum ResumeStore {
    /// `@AppStorage` key holding the last-opened item for a course. The value is
    /// `"<itemCanvasID>\u{1}<title>"` — the id drives re-navigation, the title
    /// labels the button without a second model lookup.
    static func key(courseCanvasID: Int) -> String { "resume.\(courseCanvasID)" }

    private static let separator = "\u{1}"

    static func record(courseCanvasID: Int, itemCanvasID: Int, title: String) {
        let value = "\(itemCanvasID)\(separator)\(title)"
        UserDefaults.standard.set(value, forKey: key(courseCanvasID: courseCanvasID))
    }

    static func decode(_ raw: String) -> (itemCanvasID: Int, title: String)? {
        guard !raw.isEmpty else { return nil }
        let parts = raw.components(separatedBy: separator)
        guard parts.count == 2, let id = Int(parts[0]), !parts[1].isEmpty else { return nil }
        return (id, parts[1])
    }

    static func read(courseCanvasID: Int) -> (itemCanvasID: Int, title: String)? {
        guard let raw = UserDefaults.standard.string(forKey: key(courseCanvasID: courseCanvasID))
        else { return nil }
        return decode(raw)
    }

    /// Resolve the persisted token back to a live `ModuleItem` in the given
    /// course, or `nil` if it is no longer in the archive.
    static func resumeItem(in course: Course) -> ModuleItem? {
        guard let record = read(courseCanvasID: course.canvasID) else { return nil }
        return course.modules
            .flatMap { $0.items }
            .first { $0.canvasID == record.itemCanvasID && $0.kind != .subHeader }
    }
}
