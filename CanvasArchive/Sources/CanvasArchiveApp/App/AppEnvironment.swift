//
//  AppEnvironment.swift
//  CanvasArchiveApp
//
//  The single `@Observable` object every screen reads from. Owns the currently
//  open archive: its `ModelContainer`, its on-disk `ArchiveLayout`, an optional
//  authenticated `CanvasAPIClient`, the full-text index, and the `SyncCoordinator`.
//
//  ── Assumed / shimmed Core surface ───────────────────────────────────────────
//  * `ArchiveLayoutProviding`, `CanvasAPIProviding`, `FullTextIndexing` are real
//    Core protocols — used directly.
//  * The concrete `ArchiveLayout` / `CanvasAPIClient` / `FTS5Index` /
//    `IncrementalSyncEngine` initializers are NOT yet defined, so construction
//    goes through `AppServices` (a struct of factory closures). `.previewStub`
//    wires app-local stand-ins so this target builds and runs today;
//    `.live` is a TODO that will instantiate the Core types.
//  * `AppArchiveLayout` below is a *working* `ArchiveLayoutProviding` — the app
//    can compute real file URLs with it now. Swap for Core's `ArchiveLayout`
//    (same protocol) when it lands.
//

import Foundation
import Observation
import SwiftData
import CanvasArchiveCore

// MARK: - Service factory

/// Dependency-injection seam for the Core subsystems whose initializers are still
/// being written by sibling agents.
struct AppServices: Sendable {
    var makeLayout: @Sendable (_ archiveRoot: URL) -> any ArchiveLayoutProviding
    var makeAPIClient: @Sendable (_ environment: CanvasEnvironment) -> any CanvasAPIProviding
    var makeIndex: @Sendable (_ searchIndexURL: URL) -> any FullTextIndexing
    var makeSyncEngine: @Sendable (_ deps: SyncEngineDependencies) -> any SyncEngineProviding

    struct SyncEngineDependencies: Sendable {
        var api: (any CanvasAPIProviding)?
        var layout: any ArchiveLayoutProviding
        var index: any FullTextIndexing
        var container: ModelContainer
        var reporter: any SyncProgressReporting
    }

    /// App-local stand-ins. Everything conforms to the real protocols; the sync
    /// engine + API client are inert until the Core implementations replace them.
    static let previewStub = AppServices(
        makeLayout: { AppArchiveLayout(root: $0) },
        makeAPIClient: { StubCanvasAPIClient(environment: $0) },
        makeIndex: { StubFullTextIndex(url: $0) },
        makeSyncEngine: { StubSyncEngine(reporter: $0.reporter) }
    )

    /// TODO: point these at `CanvasArchiveCore` once the initializers exist, e.g.
    ///   makeLayout:      { ArchiveLayout(root: $0) }
    ///   makeAPIClient:   { CanvasAPIClient(environment: $0, tokenStore: KeychainTokenStore()) }
    ///   makeIndex:       { FTS5Index(url: $0) }
    ///   makeSyncEngine:  { IncrementalSyncEngine(api: $0.api, layout: $0.layout,
    ///                                            index: $0.index, container: $0.container,
    ///                                            reporter: $0.reporter) }
    /// (with an adapter if `IncrementalSyncEngine` does not adopt `SyncEngineProviding`).
    static let live = previewStub
}

// MARK: - AppEnvironment

enum AppEnvironmentError: LocalizedError {
    case notAnArchive(URL)
    case noArchiveOpen
    case archiveRecordMissing

    var errorDescription: String? {
        switch self {
        case .notAnArchive(let url): "No CanvasArchive metadata store was found in \(url.lastPathComponent)."
        case .noArchiveOpen: "No archive is open."
        case .archiveRecordMissing: "The archive folder has no Archive record."
        }
    }
}

@MainActor
@Observable
final class AppEnvironment {

    // Open archive ---------------------------------------------------------
    private(set) var archiveID: PersistentIdentifier?
    private(set) var archiveTitle: String = ""
    private(set) var canvasBaseURL: URL?
    private(set) var archiveRoot: URL?
    private(set) var modelContainer: ModelContainer?
    private(set) var layout: (any ArchiveLayoutProviding)?
    private(set) var searchIndex: (any FullTextIndexing)?
    private(set) var apiClient: (any CanvasAPIProviding)?
    private(set) var sync: SyncCoordinator?

