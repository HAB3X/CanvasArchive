import Foundation

// =============================================================================
// CoreContracts.swift
//
// Stable protocol + value-type surface that the subsystems build against so they
// can be developed and tested independently. Concrete conformances:
//
//   CanvasAPIProviding   -> Networking/CanvasAPIClient.swift
//   AssetPipelining      -> Assets/AssetPipeline.swift   (actor)
//   ArchiveLayoutProviding -> Storage/ArchiveLayout.swift
//   FullTextIndexing     -> Search/FTS5Index.swift
//   SyncProgressReporting -> provided by the app / CLI
// =============================================================================

// MARK: - Networking contract

/// A single decoded page plus the pagination cursor pulled from the `Link` header.
public struct CanvasPage<T: Sendable>: Sendable {
    public var items: [T]
    public var nextURL: URL?
    public var lastURL: URL?
    public var currentURL: URL
    public init(items: [T], nextURL: URL?, lastURL: URL?, currentURL: URL) {
        self.items = items; self.nextURL = nextURL; self.lastURL = lastURL; self.currentURL = currentURL
    }
}

/// Observed rate-limit state from Canvas response headers.
public struct RateLimitSnapshot: Sendable, Equatable {
    public var remaining: Double?      // X-Rate-Limit-Remaining (bucket units)
    public var lastRequestCost: Double? // X-Request-Cost
    public var retryAfter: TimeInterval? // Retry-After (seconds), when 403/429
    public var observedAt: Date
    /// Requests sent to Canvas since the client was created (every API call
    /// and file download passes the limiter's `willSend`).
    public var requestsSent: Int
    public init(remaining: Double? = nil, lastRequestCost: Double? = nil,
                retryAfter: TimeInterval? = nil, observedAt: Date = .now, requestsSent: Int = 0) {
        self.remaining = remaining; self.lastRequestCost = lastRequestCost
        self.retryAfter = retryAfter; self.observedAt = observedAt
        self.requestsSent = requestsSent
    }
}

public enum CanvasAPIError: Error, Sendable {
    case notAuthenticated
    case http(status: Int, url: URL, body: String?)
    case rateLimited(retryAfter: TimeInterval?)
    case unauthorizedStrippedRedirect          // 401 even after auth header sent
    case decoding(underlying: String, url: URL)
    case transport(underlying: String)
    case cancelled
    /// A link outside Canvas resolves to a private address (NetworkAddressGuard).
    case privateNetwork(host: String, address: String)
}
extension CanvasAPIError: LocalizedError {
    public var errorDescription: String? {
        if case .privateNetwork(let host, let address) = self {
            return "Not saved: \(host) is on a private network (\(address)), not the internet."
        }
        return nil   // the other cases keep their default descriptions
    }
}

extension CanvasAPIError {
    /// Whether a 401 body says the sign-in is no good (an expired session,
    /// a bad or expired token) rather than "this area is hidden from you".
    /// Canvas uses 401 for both; see MidSyncSignOutTests.
    public static func saysSignedOut(_ body: Data) -> Bool {
        let text = String(decoding: body.prefix(4000), as: UTF8.self).lowercased()
        return text.contains("unauthenticated") || text.contains("access token")
    }
}


/// A GET request description resolved against the Canvas API root.
public struct CanvasRequest: Sendable {
    public var path: String                       // "courses/123/modules"
    public var query: [URLQueryItem]              // include[]=, per_page=, etc.
    public var absoluteURL: URL?                  // set when following a Link header
    public init(path: String = "", query: [URLQueryItem] = [], absoluteURL: URL? = nil) {
        self.path = path; self.query = query; self.absoluteURL = absoluteURL
    }
    public static func courses() -> CanvasRequest {
        CanvasRequest(path: "courses", query: [
            .init(name: "include[]", value: "syllabus_body"),
            .init(name: "include[]", value: "term"),
            .init(name: "include[]", value: "course_image"),
            .init(name: "include[]", value: "public_description"),
            .init(name: "include[]", value: "account"),
            .init(name: "state[]", value: "available"),
            .init(name: "state[]", value: "completed"),
            .init(name: "per_page", value: "100")
        ])
    }
}

public protocol CanvasAPIProviding: Sendable {
    var environment: CanvasEnvironment { get }
    var rateLimit: RateLimitSnapshot { get async }

    /// Fetch and decode exactly one page, surfacing the `Link` header cursor.
    func page<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> CanvasPage<T>

    /// Follow `rel="next"` until exhausted, honoring throttle + backoff between hops.
    func all<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> [T]

    /// Raw bytes for a JSON/HTML endpoint (used for syllabus, single pages).
    func data(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse)

