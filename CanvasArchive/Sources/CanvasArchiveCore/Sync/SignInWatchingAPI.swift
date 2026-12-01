//
//  SignInWatchingAPI.swift
//  CanvasArchiveCore
//
//  Remembers the first time Canvas says the sign-in is no good, so the sync
//  engine can stop before saving anything fetched afterwards.
//

import Foundation

/// Wraps the engine's Canvas connection. Once a request is refused as signed
/// out, `signedOut` stays true and every later request fails at once.
///
/// Why: a sign-in that expires partway through a sync turns every later list
/// into a failure, and the engine reads a missing list as "nothing there" and
/// marks the saved pages, assignments and files as removed from Canvas. The
/// engine checks `signedOut` before it saves a course (MidSyncSignOutTests).
final class SignInWatchingAPI: CanvasAPIProviding, @unchecked Sendable {
    private let base: any CanvasAPIProviding
    private let lock = NSLock()
    private var refused = false   // guarded by `lock`

    init(_ base: any CanvasAPIProviding) {
        self.base = base
    }

    var signedOut: Bool { lock.withLock { refused } }

    var environment: CanvasEnvironment { base.environment }
    var rateLimit: RateLimitSnapshot { get async { await base.rateLimit } }

    func page<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> CanvasPage<T> {
        try await watch { try await base.page(request, as: type) }
    }

    func all<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> [T] {
        try await watch { try await base.all(request, as: type) }
    }

    func data(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        try await watch { try await base.data(for: request) }
    }

    func downloadFile(canvasFileID: Int, downloadURL: URL, into destination: URL, expectedETag: String?,
                      progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        try await watch {
            try await base.downloadFile(canvasFileID: canvasFileID, downloadURL: downloadURL, into: destination,
                                        expectedETag: expectedETag, progress: progress)
        }
    }

    func optionalData(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        try await base.data(for: request)   // a refusal here says nothing about the sign-in
    }

    func fetchRemoteAsset(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        try await base.fetchRemoteAsset(url)   // sends no Canvas sign-in, so says nothing about it
    }

    private func watch<R>(_ call: () async throws -> R) async throws -> R {
        if signedOut { throw CanvasAPIError.notAuthenticated }
        do {
            return try await call()
        } catch CanvasAPIError.notAuthenticated {
            lock.withLock { refused = true }
            throw CanvasAPIError.notAuthenticated
        }
    }
}
