import Foundation

// =============================================================================
// CanvasAPIClient.swift
//
// Concrete `CanvasAPIProviding` conformance: the single seam between the sync
// engine and the Canvas REST API.
//
// Wiring:
//   * `URLSession` with `AuthStrippingSessionDelegate` so a `/files/:id/download`
//     redirect chain drops `Authorization`/`Cookie` the moment it leaves the
//     Canvas host for S3 / CloudFront / inst-fs / R2 (see RedirectStripper.swift).
//   * `TokenBucketRateLimiter` gating every send and folding every response's
//     `X-Rate-Limit-*` headers back in, with clamped `Retry-After` backoff.
//   * A `CanvasAuthenticator` (see CanvasAuthentication.swift) attaches the auth
//     headers on every request — `BearerTokenAuthenticator` (PAT, the default)
//     or `SessionCookieAuthenticator` (captured browser session) are
//     interchangeable here; each caches its credential behind its own actor so
//     a biometric-gated Keychain item prompts at most once per client lifetime.
//   * `CanvasEnvironment` for the API root.
//
// `Sendable` (not `@unchecked`): every stored property is itself `Sendable`.
// =============================================================================

// MARK: - CanvasAPIClient

public final class CanvasAPIClient: CanvasAPIProviding, Sendable {

    // MARK: Configuration

    public struct Configuration: Sendable {
        /// `per_page` appended to every list request that doesn't set its own.
        /// Canvas caps this at 100 for most endpoints and silently clamps above.
        public var perPage: Int
        /// `URLSessionConfiguration.timeoutIntervalForRequest` — per-hop stall
        /// bound. The synchronous Python metadata path had *no* read bound and
        /// hung "past 150s"; 30s is deliberate.
        public var requestTimeout: TimeInterval
        /// `timeoutIntervalForResource` — whole-transfer bound for big files.
        public var resourceTimeout: TimeInterval
        /// Ride out a Wi-Fi handoff instead of failing the sync.
        public var waitsForConnectivity: Bool
        /// Attempts per call before a transport error / 5xx / rate-limit is
        /// surfaced (matches the reference downloader's `MAX_RETRIES = 5`).
        public var maxRetries: Int
        /// Flush granularity while streaming a download to disk.
        public var downloadChunkSize: Int

        public init(perPage: Int = 100,
                    requestTimeout: TimeInterval = 30,
                    resourceTimeout: TimeInterval = 300,
                    waitsForConnectivity: Bool = true,
                    maxRetries: Int = 5,
                    downloadChunkSize: Int = 1 << 16) {
            self.perPage = perPage
            self.requestTimeout = requestTimeout
            self.resourceTimeout = resourceTimeout
            self.waitsForConnectivity = waitsForConnectivity
            self.maxRetries = maxRetries
            self.downloadChunkSize = downloadChunkSize
        }

        public static let `default` = Configuration()
    }

    // MARK: Stored

    public let environment: CanvasEnvironment
    public let configuration: Configuration

    private let session: URLSession
    private let limiter: TokenBucketRateLimiter
    private let delegate: AuthStrippingSessionDelegate
    private let authenticator: any CanvasAuthenticator

    // MARK: Init

    public init(environment: CanvasEnvironment,
                authenticator: (any CanvasAuthenticator)? = nil,
                configuration: Configuration = .default,
                rateLimiter: TokenBucketRateLimiter? = nil) {
        self.environment = environment
        self.configuration = configuration
        self.limiter = rateLimiter ?? TokenBucketRateLimiter()
        let delegate = AuthStrippingSessionDelegate(environment: environment)
        self.delegate = delegate
        let sessionConfig = URLSessionConfiguration.default
        CanvasAPIClient.apply(configuration, to: sessionConfig)
        self.session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        self.authenticator = authenticator ?? CanvasAPIClient.defaultAuthenticator(environment: environment)
    }

