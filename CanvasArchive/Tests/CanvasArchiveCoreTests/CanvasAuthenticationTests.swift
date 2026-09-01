import Testing
import Foundation
@testable import CanvasArchiveCore

// =============================================================================
// CanvasAuthenticationTests.swift
//
// Verifies the pluggable auth seam (CanvasAuthentication.swift,
// CanvasAPIService.swift) without touching a real Canvas instance:
//   * BearerTokenAuthenticator / SessionCookieAuthenticator header formatting
//   * CanvasCourseDTO decoding off a stubbed /api/v1/courses payload
//   * 401/403 -> CanvasAPIServiceError.unauthorized + credential invalidation
//
// Uses Swift Testing (`import Testing`), matching SmokeTests.swift and the
// rest of this target, rather than XCTest.
//
// `@Suite(.serialized)`: every test in this file shares `MockURLProtocol`'s
// static handler slot. Serializing keeps that mutable global single-writer
// without needing a lock per test.
// =============================================================================

@Suite("Canvas authentication", .serialized)
struct CanvasAuthenticationTests {

    // MARK: - Header formatting (no network)

    @Test("BearerTokenAuthenticator sets Authorization: Bearer <token>")
    func bearerHeader() async throws {
        let store = InMemoryCredentialStore(seed: ["acct-1": "secret-pat-123"])
        let auth = BearerTokenAuthenticator(store: store, account: "acct-1")

        let authorized = try await auth.authorize(URLRequest(url: coursesURL))

        #expect(authorized.value(forHTTPHeaderField: "Authorization") == "Bearer secret-pat-123")
    }

    @Test("SessionCookieAuthenticator formats a multi-part Cookie header and X-CSRF-Token")
    func cookieHeaderFromFixedSession() async throws {
        let session = SessionCookieAuthenticator.Session(
            cookies: ["canvas_session": "abc123", "_csrf_token": "csrf-raw-value"],
            csrfToken: "csrf-raw-value"
        )
        let auth = SessionCookieAuthenticator(session: session)

        let authorized = try await auth.authorize(URLRequest(url: coursesURL))

        // Sorted by key so the header is deterministic/testable.
        #expect(authorized.value(forHTTPHeaderField: "Cookie") == "_csrf_token=csrf-raw-value; canvas_session=abc123")
        #expect(authorized.value(forHTTPHeaderField: "X-CSRF-Token") == "csrf-raw-value")
    }

    @Test("SessionCookieAuthenticator reads a JSON-encoded session out of a CredentialStore")
    func cookieHeaderFromStore() async throws {
        let session = SessionCookieAuthenticator.Session(cookies: ["canvas_session": "xyz"], csrfToken: "tok")
        let encoded = try JSONEncoder().encode(session)
        let store = InMemoryCredentialStore(seed: ["acct-2": String(decoding: encoded, as: UTF8.self)])
        let auth = SessionCookieAuthenticator(store: store, account: "acct-2")

        let authorized = try await auth.authorize(URLRequest(url: coursesURL))

        #expect(authorized.value(forHTTPHeaderField: "Cookie") == "canvas_session=xyz")
        #expect(authorized.value(forHTTPHeaderField: "X-CSRF-Token") == "tok")
    }