    /// Surfaced so views can show inline errors without a throwing call site.
    var lastError: String?

    var isArchiveOpen: Bool { modelContainer != nil }
    var isAuthenticated: Bool { apiClient != nil }

    // Collaborators ------------------------------------------------------
    private let services: AppServices
    private let keychain = KeychainTokenStore()
    private var securityScopedRoot: URL?

    private let lastArchiveBookmarkKey = "app.canvasarchive.lastArchiveBookmark"

    init(services: AppServices = .previewStub) {
        self.services = services
    }

    // MARK: Archive lifecycle

    /// Open an existing archive folder (must already contain a metadata store).
    func openArchive(at folder: URL) throws {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if !scoped { /* not scoped (e.g. app container) — fine */ } }

        let layout = services.makeLayout(folder)
        guard FileManager.default.fileExists(atPath: layout.metadataStoreURL.path) else {
            if scoped { folder.stopAccessingSecurityScopedResource() }
            throw AppEnvironmentError.notAnArchive(folder)
        }

        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)
        let context = ModelContext(container)
        guard let archive = try context.fetch(FetchDescriptor<Archive>()).first else {
            if scoped { folder.stopAccessingSecurityScopedResource() }
            throw AppEnvironmentError.archiveRecordMissing
        }

        adopt(container: container, layout: layout, archive: archive, root: folder, scoped: scoped)
        persistLastArchiveBookmark(for: folder)
        restoreSessionIfPossible(account: archive.id.uuidString)
    }

    /// Create a brand-new archive rooted at `exportDir`.
    func createArchive(baseURL: URL, label: String, exportDir: URL) throws {
        let scoped = exportDir.startAccessingSecurityScopedResource()
        let layout = services.makeLayout(exportDir)

        // Scaffold the folder skeleton.
        let fm = FileManager.default
        for dir in [layout.root,
                    layout.metadataStoreURL.deletingLastPathComponent(),
                    layout.vendorDirectory,
                    layout.root.appending(path: "courses", directoryHint: .isDirectory)] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // TODO: copy the vendored KaTeX/MathJax + viewer chrome from
        // `Bundle.module` of CanvasArchiveCore into `layout.vendorDirectory`.

        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)
        let context = ModelContext(container)
        let archive = Archive(title: label,
                              canvasBaseURL: baseURL.absoluteString,
                              accountLabel: label)
        #if os(macOS)
        archive.exportBookmark = try? exportDir.bookmarkData(options: [.withSecurityScope],
                                                             includingResourceValuesForKeys: nil,
                                                             relativeTo: nil)
        #else
        archive.exportBookmark = try? exportDir.bookmarkData(includingResourceValuesForKeys: nil,
                                                             relativeTo: nil)
        #endif
        context.insert(archive)
        try context.save()

        adopt(container: container, layout: layout, archive: archive, root: exportDir, scoped: scoped)
        persistLastArchiveBookmark(for: exportDir)
    }

    /// Re-open whatever archive was open last launch, if the bookmark resolves.
    func restoreLastArchive() {
        guard modelContainer == nil,
              let data = UserDefaults.standard.data(forKey: lastArchiveBookmarkKey)
        else { return }
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: options,
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale)
        else { return }
        do { try openArchive(at: url) }
        catch { lastError = error.localizedDescription }
    }

    func closeArchive() {
        if let root = securityScopedRoot { root.stopAccessingSecurityScopedResource() }
        securityScopedRoot = nil
        archiveID = nil
        archiveTitle = ""
        canvasBaseURL = nil
        archiveRoot = nil
        modelContainer = nil
        layout = nil
        searchIndex = nil
        apiClient = nil
        sync = nil
    }

    // MARK: Authentication

    /// Store a Canvas Personal Access Token in the Keychain and bring up the API
    /// client. The token itself is never held in memory beyond this call or
    /// persisted in SwiftData.
    ///
    /// TODO: `KeychainTokenStore` calls are synchronous; move to a detached task
    /// if they ever prompt for biometrics on a slow path.
    func signIn(token: String, baseURL: URL, requireBiometrics: Bool) throws {
        guard let account = currentAccountKey() else { throw AppEnvironmentError.noArchiveOpen }
        try keychain.save(token: token, account: account, requireBiometrics: requireBiometrics)

        if let archive = currentArchiveRecord(), archive.canvasBaseURL != baseURL.absoluteString {
            archive.canvasBaseURL = baseURL.absoluteString
            try? modelContainer?.mainContext.save()
            canvasBaseURL = baseURL
        }

        let env = CanvasEnvironment(baseURL: baseURL, keychainAccount: account)
        apiClient = services.makeAPIClient(env)
        rebuildSyncStack()
    }

    func signOut() {
        if let account = currentAccountKey() { try? keychain.deleteToken(account: account) }
        apiClient = nil
        rebuildSyncStack()
    }

    // MARK: File resolution

    /// Absolute URL for an archive-root-relative POSIX path (as stored on models
    /// in `localPath` / `LocalAsset.relativePath`).
    func url(forRelativePath relativePath: String) -> URL? {
        guard let root = archiveRoot else { return nil }
        return root.appending(path: relativePath, directoryHint: .notDirectory)
    }

    func currentArchiveRecord() -> Archive? {
        guard let archiveID, let container = modelContainer else { return nil }
        return container.mainContext.model(for: archiveID) as? Archive
    }

    // MARK: Private

    private func adopt(container: ModelContainer,
                       layout: any ArchiveLayoutProviding,
                       archive: Archive,
                       root: URL,
                       scoped: Bool) {
        if let previous = securityScopedRoot, previous != root {
            previous.stopAccessingSecurityScopedResource()
        }
        securityScopedRoot = scoped ? root : nil

        self.modelContainer = container
        self.layout = layout
        self.archiveRoot = root
        self.archiveID = archive.persistentModelID
        self.archiveTitle = archive.title
        self.canvasBaseURL = URL(string: archive.canvasBaseURL)
        self.searchIndex = services.makeIndex(layout.searchIndexURL)
        rebuildSyncStack()
    }

    private func rebuildSyncStack() {
        guard let layout, let index = searchIndex, let container = modelContainer else {
            sync = nil
            return
        }
        let services = self.services
        let api = self.apiClient
        // The coordinator builds the engine with *itself* as the progress reporter.
        sync = SyncCoordinator { reporter in
            services.makeSyncEngine(.init(api: api,
                                          layout: layout,
                                          index: index,
                                          container: container,
                                          reporter: reporter))
        }
    }

    private func currentAccountKey() -> String? {
        currentArchiveRecord()?.id.uuidString
    }

    private func restoreSessionIfPossible(account: String) {
        // A silent probe: try to read the token. If it is ACL-gated this may
        // prompt — acceptable on explicit "open archive", but a future refinement
        // is a non-prompting existence check + lazy unlock on first API use.
        guard let token = try? keychain.readToken(account: account), !token.isEmpty,
              let base = canvasBaseURL else { return }
        let env = CanvasEnvironment(baseURL: base, keychainAccount: account)
        apiClient = services.makeAPIClient(env)
        rebuildSyncStack()
    }

    private func persistLastArchiveBookmark(for url: URL) {
        #if os(macOS)
        let data = try? url.bookmarkData(options: [.withSecurityScope],
                                         includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        let data = try? url.bookmarkData(includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
        if let data { UserDefaults.standard.set(data, forKey: lastArchiveBookmarkKey) }
    }
}

// MARK: - Working ArchiveLayout (app-local, protocol-complete)

/// A concrete `ArchiveLayoutProviding` the app can use immediately. Layout choices
/// (folder names) are best-effort and should be reconciled with Core's real
/// `ArchiveLayout` when it lands — the protocol surface is identical so it is a
/// drop-in replacement.
struct AppArchiveLayout: ArchiveLayoutProviding {
    let root: URL

    private func slug(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: "-_"))
        return String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    func courseDirectory(courseCode: String, canvasID: Int) -> URL {
        root.appending(path: "courses/\(slug(courseCode))-\(canvasID)", directoryHint: .isDirectory)
    }
    func filesDirectory(forCourseDir dir: URL) -> URL {
        dir.appending(path: "files", directoryHint: .isDirectory)
    }
    func pagesDirectory(forCourseDir dir: URL) -> URL {
        dir.appending(path: "pages", directoryHint: .isDirectory)
    }
    func mediaDirectory(forCourseDir dir: URL) -> URL {
        dir.appending(path: "media", directoryHint: .isDirectory)
    }
    func htmlDirectory(forCourseDir dir: URL, section: ArchiveHTMLSection) -> URL {
        dir.appending(path: "html/\(section.rawValue)", directoryHint: .isDirectory)
    }
    var vendorDirectory: URL { root.appending(path: "vendor", directoryHint: .isDirectory) }
    var metadataStoreURL: URL {
        root.appending(path: "index/metadata.store", directoryHint: .notDirectory)
    }
    var searchIndexURL: URL {
        root.appending(path: "index/search.sqlite3", directoryHint: .notDirectory)
    }
    func relativePath(for url: URL) -> String {
        let target = url.standardizedFileURL.pathComponents
        let base = root.standardizedFileURL.pathComponents
        guard target.count >= base.count, Array(target.prefix(base.count)) == base else {
            return url.lastPathComponent
        }
        return target.dropFirst(base.count).joined(separator: "/")
    }
}

