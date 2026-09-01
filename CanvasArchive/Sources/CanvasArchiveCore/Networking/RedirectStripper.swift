import Foundation
import CryptoKit

// =============================================================================
// RedirectStripper.swift
//
// A Canvas file download is a redirect chain:
//
//   GET  api/v1/courses/1/files/9/download   (Authorization: Bearer …)
//     302 → https://canvas.school.edu/files/9/download?verifier=…     (same host)
//       302 → https://inst-fs-iad-prod.inscloudgate.net/files/…?token=…
//         302 → https://…s3.amazonaws.com/…?X-Amz-Signature=…         (presigned)
//
// The last hop is a *presigned* URL: the signature in the query string already
// authorises the GET. Re-sending `Authorization: Bearer <canvas-token>` to S3 /
// CloudFront / inst-fs / Cloudflare R2 is at best ignored and at worst leaks the
// Canvas PAT to a third-party host (and some S3 configs reject a request that
// carries *both* a presigned query and an `Authorization` header).
//
// `URLSession` by default replays every header — including `Authorization` and
// `Cookie` — across cross-origin redirects. This delegate intercepts the
// redirect and strips both when the target host is not the Canvas host.
//
// `@unchecked Sendable`: the class holds mutable bookkeeping guarded by an
// `NSLock`; `URLSession` calls the delegate from arbitrary queues.
// =============================================================================

// MARK: - AuthStrippingSessionDelegate

public final class AuthStrippingSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    /// Hosts that are unambiguously object storage / CDN endpoints. The actual
    /// strip decision is "not the Canvas host", but this list documents the
    /// shapes seen in the wild and powers ``isKnownStorageHost(_:)``.
    public static let knownStorageHostSuffixes: [String] = [
        "amazonaws.com",              // S3 presigned
        "cloudfront.net",             // CloudFront
        "inscloudgate.net",           // inst-fs (Instructure file service)
        "instructure-uploads.s3.amazonaws.com",
        "instructuremedia.com",       // Canvas media (Arc / Studio)
        "r2.cloudflarestorage.com",   // Cloudflare R2
        "cloudflarestorage.com",
        "googleapis.com",             // GCS-backed institutions
        "blob.core.windows.net"       // Azure-backed institutions
    ]

    private let canvasHost: String

    private let lock = NSLock()
    private var _followedPresignedRedirect = false
    private var _redirectedTaskIdentifiers = Set<Int>()
    private var _lastStrippedHost: String?

    // MARK: Init

    public init(canvasHost: String) {
        self.canvasHost = canvasHost.lowercased()
        super.init()
    }

    public convenience init(environment: CanvasEnvironment) {
        self.init(canvasHost: environment.baseURL.host ?? "")
    }

    // MARK: Thread-safe flags

    /// `true` once *any* task on this session followed a redirect to a non-Canvas
    /// host and had its credentials stripped. Coarse; prefer the per-task query
    /// below when multiple downloads share one session.
    public var followedPresignedRedirect: Bool {
        lock.withLock { _followedPresignedRedirect }
    }

    /// Whether the specific task (identified by `URLSessionTask.taskIdentifier`,
    /// reachable as `URLSession.AsyncBytes.task.taskIdentifier`) crossed origin.
    public func followedPresignedRedirect(forTaskIdentifier identifier: Int) -> Bool {
        lock.withLock { _redirectedTaskIdentifiers.contains(identifier) }
    }

    /// Most recent non-Canvas host a redirect landed on — diagnostics only.
    public var lastStrippedHost: String? {
        lock.withLock { _lastStrippedHost }
    }

    /// Clear all tracking. Call between unrelated download batches.
    public func reset() {
        lock.withLock {
            _followedPresignedRedirect = false
            _redirectedTaskIdentifiers.removeAll(keepingCapacity: true)
            _lastStrippedHost = nil
        }
    }

    // MARK: URLSessionTaskDelegate

    public func urlSession(_ session: URLSession,
                           task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) {
        guard let targetHost = request.url?.host?.lowercased() else {
            completionHandler(request)
            return
        }

        if isCanvasOrigin(targetHost) {
            // Same trust domain (apex ↔ its *.instructure.com shard): keep the
            // bearer token so the `/files/:id/download?verifier=` hop still works
            // even on institutions that require it.
            completionHandler(request)
            return
        }

        var stripped = request
        stripped.setValue(nil, forHTTPHeaderField: "Authorization")
        stripped.setValue(nil, forHTTPHeaderField: "Cookie")
        // Belt and braces: stop URLSession re-attaching stored cookies too.
        stripped.httpShouldHandleCookies = false

        lock.withLock {
            _followedPresignedRedirect = true
            _redirectedTaskIdentifiers.insert(task.taskIdentifier)
            _lastStrippedHost = targetHost
        }
        completionHandler(stripped)
    }

    // MARK: Host classification

    /// `true` when `host` is the Canvas host or a sibling inside the same
    /// Instructure trust domain.
    public func isCanvasOrigin(_ host: String) -> Bool {
        let host = host.lowercased()
        guard !canvasHost.isEmpty else { return false }
        if host == canvasHost { return true }
        // e.g. canvasHost == "school.instructure.com" redirecting to
        // "school.beta.instructure.com" or a bare "instructure.com" canonicaliser.
        if host.hasSuffix(".instructure.com"), canvasHost.hasSuffix(".instructure.com") {
            let a = host.dropLast(".instructure.com".count).split(separator: ".").first
            let b = canvasHost.dropLast(".instructure.com".count).split(separator: ".").first
            return a == b
        }
        return false
    }

    public static func isKnownStorageHost(_ host: String) -> Bool {
        let host = host.lowercased()
        return knownStorageHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

// MARK: - Streaming SHA-256

/// Incremental SHA-256 over a byte stream, so a download is hashed exactly once
/// as it lands on disk (no second full read). Value type — copy it to `finalize`
/// a running total without disturbing the stream. Not `Sendable`: keep one
/// instance inside a single task.
public struct StreamingSHA256 {

    private var hasher = SHA256()

    public init() {}

    public mutating func update(_ data: Data) {
        hasher.update(data: data)
    }

    public mutating func update<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        hasher.update(data: Data(bytes))
    }

    public mutating func update(bufferPointer: UnsafeRawBufferPointer) {
        hasher.update(bufferPointer: bufferPointer)
    }

    /// Lower-case hex of the digest so far. Non-mutating: finalises a copy.
    public func hexDigest() -> String {
        Self.hex(hasher.finalize())
    }

    // MARK: One-shot helpers

    /// Hex SHA-256 of a `Data` blob.
    public static func hexDigest(of data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    /// Hex SHA-256 of a file on disk, read in bounded chunks. Used on the
    /// conditional-GET fast path: a `304 Not Modified` means the local copy is
    /// current, and its hash is recomputed here rather than re-downloaded.
    public static func hexDigest(ofFileAt url: URL, chunkSize: Int = 1 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