    @Test("A credential-less store surfaces credentialUnavailable, not a crash")
    func missingCredentialThrows() async throws {
        let auth = BearerTokenAuthenticator(store: InMemoryCredentialStore(), account: "nobody")
        await #expect {
            _ = try await auth.authorize(URLRequest(url: coursesURL))
        } throws: { error in
            (error as? CanvasAuthenticationError) == .credentialUnavailable
        }
    }

    // MARK: - CanvasAPIService against a stubbed /courses response

    @Test("CanvasAPIService.fetchCourses decodes a Canvas /courses payload and sends the Bearer header")
    func decodesCoursesOverMockTransport() async throws {
        let capturedRequest = Box<URLRequest?>(nil)
        MockURLProtocol.handler = { request in
            capturedRequest.value = request
            return Self.jsonResponse(for: request, body: Self.coursesPayload)
        }
        defer { MockURLProtocol.handler = nil }

        let store = InMemoryCredentialStore(seed: ["acct-3": "pat-token"])
        let service = CanvasAPIService(environment: Self.environment(account: "acct-3"),
                                       authenticator: BearerTokenAuthenticator(store: store, account: "acct-3"),
                                       session: Self.mockSession())

        let courses = try await service.fetchCourses()

        #expect(courses.map(\.id.int) == [101, 202])
        #expect(courses.first?.name == "Intro to Swift")
        #expect(courses.first?.courseCode == "CS101")
        #expect(capturedRequest.value?.value(forHTTPHeaderField: "Authorization") == "Bearer pat-token")
        #expect(capturedRequest.value?.url?.path == "/api/v1/courses")
    }

    @Test("CanvasAPIService.fetchCourses works with a cookie-authenticated session too")
    func decodesCoursesWithCookieAuth() async throws {
        let capturedRequest = Box<URLRequest?>(nil)
        MockURLProtocol.handler = { request in
            capturedRequest.value = request
            return Self.jsonResponse(for: request, body: Self.coursesPayload)
        }
        defer { MockURLProtocol.handler = nil }

        let session = SessionCookieAuthenticator.Session(cookies: ["canvas_session": "s3ss"], csrfToken: "csrf9")
        let service = CanvasAPIService(environment: Self.environment(account: "acct-4"),
                                       authenticator: SessionCookieAuthenticator(session: session),
                                       session: Self.mockSession())

        let courses = try await service.fetchCourses()

        #expect(courses.count == 2)
        #expect(capturedRequest.value?.value(forHTTPHeaderField: "Cookie") == "canvas_session=s3ss")
        #expect(capturedRequest.value?.value(forHTTPHeaderField: "X-CSRF-Token") == "csrf9")
    }

    // MARK: - 401 / 403 handling

    @Test("A 401 response surfaces as .unauthorized and invalidates the cached credential")
    func unauthorizedResponseInvalidatesCache() async throws {
        MockURLProtocol.handler = { request in
            Self.emptyResponse(for: request, status: 401)
        }
        defer { MockURLProtocol.handler = nil }

        let store = CountingCredentialStore(value: "stale-token")
        let service = CanvasAPIService(environment: Self.environment(account: "acct-5"),
                                       authenticator: BearerTokenAuthenticator(store: store, account: "acct-5"),
                                       session: Self.mockSession())

        await expectUnauthorized(status: 401) { _ = try await service.fetchCourses() }
        #expect(store.readCount == 1)

        // The 401 must have cleared the authenticator's cache: the *next* call
        // re-reads the store instead of replaying the same (bad) token.
        await expectUnauthorized(status: 401) { _ = try await service.fetchCourses() }
        #expect(store.readCount == 2)
    }

    @Test("A 403 response also surfaces as .unauthorized")
    func forbiddenResponseSurfacesAsUnauthorized() async throws {
        MockURLProtocol.handler = { request in
            Self.emptyResponse(for: request, status: 403)
        }
        defer { MockURLProtocol.handler = nil }

        let store = InMemoryCredentialStore(seed: ["acct-6": "some-token"])
        let service = CanvasAPIService(environment: Self.environment(account: "acct-6"),
                                       authenticator: BearerTokenAuthenticator(store: store, account: "acct-6"),
                                       session: Self.mockSession())

        await expectUnauthorized(status: 403) { _ = try await service.fetchCourses() }
    }

    // MARK: - Fixtures

    private static let coursesURLStatic = URL(string: "https://canvas.example.edu/api/v1/courses")!
    private var coursesURL: URL { Self.coursesURLStatic }

    private static func environment(account: String) -> CanvasEnvironment {
        CanvasEnvironment(baseURL: URL(string: "https://canvas.example.edu")!, keychainAccount: account)
    }

    private static let coursesPayload: Data = """
    [
      {"id": 101, "name": "Intro to Swift", "course_code": "CS101", "workflow_state": "available"},
      {"id": 202, "name": "Networking II", "course_code": "CS202", "workflow_state": "available"}
    ]
    """.data(using: .utf8)!

    private static func mockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func jsonResponse(for request: URLRequest, body: Data) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        return (response, body)
    }

    private static func emptyResponse(for request: URLRequest, status: Int) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: nil)!
        return (response, Data())
    }

    private func expectUnauthorized(status: Int, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            Issue.record("expected CanvasAPIServiceError.unauthorized(status: \(status))")
        } catch let error as CanvasAPIServiceError {
            #expect(error == .unauthorized(status: status))
        } catch {
            Issue.record("expected CanvasAPIServiceError, got \(error)")
        }
    }
}

// MARK: - Test doubles

/// Intercepts every request on a session configured with this protocol class
/// and hands it to `handler`. Test-only: never linked into the app target.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = MockURLProtocol.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Lock-guarded single-value box so a `@Sendable` `MockURLProtocol.handler`
/// closure can stash the request it saw for the test to inspect afterward,
/// without tripping Swift 6's captured-var-in-concurrent-code diagnostic.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}

/// `CredentialStore` spy: counts reads so a test can assert an authenticator
/// re-reads the store after `invalidateCachedCredential()` instead of
/// replaying an in-memory value forever.
final class CountingCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String
    private var _readCount = 0
    var readCount: Int { lock.lock(); defer { lock.unlock() }; return _readCount }

    init(value: String) { self.stored = value }

    func read(account: String) throws -> String {
        lock.lock(); defer { lock.unlock() }
        _readCount += 1
        return stored
    }
    func save(_ value: String, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        stored = value
    }
    func delete(account: String) throws {
        lock.lock(); defer { lock.unlock() }
        stored = ""
    }
}
