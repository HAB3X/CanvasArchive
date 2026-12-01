//
//  CanvasSignInCookies.swift
//  CanvasArchiveApp
//
//  The decisions behind the Canvas sign-in window, kept apart from WebKit so
//  they can be tested. Same rules as the Windows/Linux port's `signin.py`.
//

import Foundation

enum CanvasSignInCookies {

    static let sessionCookie = "canvas_session"

    /// Canvas pages that mean "not signed in yet": the login form and its steps.
    private static let signedOutPrefixes = ["/login", "/logout"]

    /// True once the window shows a Canvas page that isn't part of signing in.
    static func isSignedInPage(_ url: URL?, canvasHost: String) -> Bool {
        guard let url, let host = url.host()?.lowercased(), host == canvasHost.lowercased() else { return false }
        let path = url.path().lowercased()
        return !signedOutPrefixes.contains { path.hasPrefix($0) }
    }

    /// The `Cookie` header Canvas needs, from every cookie the sign-in left for
    /// its host (some schools add load-balancer or firewall cookies), or nil
    /// while there is no Canvas session yet.
    static func cookieHeader(from cookies: [HTTPCookie], canvasHost: String) -> String? {
        let host = canvasHost.lowercased()
        let mine = cookies
            .filter { !$0.value.isEmpty && domainMatches($0.domain, host: host) }
            .sorted { $0.name < $1.name }
        guard mine.contains(where: { $0.name == sessionCookie }) else { return nil }
        return mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// RFC 6265 domain match: `.school.edu` covers `canvas.school.edu`.
    static func domainMatches(_ cookieDomain: String, host: String) -> Bool {
        var domain = cookieDomain.lowercased()
        if domain.hasPrefix(".") { domain.removeFirst() }
        return !domain.isEmpty && (host == domain || host.hasSuffix("." + domain))
    }
}
