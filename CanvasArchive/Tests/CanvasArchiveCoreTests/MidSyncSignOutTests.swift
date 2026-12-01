import Testing
import Foundation
import SwiftData
@testable import CanvasArchiveCore

/// One course with a page and an assignment. After `refuseAfter` requests it
/// answers every request as an expired sign-in, as a browser session does when
/// it runs out partway through a sync.
private final class ExpiringCanvasAPI: CanvasAPIProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    private var refuseAfter: Int?

    func expire(after count: Int?) {
        lock.withLock { requests = 0; refuseAfter = count }
    }

    var requestCount: Int { lock.withLock { requests } }

    var environment: CanvasEnvironment {
        CanvasEnvironment(baseURL: URL(string: "https://lms.example.edu")!, keychainAccount: "test")
    }
    var rateLimit: RateLimitSnapshot { get async { RateLimitSnapshot() } }

    private static let course = #"{"id":7,"name":"Corporate Finance","course_code":"2201AFE"}"#

    private func body(for path: String) -> String {
        switch path {
        case "courses", "users/self/courses": return "[\(Self.course)]"
        case "courses/7": return Self.course
        case "courses/7/pages":
            return #"[{"url":"intro","page_id":1,"title":"Intro","updated_at":"2026-08-01T00:00:00Z"}]"#
        case "courses/7/pages/intro":
            return #"{"url":"intro","page_id":1,"title":"Intro","body":"<p>Welcome</p>","updated_at":"2026-08-01T00:00:00Z"}"#
        case "conversations":
            return #"[{"id":500,"subject":"Extension request","workflow_state":"read"}]"#
        case "conversations/500":
            return #"{"id":500,"subject":"Extension request","workflow_state":"read","messages":[{"id":1,"body":"Can I have two more days?","created_at":"2026-08-04T02:00:00Z","author_id":1}],"participants":[{"id":1,"name":"Me"}]}"#
        case "courses/7/assignments":
            return #"[{"id":50,"name":"Essay","description":"<p>Write it</p>","updated_at":"2026-08-01T00:00:00Z"}]"#
        default: return "[]"
        }
    }

    private func respond(_ request: CanvasRequest) throws -> Data {
        let refused = lock.withLock { () -> Bool in
            requests += 1
            return refuseAfter.map { requests > $0 } ?? false
        }
        if refused { throw CanvasAPIError.notAuthenticated }
        return Data(body(for: request.path).utf8)
    }

    func page<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> CanvasPage<T> {
        CanvasPage(items: try await all(request, as: type), nextURL: nil, lastURL: nil,
                   currentURL: URL(string: "https://lms.example.edu/api/v1/\(request.path)")!)
    }
    func all<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> [T] {
        try CanvasJSON.decoder().decode([T].self, from: respond(request))
    }
    func data(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        let data = try respond(request)
        return (data, HTTPURLResponse(url: URL(string: "https://lms.example.edu/api/v1/\(request.path)")!,
                                      statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    func downloadFile(canvasFileID: Int, downloadURL: URL, into destination: URL, expectedETag: String?,
                      progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        throw CanvasAPIError.http(status: 404, url: downloadURL, body: nil)
    }
}

@Suite("A sign-in that expires partway through a sync")
struct MidSyncSignOutTests {

    /// Requests one plan + sync of this course makes; measured, so the test
    /// signs out at every point of a real sync and never after its end.
    private static let requestsPerSync = 28

    @Test("Nothing saved earlier is marked as removed from Canvas",
          arguments: Array(1..<requestsPerSync))
    func expiryMarksNothingRemoved(refuseAfter: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("midsync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = ArchiveLayout(root: root)
        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)
        let seed = ModelContext(container)
        seed.insert(Archive(title: "UNI", canvasBaseURL: "https://lms.example.edu", accountLabel: "UNI"))
        try seed.save()

        let api = ExpiringCanvasAPI()
        let engine = IncrementalSyncEngine(api: api, pipeline: AssetPipeline(api: api, layout: layout),
                                           layout: layout, index: try await FTS5Index(inMemory: true),
                                           container: container, media: .default)
        _ = try await engine.run(plan: try await engine.plan(courseCanvasIDs: [7]),
                                 cancellation: SyncCancellationToken())

        func states() throws -> [String] {
            let context = ModelContext(container)
            let pages = try context.fetch(FetchDescriptor<Page>()).map { "page \($0.urlSlug): \($0.syncMeta.state)" }
            let assignments = try context.fetch(FetchDescriptor<Assignment>()).map { "assignment: \($0.syncMeta.state)" }
            return (pages + assignments).sorted()
        }
        let inboxBefore = (try? String(contentsOf: root.appendingPathComponent("inbox/index.html"), encoding: .utf8)) ?? ""
        #expect(inboxBefore.contains("Extension request"), "the first sync should save the inbox")
        let before = try states()
        #expect(before.count == 2, "\(before)")
        #expect(!before.contains { $0.hasSuffix("orphaned") }, "\(before)")

        api.expire(after: nil)
        _ = try await engine.run(plan: try await engine.plan(courseCanvasIDs: [7]),
                                 cancellation: SyncCancellationToken())
        #expect(api.requestCount == Self.requestsPerSync, "update requestsPerSync to \(api.requestCount)")

        api.expire(after: refuseAfter)
        do {
            _ = try await engine.run(plan: try await engine.plan(courseCanvasIDs: [7]),
                                     cancellation: SyncCancellationToken())
            Issue.record("a sync whose sign-in expired should stop with .signInExpired")
        } catch let error as SyncError {
            guard case .signInExpired = error else { Issue.record("expected .signInExpired, got \(error)"); return }
        }
        let inboxPage = root.appendingPathComponent("inbox/index.html")
        let inboxAfter = (try? String(contentsOf: inboxPage, encoding: .utf8)) ?? ""
        #expect(inboxAfter.contains("Extension request"), "the saved inbox was replaced")
        let after = try states()
        #expect(after.count == 2 && !after.contains { $0.hasSuffix("orphaned") }, "\(after)")
    }
}

@Suite("Telling a signed-out 401 from a hidden-area 401")
struct SignedOutBodyTests {
    @Test("Only Canvas's signed-out answers count as signed out")
    func classify() {
        func says(_ text: String) -> Bool { CanvasAPIError.saysSignedOut(Data(text.utf8)) }
        #expect(says(#"{"status":"unauthenticated","errors":[{"message":"user authorization required"}]}"#))
        #expect(says(#"{"errors":[{"message":"Invalid access token."}]}"#))
        #expect(says(#"{"errors":[{"message":"Expired access token."}]}"#))
        #expect(!says(#"{"status":"unauthorized","errors":[{"message":"user not authorized to perform that action"}]}"#))
        #expect(!says(""))
    }
}
