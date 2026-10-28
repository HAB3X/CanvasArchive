import Foundation

/// Live progress for one course during a sync: items localized so far and the
/// bytes of lecture videos saved this run (they download while pages are
/// localized, long before the asset batch, so without this the window showed
/// "0 KB" and a frozen bar for most of a video-heavy course).
actor CourseProgress {
    private let courseDir: URL
    private let startedAt = Date()
    private let total: Int
    private var completed = 0
    private(set) var bytes: Int64 = 0
    private var counted = Set<String>()

    init(courseDir: URL, total: Int) {
        self.courseDir = courseDir
        self.total = total
    }

    func itemDone() -> (completed: Int, total: Int, bytes: Int64) {
        completed = min(total, completed + 1)
        return (completed, total, bytes)
    }

    /// Adds a course-relative video's size once, if this run wrote it (a video
    /// reused from an earlier sync, or not on disk yet, adds nothing).
    func countVideo(_ relativePath: String) {
        guard counted.insert(relativePath).inserted else { return }
        let values = try? courseDir.appendingPathComponent(relativePath)
            .resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let size = values?.fileSize, let modified = values?.contentModificationDate,
              modified >= startedAt else { return }
        bytes += Int64(size)
    }
}