// MARK: - Inert stand-ins (replace with Core implementations)

/// API client that reports "not authenticated" for every call but carries a
/// valid `environment`. Lets auth-gated UI render truthfully before
/// `CanvasAPIClient` exists.
final class StubCanvasAPIClient: CanvasAPIProviding, Sendable {
    let environment: CanvasEnvironment
    init(environment: CanvasEnvironment) { self.environment = environment }

    var rateLimit: RateLimitSnapshot { get async { RateLimitSnapshot() } }

    func page<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> CanvasPage<T> {
        throw CanvasAPIError.notAuthenticated
    }
    func all<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> [T] {
        throw CanvasAPIError.notAuthenticated
    }
    func data(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        throw CanvasAPIError.notAuthenticated
    }
    func downloadFile(canvasFileID: Int, downloadURL: URL, into destination: URL,
                      expectedETag: String?, progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        throw CanvasAPIError.notAuthenticated
    }
}

/// Empty search index. `search` always returns `[]`; writes are accepted and
/// dropped so the sync pipeline can call it without special-casing.
actor StubFullTextIndex: FullTextIndexing {
    init(url: URL) {}
    func upsert(_ documents: [IndexDocument]) async throws {}
    func delete(ids: [String]) async throws {}
    func search(_ query: String, courseCanvasID: Int?, limit: Int) async throws -> [SearchHit] { [] }
    func rebuild() async throws {}
}