    /// Test seam: supply a `URLSessionConfiguration` (e.g. one carrying a stub
    /// `URLProtocol`). The auth-stripping delegate is still installed.
    public init(environment: CanvasEnvironment,
                sessionConfiguration: URLSessionConfiguration,
                authenticator: (any CanvasAuthenticator)? = nil,
                configuration: Configuration = .default,
                rateLimiter: TokenBucketRateLimiter? = nil) {
        self.environment = environment
        self.configuration = configuration
        self.limiter = rateLimiter ?? TokenBucketRateLimiter()
        let delegate = AuthStrippingSessionDelegate(environment: environment)
        self.delegate = delegate
        CanvasAPIClient.apply(configuration, to: sessionConfiguration)
        self.session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        self.authenticator = authenticator ?? CanvasAPIClient.defaultAuthenticator(environment: environment)
    }

    /// Default: Bearer PAT from the Keychain, scoped to this environment's
    /// account key — unchanged behavior for every existing call site. Pass an
    /// explicit `authenticator:` (e.g. `SessionCookieAuthenticator`) to opt
    /// into the browser-session flow instead.
    private static func defaultAuthenticator(environment: CanvasEnvironment) -> any CanvasAuthenticator {
        BearerTokenAuthenticator(store: KeychainCredentialStore(service: "app.canvasarchive.token"),
                                 account: environment.keychainAccount)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    // MARK: Session factories

    private static func apply(_ configuration: Configuration, to sessionConfig: URLSessionConfiguration) {
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfig.timeoutIntervalForResource = configuration.resourceTimeout
        sessionConfig.waitsForConnectivity = configuration.waitsForConnectivity
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.httpCookieAcceptPolicy = .never
        sessionConfig.requestCachePolicy = .reloadRevalidatingCacheData
        sessionConfig.urlCache = nil
        sessionConfig.httpAdditionalHeaders = ["Accept-Encoding": "gzip, deflate, br"]
    }

    /// Background-session configuration for the app to drive delegate-based
    /// download tasks (resumable across app suspension / relaunch). The `async`
    /// `page`/`all`/`data(for:)` methods here require a foreground session and
    /// are *not* usable on a background configuration — those stay on the
    /// default session; only long file downloads move to the background one.
    public static func backgroundConfiguration(identifier: String,
                                               configuration: Configuration = .default,
                                               sharedContainerIdentifier: String? = nil) -> URLSessionConfiguration {
        let sessionConfig = URLSessionConfiguration.background(withIdentifier: identifier)
        apply(configuration, to: sessionConfig)
        sessionConfig.isDiscretionary = false
        sessionConfig.sessionSendsLaunchEvents = true
        sessionConfig.sharedContainerIdentifier = sharedContainerIdentifier
        return sessionConfig
    }

    // MARK: CanvasAPIProviding

    public var rateLimit: RateLimitSnapshot {
        get async { await limiter.snapshot }
    }

    public func page<T: Decodable & Sendable>(_ request: CanvasRequest,
                                              as type: T.Type) async throws -> CanvasPage<T> {
        guard let url = makeURL(for: request) else {
            throw CanvasAPIError.transport(underlying: "Could not build a URL for path '\(request.path)'")
        }
        let (data, http) = try await performGET(url)
        let items: [T] = try decodeList(from: data, url: url)
        let links = http.value(forHTTPHeaderField: "Link")
            .map { LinkHeaderParser.parse($0, relativeTo: url) } ?? [:]
        return CanvasPage(items: items,
                          nextURL: links["next"],
                          lastURL: links["last"],
                          currentURL: url)
    }

    public func all<T: Decodable & Sendable>(_ request: CanvasRequest,
                                             as type: T.Type) async throws -> [T] {
        var results: [T] = []
        var current = request
        var seenCursors = Set<String>()

        while true {
            try Task.checkCancellation()
            let page = try await page(current, as: T.self)
            results.append(contentsOf: page.items)

            guard let next = page.nextURL, next != page.currentURL else { break }
            // Canvas has, rarely, emitted a self-referential `rel="next"`.
            guard seenCursors.insert(next.absoluteString).inserted else { break }
            current = CanvasRequest(absoluteURL: next)
        }
        return results
    }

    public func data(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = makeURL(for: request) else {
            throw CanvasAPIError.transport(underlying: "Could not build a URL for path '\(request.path)'")
        }
        return try await performGET(url)
    }

    public func downloadFile(canvasFileID: Int,
                             downloadURL: URL,
                             into destination: URL,
                             expectedETag: String?,
                             progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            await limiter.willSend()
            do {
                return try await runDownloadOnce(downloadURL: downloadURL,
                                                 destination: destination,
                                                 expectedETag: expectedETag,
                                                 progress: progress)
            } catch let error as CanvasAPIError {
                attempt += 1
                guard attempt < configuration.maxRetries, error.isRetryable else { throw error }
                await limiter.registerRetryableFailure(attempt: attempt, retryAfter: error.retryAfterHint)
            }
        }
    }

