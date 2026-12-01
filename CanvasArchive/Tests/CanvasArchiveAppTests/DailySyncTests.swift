import Testing
import Foundation
@testable import CanvasArchiveApp

@Suite("Daily sync")
struct DailySyncTests {

    @Test("The launchd job runs this app with --daily-sync at the chosen time")
    func jobDescription() throws {
        let data = try DailySyncJob.plist(executable: "/Applications/CanvasArchive.app/Contents/MacOS/CanvasArchiveApp",
                                          hour: 7, minute: 30)
        let job = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(job["Label"] as? String == "app.canvasarchive.daily-sync")
        #expect(job["ProgramArguments"] as? [String]
                == ["/Applications/CanvasArchive.app/Contents/MacOS/CanvasArchiveApp", "--daily-sync"])
        let when = try #require(job["StartCalendarInterval"] as? [String: Int])
        #expect(when == ["Hour": 7, "Minute": 30])
    }

    @Test("One sync a day, even when the job runs a little early")
    func oncePerDay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(DailySyncSchedule.isDue(lastRun: nil, now: now))
        #expect(!DailySyncSchedule.isDue(lastRun: now.addingTimeInterval(-3600), now: now))
        #expect(DailySyncSchedule.isDue(lastRun: now.addingTimeInterval(-(24 * 3600 - 300)), now: now))
    }

    @MainActor
    @Test("The notification says what a sync brought, and nothing when nothing changed")
    func notificationText() {
        func run(new: Int, updated: Int, failed: Int) -> SyncRunResult {
            SyncRunResult(startedAt: .now, finishedAt: .now, itemsDiscovered: new, itemsUpdated: updated,
                          bytesDownloaded: 0, requestCount: 0, failureCount: failed, wasCancelled: false)
        }
        #expect(SyncNotifier.summary(of: run(new: 3, updated: 2, failed: 0)) == "3 new items, 2 updated")
        #expect(SyncNotifier.summary(of: run(new: 1, updated: 0, failed: 1)) == "1 new item, 1 couldn't be saved")
        #expect(SyncNotifier.summary(of: run(new: 0, updated: 0, failed: 0)) == nil)
    }
}
