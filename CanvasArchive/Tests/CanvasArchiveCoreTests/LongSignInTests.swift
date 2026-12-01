import Testing
import Foundation
@testable import CanvasArchiveCore

/// A Canvas that answers the token request with `tokenReply`; accepts "1~LONG".
private final class TokenCanvas: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var tokenReply: (Int, String, [String: String]) = (200, "{}", [:])
    nonisolated(unsafe) static var seen: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var request = request
        if let stream = request.httpBodyStream {   // URLProtocol sees the body as a stream
            stream.open(); var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: 4096); if n <= 0 { break }; data.append(buffer, count: n) }
            stream.close(); request.httpBody = data
        }
        Self.seen.append(request)
        let (status, body, headers): (Int, String, [String: String])
        switch request.url!.path() {
        case "/api/v1/users/self/tokens": (status, body, headers) = Self.tokenReply
        case "/api/v1/users/self":
            (status, body, headers) = request.value(forHTTPHeaderField: "Authorization") == "Bearer 1~LONG"
                ? (200, #"{"id":1}"#, [:]) : (401, #"{"errors":[{"message":"Invalid access token."}]}"#, [:])
        default: (status, body, headers) = (404, "", [:])
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                              headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("A browser sign-in becomes a 120-day key", .serialized)
struct LongSignInTests {
    private let base = URL(string: "https://lms.example.edu")!
    private let cookies = "canvas_session=S; _csrf_token=ab%2Bc%3D%3D"
    private var stubbed: URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [TokenCanvas.self]
        return c
    }

    @Test("Canvas's token is kept once it is accepted; the request is the one Canvas's own page sends")
    func makesAToken() async throws {
        TokenCanvas.seen = []
        TokenCanvas.tokenReply = (200, #"{"id":77,"visible_token":"1~LONG","expires_at":"2027-03-31T00:00:00Z"}"#, [:])
        let long = await LongSignIn.request(baseURL: base, cookieHeader: cookies, configuration: stubbed)
        #expect(long == LongSignIn(token: "1~LONG", tokenID: 77, expiresAt: "2027-03-31T00:00:00Z"))
        let post = try #require(TokenCanvas.seen.first)
        #expect(post.httpMethod == "POST")
        #expect(post.value(forHTTPHeaderField: "X-CSRF-Token") == "ab+c==")
        let body = String(decoding: post.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("token%5Bpurpose%5D=CanvasArchive") || body.contains("token[purpose]=CanvasArchive"))
    }

    @Test("Any refusal keeps the browser session", arguments: [
        (401, #"{"status":"unauthorized"}"#),
        (302, ""),
        (200, #"{"id":1}"#),
        (200, #"{"id":1,"visible_token":"1~BAD"}"#),
    ])
    func refusals(status: Int, body: String) async {
        TokenCanvas.tokenReply = (status, body, status == 302 ? ["Location": "https://lms.example.edu/login"] : [:])
        #expect(await LongSignIn.request(baseURL: base, cookieHeader: cookies, configuration: stubbed) == nil)
    }

    @Test("Without the anti-forgery cookie nothing is asked")
    func noCSRF() async {
        TokenCanvas.seen = []
        #expect(await LongSignIn.request(baseURL: base, cookieHeader: "canvas_session=S", configuration: stubbed) == nil)
        #expect(TokenCanvas.seen.isEmpty)
    }
}