    // MARK: Request plumbing

    private func makeURL(for request: CanvasRequest) -> URL? {
        if let absolute = request.absoluteURL { return absolute }
        let base = request.path.isEmpty
            ? environment.apiRoot
            : environment.apiRoot.appendingPathComponent(request.path)
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        var query = request.query
        if !query.contains(where: { $0.name == "per_page" }) {
            query.append(URLQueryItem(name: "per_page", value: String(configuration.perPage)))
        }
        components.queryItems = query.isEmpty ? nil : query
        return components.url
    }

    private func authorizedRequest(url: URL, timeout: TimeInterval) async throws -> URLRequest {
        var request = URLRequest(url: url,
                                 cachePolicy: .reloadRevalidatingCacheData,
                                 timeoutInterval: timeout)
        request.httpMethod = "GET"
        do {
            return try await authenticator.authorize(request)
        } catch {
            throw CanvasAPIError.notAuthenticated
        }
    }

    /// Issue a GET with throttle + bounded retry. Non-2xx becomes a
    /// `CanvasAPIError`; 429 / 403(rate-limit) / 5xx / transport are retried up
    /// to `configuration.maxRetries`.
    private func performGET(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            await limiter.willSend()

            var request = try await authorizedRequest(url: url, timeout: configuration.requestTimeout)
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CanvasAPIError.cancelled
            } catch is CancellationError {
                throw CanvasAPIError.cancelled
            } catch {
                attempt += 1
                if attempt >= configuration.maxRetries {
                    throw CanvasAPIError.transport(underlying: error.localizedDescription)
                }
                await limiter.registerRetryableFailure(attempt: attempt)
                continue
            }

            guard let http = response as? HTTPURLResponse else {
                throw CanvasAPIError.transport(underlying: "Non-HTTP response from \(url.absoluteString)")
            }
            await limiter.observe(http, body: data)

