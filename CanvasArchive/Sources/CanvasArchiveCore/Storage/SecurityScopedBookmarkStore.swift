// =============================================================================
// Storage/SecurityScopedBookmarkStore.swift
//
// The archive lives at a location the user picked with an `NSOpenPanel` /
// `UIDocumentPickerViewController`. The app only keeps access to it across
// launches by persisting a *security-scoped bookmark* and re-resolving it.
//
// Platform differences this file smooths over:
//
//   * macOS (App Sandbox): bookmarks must be created and resolved with
//     `.withSecurityScope`. The persisted blob also needs the
//     app-scope bookmarks entitlement (see below).
//   * iOS: document-picker URLs are already security-scoped; the
//     `.withSecurityScope` option does not exist and must be omitted.
//
// Required entitlements (declared by the app target, not this package):
//
//   com.apple.security.files.user-selected.read-write
//       - lets the open/save panel hand the app a usable URL at all.
//   com.apple.security.files.bookmarks.app-scope
//       - lets `bookmarkData(options: .withSecurityScope)` produce a blob that
//         survives relaunch (macOS). Without it, resolution succeeds but
//         `startAccessingSecurityScopedResource()` returns false next launch.
//
// On iOS the document-picker grant is implicit; no bookmark entitlement key is
// needed, but the app must still call start/stop around every access.
// =============================================================================

import Foundation

// MARK: - Errors

/// Failure modes when minting or opening a security-scoped bookmark.
public enum BookmarkError: Error, Sendable, CustomStringConvertible {
    /// `startAccessingSecurityScopedResource()` returned `false` for the
    /// resolved URL — the sandbox refused the grant (entitlement missing, the
    /// bookmark was made by another app, or the user revoked access).
    case accessDenied(URL)
    /// The bookmark resolved but the on-disk item no longer exists.
    case resolvedItemMissing(URL)

    public var description: String {
        switch self {
        case .accessDenied(let url):
            return "Security-scoped access denied for \(url.path)"
        case .resolvedItemMissing(let url):
            return "Bookmarked item no longer exists at \(url.path)"
        }
    }
}

// MARK: - Store

/// Stateless factory + resolver for security-scoped bookmarks.
///
/// Value type, `Sendable`: it owns nothing and can be shared freely. Anything
/// that needs to *hold* an open security scope for a while should use
/// ``BookmarkedDirectory`` instead.
public struct SecurityScopedBookmarkStore: Sendable {

    public init() {}

    // MARK: Create

    /// Mint a persistable bookmark for `url`.
    ///
    /// - Parameter url: A URL obtained from a document picker / open panel, or
    ///   one previously resolved from a bookmark. On macOS the caller should be
    ///   holding an active security scope for `url` when this is called
    ///   (document-picker URLs are fine immediately).
    /// - Returns: An opaque blob to persist (e.g. `Archive.exportBookmark`).
    public func makeBookmark(for url: URL) throws -> Data {
        #if os(macOS)
        return try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #else
        return try url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #endif
    }

    // MARK: Resolve