    /// Download a Canvas file, stripping `Authorization` on cross-origin (S3/CDN)
    /// redirects. `into` is the final on-disk destination.
    func downloadFile(canvasFileID: Int,
                      downloadURL: URL,
                      into destination: URL,
                      expectedETag: String?,
                      progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile

    /// Unauthenticated GET for a public / pre-signed asset URL — an
    /// `<img src>` a Canvas body points straight at an Instructure S3 bucket
    /// or CloudFront distribution. Sends NO `Authorization` header (a Canvas
    /// bearer token makes S3 answer `400 SignatureDoesNotMatch`). Redirects
    /// are followed normally. Has a default implementation.
    func fetchRemoteAsset(_ url: URL) async throws -> (Data, HTTPURLResponse)

    /// `data(for:)` for an optional extra service (New Quizzes), whose refusal
    /// must not count as Canvas signing the student out. Has a default.
    func optionalData(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse)
}

public extension CanvasAPIProviding {
    func optionalData(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }

    func fetchRemoteAsset(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        try await RemoteAssetFetch.fetch(url)
    }
}

/// The unauthenticated GET behind `fetchRemoteAsset`, refusing private
/// addresses before the request and on every redirect.
public enum RemoteAssetFetch {
    public static func fetch(_ url: URL,
                             lookup: @escaping NetworkAddressGuard.Lookup = NetworkAddressGuard.resolve,
                             configuration: URLSessionConfiguration = .ephemeral) async throws -> (Data, HTTPURLResponse) {
        if let host = url.host(), let address = NetworkAddressGuard.nonPublicAddress(of: host, lookup: lookup) {
            throw CanvasAPIError.privateNetwork(host: host, address: address)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let redirects = PrivateRedirectGuard(lookup: lookup)
        let session = URLSession(configuration: configuration, delegate: redirects, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch let e as URLError where e.code == .cancelled {
            throw CanvasAPIError.cancelled
        } catch {
            throw CanvasAPIError.transport(underlying: error.localizedDescription)
        }
        if let host = redirects.blockedHost {
            throw CanvasAPIError.privateNetwork(host: host, address: NetworkAddressGuard.nonPublicAddress(of: host, lookup: lookup) ?? "?")
        }
        guard let http = resp as? HTTPURLResponse else {
            throw CanvasAPIError.transport(underlying: "non-HTTP response for \(url.absoluteString)")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CanvasAPIError.http(status: http.statusCode, url: url, body: nil)
        }
        return (data, http)
    }
}

public struct DownloadedFile: Sendable {
    public var url: URL
    public var bytes: Int64
    public var sha256: String
    public var etag: String?
    public var mimeType: String?
    public var followedPresignedRedirect: Bool
    public init(url: URL, bytes: Int64, sha256: String, etag: String?, mimeType: String?,
               followedPresignedRedirect: Bool) {
        self.url = url; self.bytes = bytes; self.sha256 = sha256; self.etag = etag
        self.mimeType = mimeType; self.followedPresignedRedirect = followedPresignedRedirect
    }
}

// MARK: - Storage contract

public protocol ArchiveLayoutProviding: Sendable {
    /// Absolute root of the archive on disk (inside a security-scoped resource).
    var root: URL { get }

    func courseDirectory(courseCode: String, canvasID: Int) -> URL
    func filesDirectory(forCourseDir dir: URL) -> URL
    func pagesDirectory(forCourseDir dir: URL) -> URL
    func mediaDirectory(forCourseDir dir: URL) -> URL
    func htmlDirectory(forCourseDir dir: URL, section: ArchiveHTMLSection) -> URL

    /// Vendored KaTeX/MathJax + viewer chrome, copied once per archive.
    var vendorDirectory: URL { get }
    var metadataStoreURL: URL { get }
    var searchIndexURL: URL { get }

    /// archive-root-relative POSIX path for a URL inside `root`.
    func relativePath(for url: URL) -> String
}

public extension ArchiveLayoutProviding {
    /// `<root>/courses` — parent of every per-course directory.
    var coursesRoot: URL { root.appendingPathComponent("courses", isDirectory: true) }
}

public enum ArchiveHTMLSection: String, Sendable {
    case syllabus, pages, assignments, announcements, discussions, quizzes, calendar, groups, links
}

// MARK: - Asset pipeline contract

public enum MediaRewriteOutcome: Sendable, Equatable {
    case keptRemoteEmbed(url: URL)
    case localizedVideo(relativePath: String)
    case placeholderCard(vendor: String, relativePath: String?)
    case rewrittenAssetLink(relativePath: String)
    case failed(reason: String)
}

/// Result of localizing one HTML body: rewritten HTML + everything discovered.
public struct HTMLLocalizationResult: Sendable {
    public var html: String
    public var assetRefs: [DiscoveredAssetRef]
    public var mediaOutcomes: [MediaRewriteOutcome]
    public init(html: String, assetRefs: [DiscoveredAssetRef], mediaOutcomes: [MediaRewriteOutcome]) {
        self.html = html; self.assetRefs = assetRefs; self.mediaOutcomes = mediaOutcomes
    }
}

public struct DiscoveredAssetRef: Sendable, Hashable {
    public enum Kind: String, Sendable {
        case image, file, stylesheet, script, media, canvasObjectReference
        /// A link the rewriter already repointed at another archived
        /// record's own local copy (a page/assignment/discussion/
        /// announcement/module-item cross-reference) — that record's own
        /// sync step is what writes its file. This ref exists only so the
        /// resolver has something to return; it must never be handed to the
        /// generic asset downloader, which would fetch `originalURL` (the
        /// Canvas JSON API endpoint the link's `data-api-endpoint` carries)
        /// and overwrite the real localized HTML with raw API JSON.
        case internalDocumentLink
        /// The marker's annotated copy of a submitted file, fetched through
        /// Canvas DocViewer (`CanvasDocViewer`); `originalURL` is the file's
        /// absolute `preview_url`.
        case annotatedPDF
    }
    public var kind: Kind
    public var originalURL: String              // as written in the source HTML
    public var canvasFileID: Int?              // parsed from /files/:id/... when present
    public var plannedRelativePath: String     // where the rewriter pointed the tag
    public init(kind: Kind, originalURL: String, canvasFileID: Int?, plannedRelativePath: String) {
        self.kind = kind; self.originalURL = originalURL
        self.canvasFileID = canvasFileID; self.plannedRelativePath = plannedRelativePath
    }
}

public protocol AssetPipelining: Sendable {
    /// Localize one HTML fragment/body. `baseCourseID` resolves relative links.
    /// `fileIndex` maps Canvas file ids to their real name/folder so a
    /// `/files/:id` link in the body is repointed at `files/<folder>/<name.ext>`
    /// (routable by the viewer) rather than an extension-less `files/by-id/<id>`.
    func localize(html: String,
                  baseCourseID: Int,
                  destinationHTMLDir: URL,
                  media: MediaPreferences,
                  fileIndex: [Int: FileNameHint]) async throws -> HTMLLocalizationResult

    /// Download a batch of discovered file references concurrently (bounded).
    func fetchAssets(_ refs: [DiscoveredAssetRef],
                     courseID: Int,
                     into courseDir: URL) async -> [String: Result<DownloadedFile, CanvasAPIError>]

    /// Save the Canvas Studio video behind `launchURL` under `courseDir`;
    /// returns its course-relative path, or why it couldn't be saved.
    /// `saveAudio`: also keep Studio's audio-only copy beside it.
    func localizeStudioVideo(courseID: Int, launchURL: URL, mediaID: String, title: String?,
                             courseDir: URL, maxHeight: Int, saveAudio: Bool,
                             transcribe: Bool) async -> Result<String, StudioError>
}

// MARK: - Search contract

public struct SearchHit: Sendable, Identifiable {
    public var id: String                       // "page:slug" / "assignment:123"
    public var courseCanvasID: Int
    public var kind: String                     // "page" | "assignment" | "announcement" | "file" | "moduleItem"
    public var title: String
    public var snippet: String                  // FTS5 snippet() with <b> highlights
    public var rank: Double
    public var deepLinkPath: String             // archive-relative HTML/asset to open
    public init(id: String, courseCanvasID: Int, kind: String, title: String,
                snippet: String, rank: Double, deepLinkPath: String) {
        self.id = id; self.courseCanvasID = courseCanvasID; self.kind = kind
        self.title = title; self.snippet = snippet; self.rank = rank; self.deepLinkPath = deepLinkPath
    }
}

public struct IndexDocument: Sendable {
    public var id: String
    public var courseCanvasID: Int
    public var kind: String
    public var title: String
    public var body: String                     // plain text, HTML already stripped
    public var deepLinkPath: String
    public init(id: String, courseCanvasID: Int, kind: String, title: String,
                body: String, deepLinkPath: String) {
        self.id = id; self.courseCanvasID = courseCanvasID; self.kind = kind
        self.title = title; self.body = body; self.deepLinkPath = deepLinkPath
    }
}

public protocol FullTextIndexing: Sendable {
    func upsert(_ documents: [IndexDocument]) async throws
    func delete(ids: [String]) async throws
    func search(_ query: String, courseCanvasID: Int?, limit: Int) async throws -> [SearchHit]
    func rebuild() async throws
    /// Every indexed `doc_id` starting with `prefix`.
    func indexedIDs(withPrefix prefix: String) async throws -> Set<String>
}

// MARK: - Progress reporting

public struct SyncProgress: Sendable {
    public enum Phase: String, Sendable {
        case discovering, fetchingMetadata, localizingHTML, downloadingAssets
        case localizingVideos, indexing, exporting, done
    }
    public var phase: Phase
    public var courseCanvasID: Int?
    public var unitsCompleted: Int
    public var unitsTotal: Int
    public var detail: String
    public var bytesDownloaded: Int64
    public init(phase: Phase, courseCanvasID: Int? = nil, unitsCompleted: Int = 0,
                unitsTotal: Int = 0, detail: String = "", bytesDownloaded: Int64 = 0) {
        self.phase = phase; self.courseCanvasID = courseCanvasID
        self.unitsCompleted = unitsCompleted; self.unitsTotal = unitsTotal
        self.detail = detail; self.bytesDownloaded = bytesDownloaded
    }
}

public protocol SyncProgressReporting: Sendable {
    func report(_ progress: SyncProgress) async
}
