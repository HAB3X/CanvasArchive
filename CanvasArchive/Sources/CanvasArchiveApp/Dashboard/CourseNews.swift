//
//  CourseNews.swift
//  CanvasArchiveApp
//
//  "3 new" on a course card: pages, assignments, announcements, discussions
//  and modules a sync added or changed since the course was last opened.
//  A sync marks such records `.updated` and stamps `lastFetchedAt`; opening
//  the course stores the time it was looked at.
//

import Foundation
import CanvasArchiveCore

enum CourseNews {

    static func lastViewedKey(_ canvasID: Int) -> String { "course.lastViewedAt.\(canvasID)" }

    static func lastViewed(_ canvasID: Int, defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: lastViewedKey(canvasID)) as? Date
    }

    static func markViewed(_ canvasID: Int, at date: Date = .now, defaults: UserDefaults = .standard) {
        defaults.set(date, forKey: lastViewedKey(canvasID))
    }

    /// How many of these sync records are news: added or changed by a sync
    /// after `since`. With no `since` (never opened in this app) nothing is
    /// news, so a first archive isn't one big badge.
    static func count(_ metas: [SyncMeta], since: Date?) -> Int {
        guard let since else { return 0 }
        return metas.filter { $0.state == .updated && ($0.lastFetchedAt ?? .distantPast) > since }.count
    }

    static func count(in course: Course, defaults: UserDefaults = .standard) -> Int {
        let metas = course.pages.map(\.syncMeta) + course.assignments.map(\.syncMeta)
            + course.announcements.map(\.syncMeta) + course.discussions.map(\.syncMeta)
            + course.modules.map(\.syncMeta)
        return count(metas, since: lastViewed(course.canvasID, defaults: defaults))
    }
}
