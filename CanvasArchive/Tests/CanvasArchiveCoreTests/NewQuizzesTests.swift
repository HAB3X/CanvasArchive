import Testing
import Foundation
@testable import CanvasArchiveCore

/// Answers from a closure; a 401 that says "unauthenticated" is what Canvas
/// sends for a sign-out, which the New Quizzes call must not count as one.
private struct QuizCanvas: CanvasAPIProviding {
    let respond: @Sendable (URL) -> (Int, String)
    var environment: CanvasEnvironment {
        CanvasEnvironment(baseURL: URL(string: "https://lms.example.edu")!, keychainAccount: "test")
    }
    var rateLimit: RateLimitSnapshot { get async { RateLimitSnapshot(observedAt: Date()) } }
    func page<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> CanvasPage<T> {
        throw CanvasAPIError.transport(underlying: "unused")
    }
    func all<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> [T] {
        throw CanvasAPIError.transport(underlying: "unused")
    }
    func data(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.absoluteURL ?? URL(string: "https://lms.example.edu/api/v1/\(request.path)")!
        let (status, body) = respond(url)
        if status == 401 { throw CanvasAPIError.notAuthenticated }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    func downloadFile(canvasFileID: Int, downloadURL: URL, into destination: URL, expectedETag: String?,
                      progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        throw CanvasAPIError.transport(underlying: "unused")
    }
}

@Suite("New Quizzes")
struct NewQuizzesTests {
    @Test("Instructions come from the New Quizzes service when it shares them")
    func instructions() async {
        let api = QuizCanvas { url in
            url.path == "/api/quiz/v1/courses/7/quizzes/61"
                ? (200, #"{"id":"61","instructions":"<p>Open book.</p>"}"#) : (404, "{}")
        }
        #expect(await NewQuizzes.instructions(api: api, courseID: 7, assignmentID: 61) == "<p>Open book.</p>")
        #expect(await NewQuizzes.instructions(api: api, courseID: 7, assignmentID: 62) == nil)
        let note = NewQuizzes.noteHTML(instructions: "<p>Open book.</p>")
        #expect(note.contains("Canvas New Quiz.") && note.contains("Quiz instructions"))
        #expect(!NewQuizzes.noteHTML(instructions: nil).contains("Quiz instructions"))
    }

    @Test("A refusal from the quiz service doesn't stop the sync as a sign-out")
    func refusalIsNotSignOut() async {
        let watched = SignInWatchingAPI(QuizCanvas { _ in (401, "") })
        #expect(await NewQuizzes.instructions(api: watched, courseID: 7, assignmentID: 61) == nil)
        #expect(!watched.signedOut)
        _ = try? await watched.data(for: CanvasRequest(path: "courses/7"))
        #expect(watched.signedOut)    // an ordinary request still notices a real sign-out
    }
}