/// Sync engine that discovers nothing and completes instantly. Keeps the whole
/// sync UI navigable before `IncrementalSyncEngine` exists.
actor StubSyncEngine: SyncEngineProviding {
    private let reporter: any SyncProgressReporting
    init(reporter: any SyncProgressReporting) { self.reporter = reporter }

    func discoverCourses() async throws -> [DiscoveredCourse] { [] }

    func plan(courseCanvasIDs: [Int]) async throws -> SyncPlan {
        SyncPlan(courseCanvasIDs: courseCanvasIDs,
                 lines: courseCanvasIDs.map {
                     SyncPlan.Line(courseCanvasID: $0, courseName: "Course \($0)",
                                   newItems: 0, updatedItems: 0, assetCount: 0, estimatedBytes: 0)
                 },
                 totalNewItems: 0, totalUpdatedItems: 0, totalAssets: 0, estimatedBytes: 0)
    }

    func run(plan: SyncPlan, cancellation: SyncCancellationToken) async throws -> SyncRunResult {
        let started = Date()
        await reporter.report(SyncProgress(phase: .done, detail: "Stub engine — nothing to do"))
        return SyncRunResult(startedAt: started, finishedAt: Date(),
                             itemsDiscovered: 0, itemsUpdated: 0, bytesDownloaded: 0,
                             requestCount: 0, failureCount: 0,
                             wasCancelled: cancellation.isCancelled)
    }
}
