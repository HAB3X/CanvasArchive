//
//  UpdateCheck.swift
//  CanvasArchiveCore
//
//  Is there a newer CanvasArchive on the releases page?
//

import Foundation

/// Asks GitHub for the latest published release (drafts are never returned)
/// and compares its tag with this build's version. A private repository, no
/// network or an unknown version all answer `.unknown` with the releases page
/// to open; this never fails the app. Same rules as the Windows/Linux port.
public enum UpdateCheck {

    public static let releasesPage = URL(string: "https://github.com/HAB3X/CanvasArchive/releases")!
    static let latestAPI = URL(string: "https://api.github.com/repos/HAB3X/CanvasArchive/releases/latest")!

    public enum State: Equatable, Sendable { case newer, current, unknown }

    public struct Result: Equatable, Sendable {
        public var state: State
        public var latest: String?
        public var url: URL
        public var message: String
    }

    public static func parseVersion(_ text: String) -> [Int]? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let bare = trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed
        let parts = bare.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        return parts.compactMap { $0 }
    }

    public static func check(current: String,
                             configuration: URLSessionConfiguration = .ephemeral) async -> Result {
        var request = URLRequest(url: latestAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request) else {
            return Result(state: .unknown, latest: nil, url: releasesPage, message: "Couldn't check for updates (no connection).")
        }
        let body = (response as? HTTPURLResponse)?.statusCode == 200
            ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] : nil
        return decide(tag: body?["tag_name"] as? String, htmlURL: body?["html_url"] as? String, current: current)
    }

    /// The answer for a latest-release `tag` (nil: none could be read).
    static func decide(tag: String?, htmlURL: String?, current: String) -> Result {
        guard let tag, let latest = parseVersion(tag) else {
            return Result(state: .unknown, latest: nil, url: releasesPage,
                          message: "Couldn't check for updates here; the releases page has the latest version.")
        }
        let url = htmlURL.flatMap(URL.init(string:)) ?? releasesPage
        let shown = latest.map(String.init).joined(separator: ".")
        guard let mine = parseVersion(current) else {
            return Result(state: .unknown, latest: shown, url: url, message: "The latest version is \(shown).")
        }
        if latest.lexicographicallyPrecedes(mine) || latest == mine {
            return Result(state: .current, latest: shown, url: url, message: "You have the latest version (\(current)).")
        }
        return Result(state: .newer, latest: shown, url: url, message: "CanvasArchive \(shown) is available (you have \(current)).")
    }
}
