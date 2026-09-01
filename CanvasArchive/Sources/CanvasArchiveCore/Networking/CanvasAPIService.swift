import Foundation

// =============================================================================
// CanvasAPIService.swift
//
// A lean, actor-isolated Canvas HTTP client built around the pluggable
// `CanvasAuthenticator` seam (CanvasAuthentication.swift). It exists
// alongside `CanvasAPIClient` rather than replacing it:
//
//   * `CanvasAPIClient` is the production path — rate limiting, bounded
//     retry, presigned-redirect auth stripping, streaming downloads. It's a
//     `Sendable final class` (not an actor) precisely so concurrent GETs
//     aren't serialized through one mailbox (see README §1 concurrency table).
//   * `CanvasAPIService` is the smaller surface: one GET, one header-injection
//     seam, easy to point at a `URLProtocol` stub in tests without dragging in
//     the rate limiter or the download pipeline. Good for auth-flow
//     verification (this file's tests), a login/"can I reach this Canvas"
//     preflight check, or other call sites that just need one page of JSON.
//
// Both hold the same `CanvasAuthenticator`, so a Bearer PAT and a captured
// session cookie are interchangeable at either seam.
// =============================================================================

public enum CanvasAPIServiceError: Error, Sendable, Equatable {
    case invalidURL
    case transport(String)
    case nonHTTPResponse
    case unauthorized(status: Int)
    case http(status: Int, bodySnippet: String?)
    case decoding(String)
}

public actor CanvasAPIService {
    private let environment: CanvasEnvironment
    private let authenticator: any CanvasAuthenticator
    private let session: URLSession

    public init(environment: CanvasEnvironment,
                authenticator: any CanvasAuthenticator,
                session: URLSession = URLSession(configuration: .ephemeral)) {
        self.environment = environment
        self.authenticator = authenticator
        self.session = session
    }

    /// `GET /api/v1/courses` — active + completed enrolments, syllabus/term
    /// included. Reuses the same `CanvasCourseDTO` the production sync engine
    /// decodes into, so a test verifying this path verifies real wire parsing.
    public func fetchCourses() async throws -> [CanvasCourseDTO] {
        try await get(CanvasRequest.courses(), as: [CanvasCourseDTO].self)
    }

    /// Issue one authenticated GET against `request`, decode the JSON body as
    /// `T`, and translate non-2xx responses into `CanvasAPIServiceError`.
    public func get<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> T {
        guard let url = makeURL(for: request) else { throw CanvasAPIServiceError.invalidURL }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            urlRequest = try await authenticator.authorize(urlRequest)
        } catch {
            throw CanvasAPIServiceError.unauthorized(status: 401)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            throw CanvasAPIServiceError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw CanvasAPIServiceError.nonHTTPResponse
        }

        switch http.statusCode {
        case 200...299:
            do {
                return try CanvasJSON.decoder().decode(T.self, from: data)
            } catch {
                throw CanvasAPIServiceError.decoding(String(describing: error))
            }

        case 401, 403:
            await authenticator.invalidateCachedCredential()
            throw CanvasAPIServiceError.unauthorized(status: http.statusCode)

        default:
            let snippet = String(decoding: data.prefix(2048), as: UTF8.self)
            throw CanvasAPIServiceError.http(status: http.statusCode, bodySnippet: snippet.isEmpty ? nil : snippet)
        }
    }

    private func makeURL(for request: CanvasRequest) -> URL? {
        if let absolute = request.absoluteURL { return absolute }
        let base = request.path.isEmpty
            ? environment.apiRoot
            : environment.apiRoot.appendingPathComponent(request.path)
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = request.query.isEmpty ? nil : request.query
        return components.url
    }
}
