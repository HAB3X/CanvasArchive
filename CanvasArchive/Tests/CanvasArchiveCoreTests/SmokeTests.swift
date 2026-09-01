import Testing
import Foundation
@testable import CanvasArchiveCore

// Baseline sanity checks. Subsystem-specific suites (LinkHeaderParser,
// FilenameSanitizer, ContentHasher, FTS5Index, CanvasReferenceResolver) are
// added alongside each subsystem.

@Suite("CanvasArchiveCore smoke")
struct SmokeTests {

    @Test("MediaPreferences round-trips through JSON")
    func mediaPrefsCodable() throws {
        var prefs = MediaPreferences.default
        prefs.youtube = .downloadAndLocalize
        prefs.maxVideoHeight = 1080
        let data = try JSONEncoder().encode(prefs)
        let back = try JSONDecoder().decode(MediaPreferences.self, from: data)
        #expect(back.youtube == .downloadAndLocalize)
        #expect(back.maxVideoHeight == 1080)
    }

    @Test("SyncMeta defaults to pending, revision 0")
    func syncMetaDefaults() {
        let m = SyncMeta()
        #expect(m.state == .pending)
        #expect(m.revision == 0)
        #expect(m.contentHash == nil)
    }

    @Test("CanvasRequest.courses appends syllabus_body include")
    func coursesIncludesSyllabus() {
        let req = CanvasRequest.courses()
        #expect(req.query.contains { $0.name == "include[]" && $0.value == "syllabus_body" })
        #expect(req.path == "courses")
    }

    @Test("CanvasEnvironment builds the /api/v1 root")
    func apiRoot() throws {
        let env = CanvasEnvironment(
            baseURL: try #require(URL(string: "https://canvas.school.edu")),
            keychainAccount: "test"
        )
        #expect(env.apiRoot.absoluteString == "https://canvas.school.edu/api/v1")
    }
}
