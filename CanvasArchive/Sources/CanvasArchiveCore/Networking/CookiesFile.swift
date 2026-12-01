import Foundation

// =============================================================================
// CookiesFile.swift
//
// Reads a `cookies.txt` file (the Netscape format browser extensions such as
// "Get cookies.txt LOCALLY" export) and keeps the cookies for one Canvas
// host. This is the sign-in for schools whose sign-in page won't load in an
// app window: sign in in your own browser, export, import.
//
// Each line: domain, include-subdomains, path, secure, expiry (Unix seconds,
// 0 for a session cookie), name, value, separated by tabs. `#HttpOnly_`
// before the domain marks an HttpOnly cookie; other `#` lines are comments.
// =============================================================================

public enum CookiesFile {

    /// Name → value of the unexpired cookies `host` would be sent, in file order
    /// (a later line with the same name wins).
    public static func cookies(in text: String, for host: String, now: Date = .now) -> [(name: String, value: String)] {
        let host = host.lowercased()
        var out: [(name: String, value: String)] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = String(raw)
            if line.hasPrefix("#HttpOnly_") { line.removeFirst("#HttpOnly_".count) }
            else if line.hasPrefix("#") || line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 7, !f[5].isEmpty else { continue }
            let domain = f[0].lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            guard host == bare || host.hasSuffix("." + bare) else { continue }
            if let expiry = Double(f[4]), expiry > 0, Date(timeIntervalSince1970: expiry) < now { continue }
            let value = f[6...].joined(separator: "\t").trimmingCharacters(in: .newlines)
            out.removeAll { $0.name == f[5] }
            out.append((f[5], value))
        }
        return out
    }
}
