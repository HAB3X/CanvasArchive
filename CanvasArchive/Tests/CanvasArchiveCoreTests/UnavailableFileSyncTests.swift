import Testing
import Foundation
import SwiftData
@testable import CanvasArchiveCore

/// One course whose syllabus links a file the teacher restricted (403) and one
/// they deleted (404), as in Griffith's Corporate Finance (2026-10-29). Every
/// other route answers an empty list or 404.
private struct LockedFilesCanvasAPI: CanvasAPIProviding {
    var environment: CanvasEnvironment {
        CanvasEnvironment(baseURL: URL(string: "https://lms.example.edu")!, keychainAccount: "test")
    }
    var rateLimit: RateLimitSnapshot { get async { RateLimitSnapshot() } }

    static let course = #"""
    {"id":7,"name":"Corporate Finance","course_code":"2201AFE",
     "syllabus_body":"<p><a href=\"/courses/7/files/101\">Notes</a> <a href=\"/courses/7/files/102\">Old</a></p>"}
    """#

    private func body(for path: String) -> (Int, String) {
        switch path {
        case "courses", "users/self/courses": return (200, "[\(Self.course)]")
        case "courses/7": return (200, Self.course)
        case "files/101":
            return (403, #"{"status":"unauthorized","errors":[{"message":"user not authorised to perform that action"}]}"#)
        case "files/102":
            return (404, #"{"errors":[{"message":"The specified resource does not exist."}]}"#)
        default: return (200, "[]")
        }
    }

    private func respond(_ request: CanvasRequest) throws -> Data {
        let (status, text) = body(for: request.path)
        guard status == 200 else {
            throw CanvasAPIError.http(status: status, url: URL(string: "https://lms.example.edu/api/v1/\(request.path)")!,
                                      body: text)
        }
        return Data(text.utf8)
    }

    func page<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> CanvasPage<T> {
        CanvasPage(items: try await all(request, as: type), nextURL: nil, lastURL: nil,
                   currentURL: URL(string: "https://lms.example.edu/api/v1/\(request.path)")!)
    }
    func all<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> [T] {
        try JSONDecoder().decode([T].self, from: respond(request))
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

@Suite("Linked files Canvas won't give")
struct UnavailableFileSyncTests {

    @Test("A restricted or deleted linked file is unavailable, not a sync failure")
    func refusedFilesAreUnavailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("unavailable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = ArchiveLayout(root: root)
        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)
        let seed = ModelContext(container)
        seed.insert(Archive(title: "UNI", canvasBaseURL: "https://lms.example.edu", accountLabel: "UNI"))
        try seed.save()

        let api = LockedFilesCanvasAPI()
        let engine = IncrementalSyncEngine(api: api, pipeline: AssetPipeline(api: api, layout: layout),
                                           layout: layout, index: try await FTS5Index(inMemory: true),
                                           container: container, media: .default)
        let plan = try await engine.plan(courseCanvasIDs: [7])
        let summary = try await engine.run(plan: plan, cancellation: SyncCancellationToken())

        #expect(summary.failures.isEmpty, "\(summary.failures)")
        #expect(summary.unavailable.map(\.canvasKey).sorted() == ["101", "102"])
        #expect(summary.unavailable.first { $0.canvasKey == "101" }?.message.contains("doesn't let you open") == true)
        #expect(summary.unavailable.first { $0.canvasKey == "102" }?.message.contains("no longer exists") == true)
    }
}