    /// Resolve a persisted bookmark back to a URL.
    ///
    /// - Returns: The resolved URL and whether the bookmark is *stale*. A stale
    ///   bookmark still resolves and can still be accessed, but the caller
    ///   should re-mint it with ``makeBookmark(for:)`` and persist the new blob.
    public func resolve(_ data: Data) throws -> (url: URL, isStale: Bool) {
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        var stale = false
        let url = try URL(
            resolvingBookmarkData: data,
            options: options,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        return (url, stale)
    }

    // MARK: Scoped access

    /// Resolve `data`, open a security scope on the resulting URL, run `body`,
    /// and always close the scope (even on `throw`).
    ///
    /// - Note: This is `throws`, not `rethrows`: resolving the bookmark and the
    ///   "start returned false" condition raise errors that do **not** originate
    ///   from `body`, which `rethrows` forbids. Use
    ///   ``withSecurityScopedAccess(to:perform:)`` for the `rethrows` shape when
    ///   you already hold a resolved URL (the common inner-loop case).
    /// - Throws: `BookmarkError.accessDenied` if the scope cannot be opened;
    ///   anything `resolve(_:)` or `body` throws.
    public func withAccess<T>(to data: Data, perform body: (URL) throws -> T) throws -> T {
        let (url, _) = try resolve(data)
        return try Self.withSecurityScopedAccess(to: url, perform: body)
    }

    /// Open a security scope on an already-resolved `url`, run `body`, and
    /// always close the scope.
    ///
    /// `rethrows`: this call only throws when `body` throws — except for the
    /// scope-open failure, which is surfaced by calling `body` is impossible, so
    /// it is reported by trapping. Prefer ``withAccess(to:perform:)`` if you
    /// need the failure as a typed error.
    ///
    /// - Important: A `false` return from `startAccessingSecurityScopedResource`
    ///   is treated as fatal here because there is no error channel; callers who
    ///   need graceful handling should resolve + start manually or use
    ///   ``withAccess(to:perform:)``.
    public static func withSecurityScopedAccess<T>(
        to url: URL,
        perform body: (URL) throws -> T
    ) rethrows -> T {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }
}

// MARK: - BookmarkedDirectory

/// An `actor` that resolves a bookmark **once**, keeps its security scope open
/// for its whole lifetime, transparently re-mints a stale bookmark, and vends
/// child URLs beneath the directory.
///
/// Use this for the archive root: resolve it at launch, hand the actor around,
/// and every subsystem reads/writes through `url` / `child(_:)` without each
/// having to bracket its own `start`/`stop` calls. The scope is released in
/// `deinit`.
///
/// `Sendable` by actor isolation.
public actor BookmarkedDirectory {

    // MARK: State

    private let store: SecurityScopedBookmarkStore

    /// The resolved directory URL. Stable for the actor's lifetime.
    public nonisolated let url: URL

    /// The bookmark blob currently considered authoritative. Equal to the blob
    /// passed to `init` unless it was stale and successfully re-minted.
    private var bookmark: Data

    /// Set to the freshly minted blob when the input bookmark was stale and a
    /// replacement was created. Callers should persist this if non-nil.
    public private(set) var refreshedBookmark: Data?

    private var accessing: Bool

    // MARK: Lifecycle

    /// Resolve `bookmark`, open its security scope, and (if it was stale)
    /// attempt to re-mint it.
    ///
    /// - Throws: `BookmarkError.accessDenied` if the scope cannot be opened;
    ///   `BookmarkError.resolvedItemMissing` if the target no longer exists;
    ///   anything `SecurityScopedBookmarkStore.resolve(_:)` throws.
    public init(
        bookmark: Data,
        store: SecurityScopedBookmarkStore = SecurityScopedBookmarkStore()
    ) throws {
        self.store = store
        self.bookmark = bookmark

        let (resolved, isStale) = try store.resolve(bookmark)
        self.url = resolved

        guard resolved.startAccessingSecurityScopedResource() else {
            throw BookmarkError.accessDenied(resolved)
        }
        self.accessing = true

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            resolved.stopAccessingSecurityScopedResource()
            self.accessing = false
            throw BookmarkError.resolvedItemMissing(resolved)
        }

        if isStale, let fresh = try? store.makeBookmark(for: resolved) {
            self.bookmark = fresh
            self.refreshedBookmark = fresh
        }
    }

    deinit {
        if accessing {
            url.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: Access

    /// The authoritative bookmark blob (possibly re-minted since `init`).
    public func currentBookmark() -> Data { bookmark }

    /// Re-mint the bookmark from the live URL and adopt it as authoritative.
    ///
    /// Call this after the OS reports a stale bookmark mid-session, or
    /// periodically for long-lived archives. Returns the new blob for the caller
    /// to persist.
    @discardableResult
    public func renewBookmark() throws -> Data {
        let fresh = try store.makeBookmark(for: url)
        bookmark = fresh
        refreshedBookmark = fresh
        return fresh
    }

    /// A URL for `relativePath` beneath the directory, appended component by
    /// component (so embedded `/` in `relativePath` are honoured as separators).
    ///
    /// The security scope for the returned URL is the directory's own, already
    /// open — callers do **not** need to bracket their use of it.
    public func child(_ relativePath: String) -> URL {
        var result = url
        for component in relativePath.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
            result.appendPathComponent(String(component))
        }
        return result
    }

    /// Run `body` with the directory URL. The scope is already open for the
    /// actor's lifetime; this is a convenience so call sites read uniformly.
    public func withDirectory<T>(_ body: (URL) throws -> T) rethrows -> T {
        try body(url)
    }
}