            switch http.statusCode {
            case 200...299:
                return (data, http)

            case 401 where !CanvasAPIError.saysSignedOut(data):
                // Canvas also answers 401 for an area hidden from this user
                // ("unauthorized"); only "unauthenticated" / a bad token means
                // the sign-in itself is no good.
                throw CanvasAPIError.http(status: 401, url: url, body: String(decoding: data.prefix(2000), as: UTF8.self))

            case 401:
                await authenticator.invalidateCachedCredential()
                throw CanvasAPIError.notAuthenticated

            case 403 where TokenBucketRateLimiter.isRateLimitBody(data, response: http):
                attempt += 1
                if attempt >= configuration.maxRetries {
                    throw CanvasAPIError.rateLimited(retryAfter: Self.retryAfter(http))
                }
                continue    // limiter.observe() already armed the backoff window

            case 429:
                attempt += 1
                if attempt >= configuration.maxRetries {
                    throw CanvasAPIError.rateLimited(retryAfter: Self.retryAfter(http))
                }
                continue

            case 500...599:
                attempt += 1
                if attempt >= configuration.maxRetries {
                    throw CanvasAPIError.http(status: http.statusCode, url: url, body: Self.bodySnippet(data))
                }
                await limiter.registerRetryableFailure(attempt: attempt)
                continue

            default:
                throw CanvasAPIError.http(status: http.statusCode, url: url, body: Self.bodySnippet(data))
            }
        }
    }

    private func decodeList<T: Decodable>(from data: Data, url: URL) throws -> [T] {
        do {
            return try CanvasJSON.decoder().decode([T].self, from: data)
        } catch {
            throw CanvasAPIError.decoding(underlying: String(describing: error), url: url)
        }
    }

    // MARK: Download

    private func runDownloadOnce(downloadURL: URL,
                                 destination: URL,
                                 expectedETag: String?,
                                 progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: destination.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)

        var request = try await authorizedRequest(url: downloadURL, timeout: configuration.resourceTimeout)
        request.setValue("*/*", forHTTPHeaderField: "Accept")

        var wantsConditional = false
        if let expectedETag, !expectedETag.isEmpty, fileManager.fileExists(atPath: destination.path) {
            request.setValue(expectedETag, forHTTPHeaderField: "If-None-Match")
            wantsConditional = true
        }

        let byteStream: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (byteStream, response) = try await session.bytes(for: request)
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CanvasAPIError.cancelled
        } catch is CancellationError {
            throw CanvasAPIError.cancelled
        } catch {
            throw CanvasAPIError.transport(underlying: error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            byteStream.task.cancel()
            throw CanvasAPIError.transport(underlying: "Non-HTTP response for \(downloadURL.absoluteString)")
        }
        await limiter.observe(http, body: nil)

        let taskID = byteStream.task.taskIdentifier
        let redirected = delegate.followedPresignedRedirect(forTaskIdentifier: taskID)

        switch http.statusCode {
        case 200...299:
            break

        case 304 where wantsConditional:
            // Local copy is byte-for-byte current; re-hash it rather than
            // re-download. (`expectedETag` is the caller's stored ETag.)
            byteStream.task.cancel()
            let hash = try StreamingSHA256.hexDigest(ofFileAt: destination)
            progress?(1)
            return DownloadedFile(url: destination,
                                  bytes: Self.fileSize(destination),
                                  sha256: hash,
                                  etag: http.value(forHTTPHeaderField: "ETag") ?? expectedETag,
                                  mimeType: http.value(forHTTPHeaderField: "Content-Type"),
                                  followedPresignedRedirect: redirected)

        case 304:
            byteStream.task.cancel()
            throw CanvasAPIError.http(status: 304, url: downloadURL, body: nil)

        case 401:
            byteStream.task.cancel()
            throw redirected ? CanvasAPIError.unauthorizedStrippedRedirect : CanvasAPIError.notAuthenticated

        case 403:
            byteStream.task.cancel()
            // After a cross-origin strip a 403 is an S3 signature failure; on the
            // Canvas host it is usually an expired `verifier` — the caller should
            // refetch file metadata for a fresh URL, never retry this one.
            throw redirected
                ? CanvasAPIError.unauthorizedStrippedRedirect
                : CanvasAPIError.http(status: 403, url: downloadURL, body: nil)

        case 429:
            byteStream.task.cancel()
            throw CanvasAPIError.rateLimited(retryAfter: Self.retryAfter(http))

        default:
            byteStream.task.cancel()
            throw CanvasAPIError.http(status: http.statusCode, url: downloadURL, body: nil)
        }

        // Canvas can answer a dead file link with a 200 + HTML error/login page.
        // But it also mislabels genuine binaries — Office docs in particular,
        // and more so behind a CDN/WAF — as `text/html`. A real file response
        // always carries `Content-Disposition: attachment; filename=…`; an error
        // page never does. Only reject when BOTH signals point at an HTML page.
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?
            .lowercased()
            .split(separator: ";").first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces)
        let hasAttachmentDisposition = (http.value(forHTTPHeaderField: "Content-Disposition") ?? "")
            .lowercased().contains("attachment")
        if contentType == "text/html",
           !hasAttachmentDisposition,
           !["htm", "html", "xhtml"].contains(destination.pathExtension.lowercased()) {
            byteStream.task.cancel()
            throw CanvasAPIError.http(status: http.statusCode,
                                     url: downloadURL,
                                     body: "Canvas returned an HTML page instead of file bytes")
        }

        return try await streamToDisk(byteStream,
                                      http: http,
                                      destination: destination,
                                      redirected: redirected,
                                      progress: progress)
    }

    private func streamToDisk(_ byteStream: URLSession.AsyncBytes,
                              http: HTTPURLResponse,
                              destination: URL,
                              redirected initialRedirected: Bool,
                              progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        let taskID = byteStream.task.taskIdentifier
        let fileManager = FileManager.default
        let partURL = destination.appendingPathExtension("part")

        if fileManager.fileExists(atPath: partURL.path) {
            try? fileManager.removeItem(at: partURL)
        }
        guard fileManager.createFile(atPath: partURL.path, contents: nil) else {
            throw CanvasAPIError.transport(underlying: "Could not create \(partURL.path)")
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: partURL)
        } catch {
            try? fileManager.removeItem(at: partURL)
            throw CanvasAPIError.transport(underlying: error.localizedDescription)
        }

        var hasher = StreamingSHA256()
        var buffer = Data()
        buffer.reserveCapacity(configuration.downloadChunkSize)
        var received: Int64 = 0
        let expectedLength = http.expectedContentLength

        func discardPartial() {
            try? handle.close()
            try? fileManager.removeItem(at: partURL)
        }

        do {
            for try await byte in byteStream {
                buffer.append(byte)
                if buffer.count >= configuration.downloadChunkSize {
                    try handle.write(contentsOf: buffer)
                    hasher.update(buffer)
                    received += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if let progress, expectedLength > 0 {
                        progress(min(1, Double(received) / Double(expectedLength)))
                    }
                    try Task.checkCancellation()
                }
            }
        } catch is CancellationError {
            discardPartial()
            throw CanvasAPIError.cancelled
        } catch let error as CanvasAPIError {
            discardPartial()
            throw error
        } catch let urlError as URLError where urlError.code == .cancelled {
            discardPartial()
            throw CanvasAPIError.cancelled
        } catch {
            discardPartial()
            throw CanvasAPIError.transport(underlying: error.localizedDescription)
        }

        if !buffer.isEmpty {
            do {
                try handle.write(contentsOf: buffer)
            } catch {
                discardPartial()
                throw CanvasAPIError.transport(underlying: error.localizedDescription)
            }
            hasher.update(buffer)
            received += Int64(buffer.count)
        }
        try? handle.close()

        do {
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: partURL)
            } else {
                try fileManager.moveItem(at: partURL, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: partURL)
            throw CanvasAPIError.transport(underlying: "Could not move download into place: \(error.localizedDescription)")
        }

        progress?(1)
        let redirected = initialRedirected || delegate.followedPresignedRedirect(forTaskIdentifier: taskID)
        return DownloadedFile(url: destination,
                              bytes: received,
                              sha256: hasher.hexDigest(),
                              etag: http.value(forHTTPHeaderField: "ETag"),
                              mimeType: http.value(forHTTPHeaderField: "Content-Type") ?? http.mimeType,
                              followedPresignedRedirect: redirected)
    }

    // MARK: Small helpers

    /// `Retry-After` in seconds, clamped to the same 120s ceiling the limiter
    /// applies (a hostile `Retry-After: 86400` must not park a sync for a day).
    private static func retryAfter(_ http: HTTPURLResponse) -> TimeInterval? {
        guard let raw = http.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TokenBucketRateLimiter.parseRetryAfter(raw) else { return nil }
        return min(seconds, 120)
    }

    private static func bodySnippet(_ data: Data, limit: Int = 2048) -> String {
        String(decoding: data.prefix(limit), as: UTF8.self)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }
}

// MARK: - Retry classification

private extension CanvasAPIError {
    var isRetryable: Bool {
        switch self {
        case .rateLimited, .transport:
            return true
        case .http(let status, _, _):
            return (500...599).contains(status)
        case .notAuthenticated, .unauthorizedStrippedRedirect, .decoding, .cancelled, .privateNetwork:
            return false
        }
    }

    var retryAfterHint: TimeInterval? {
        if case .rateLimited(let retryAfter) = self { return retryAfter }
        return nil
    }
}
