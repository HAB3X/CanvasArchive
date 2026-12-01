//
//  LongSignIn.swift
//  CanvasArchiveCore
//
//  Swaps a browser sign-in (good for about a day) for a 120-day access token.
//

import Foundation

/// The token the student could make themselves in Canvas under Account >
/// Settings > New Access Token, made for them right after they sign in.
/// Every refusal (students may not make tokens; Canvas won't for a session
/// restored from "remember me"; a reply without a token) means "keep the
/// browser session": this is an upgrade, never a requirement. Same rules as
/// the Windows/Linux port's `request_long_sign_in`.
public struct LongSignIn: Equatable, Sendable {
    public var token: String
    public var tokenID: Int?
    public var expiresAt: String?

    /// Canvas refuses a student token that lasts longer than this.
    public static let days = 120
    static let purpose = "CanvasArchive (offline copy of your courses)"

    public static func request(baseURL: URL, cookieHeader: String,
                               configuration: URLSessionConfiguration = .ephemeral) async -> LongSignIn? {
        let cookies = Dictionary(cookieHeader.split(separator: ";").compactMap { part -> (String, String)? in
            let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            return pair.count == 2 ? (String(pair[0]), String(pair[1])) : nil
        }, uniquingKeysWith: { first, _ in first })
        // The cookie is percent-encoded; Canvas checks the decoded value, as its
        // own pages send it (decodeURIComponent).
        guard let csrf = cookies["_csrf_token"]?.removingPercentEncoding, !csrf.isEmpty else { return nil }

        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(Double(days) * 86_400))
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "token[purpose]", value: purpose),
                           URLQueryItem(name: "token[expires_at]", value: expires)]
        var request = URLRequest(url: baseURL.appending(path: "api/v1/users/self/tokens"))
        request.httpMethod = "POST"
        request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token")

        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = body["visible_token"] as? String, !token.isEmpty
        else { return nil }

        // Only keep a token Canvas then accepts.
        var check = URLRequest(url: baseURL.appending(path: "api/v1/users/self"))
        check.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        check.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (_, checked) = try? await session.data(for: check),
              let ok = checked as? HTTPURLResponse, (200..<300).contains(ok.statusCode)
        else { return nil }
        return LongSignIn(token: token, tokenID: body["id"] as? Int, expiresAt: body["expires_at"] as? String)
    }

    /// Removes the app's token from the student's Canvas account (Sign out).
    /// False when Canvas couldn't be asked; the token then simply runs out.
    @discardableResult
    public static func revoke(baseURL: URL, token: String, tokenID: Int,
                              configuration: URLSessionConfiguration = .ephemeral) async -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "api/v1/users/self/tokens/\(tokenID)"))
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode) || http.statusCode == 404
    }
}

/// A "remember me" session answers the token request with a redirect to the
/// login page; that is a refusal, not something to follow.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
