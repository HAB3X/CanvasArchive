import Testing
import Foundation
import CanvasArchiveCore
@testable import CanvasArchiveApp

@Suite("New-content badges")
struct CourseNewsTests {

    @Test("Counts what a sync added or changed after the course was last opened")
    func counts() {
        let opened = Date(timeIntervalSince1970: 1_800_000_000)
        let metas = [
            SyncMeta(state: .updated, lastFetchedAt: opened.addingTimeInterval(60)),    // new since
            SyncMeta(state: .updated, lastFetchedAt: opened.addingTimeInterval(-60)),   // seen already
            SyncMeta(state: .fresh, lastFetchedAt: opened.addingTimeInterval(60)),      // unchanged
            SyncMeta(state: .failed, lastFetchedAt: opened.addingTimeInterval(60)),
            SyncMeta(state: .updated, lastFetchedAt: nil),
        ]
        #expect(CourseNews.count(metas, since: opened) == 1)
        #expect(CourseNews.count(metas, since: nil) == 0)   // never opened: no badge
    }

    @Test("Opening a course stores when")
    func markViewed() throws {
        let defaults = try #require(UserDefaults(suiteName: "CourseNewsTests-\(UUID().uuidString)"))
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CourseNews.lastViewed(42, defaults: defaults) == nil)
        CourseNews.markViewed(42, at: when, defaults: defaults)
        #expect(CourseNews.lastViewed(42, defaults: defaults) == when)
    }
}
