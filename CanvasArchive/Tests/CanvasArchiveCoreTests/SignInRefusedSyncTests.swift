import Testing
import Foundation
import SwiftData
@testable import CanvasArchiveCore

/// A Canvas that refuses every request, as when a browser-session sign-in has
/// expired (Griffith, 2026-10-29).
private struct RefusingCanvasAPI: CanvasAPIProviding {
    var environment: CanvasEnvironment {
        CanvasEnvironment(baseURL: URL(string: "https://lms.example.edu")!, keychainAccount: "test")
    }
    var rateLimit: RateLimitSnapshot { get async { RateLimitSnapshot() } }
    func page<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> CanvasPage<T> {
        throw CanvasAPIError.notAuthenticated
    }
    func all<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> [T] {
        throw CanvasAPIError.notAuthenticated
    }
    func data(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        throw CanvasAPIError.notAuthenticated
    }
    func downloadFile(canvasFileID: Int, downloadURL: URL, into destination: URL, expectedETag: String?,
                      progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        throw CanvasAPIError.notAuthenticated
    }
}

@Suite("Sync with a refused sign-in")
struct SignInRefusedSyncTests {

    @Test("An expired sign-in changes nothing: names kept, no folders, a clear error")
    func refusedSignInLeavesArchiveAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("refused-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = ArchiveLayout(root: root)
        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)

        let seed = ModelContext(container)
        let archive = Archive(title: "UNI", canvasBaseURL: "https://lms.example.edu", accountLabel: "UNI")
        seed.insert(archive)
        let course = Course(canvasID: 21717, name: "Business Decision-Making", courseCode: "1008GBS")
        course.archive = archive
        seed.insert(course)
        try seed.save()

        let api = RefusingCanvasAPI()
        let engine = IncrementalSyncEngine(api: api, pipeline: AssetPipeline(api: api, layout: layout),
                                           layout: layout, index: try await FTS5Index(inMemory: true),
                                           container: container, media: .default)
        // Caught at planning, before any run is offered…
        do {
            _ = try await engine.plan(courseCanvasIDs: [21717])
            Issue.record("planning should have reported the expired sign-in")
        } catch let error as SyncError {
            guard case .signInExpired = error else { Issue.record("expected .signInExpired, got \(error)"); return }
        }
        // …and a run of a plan made while signed in still changes nothing.
        let stalePlan = SyncPlanSummary(plans: [CoursePlan(courseCanvasID: 21717, courseName: "Business Decision-Making",
                                                           items: [], newAssetCount: 0, updatedAssetCount: 0,
                                                           orphanCount: 0)],
                                        totalDownloadsEstimate: 0)
        do {
            _ = try await engine.run(plan: stalePlan, cancellation: SyncCancellationToken())
            Issue.record("the run should have reported the expired sign-in")
        } catch let error as SyncError {
            guard case .signInExpired = error else { Issue.record("expected .signInExpired, got \(error)"); return }
        }

        let check = ModelContext(container)
        let courses = try check.fetch(FetchDescriptor<Course>())
        #expect(courses.map(\.name) == ["Business Decision-Making"])
        #expect(courses.map(\.courseCode) == ["1008GBS"])
        let made = (try? FileManager.default.contentsOfDirectory(atPath: layout.coursesRoot.path)) ?? []
        #expect(made.isEmpty)
    }
}
