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
//    wires app-local stand-ins for previews and tests; `.live` instantiates the
//    real Core types.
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
    var makeAPIClient: @Sendable (_ environment: CanvasEnvironment, _ authenticator: any CanvasAuthenticator) -> any CanvasAPIProviding
    var makeIndex: @Sendable (_ searchIndexURL: URL) async -> any FullTextIndexing
    var makeSyncEngine: @Sendable (_ deps: SyncEngineDependencies) -> any SyncEngineProviding

    struct SyncEngineDependencies: Sendable {
        var api: (any CanvasAPIProviding)?
        var layout: any ArchiveLayoutProviding
        var index: any FullTextIndexing
        var container: ModelContainer
        var reporter: any SyncProgressReporting
        var mediaPreferences: MediaPreferences = .default
    }

    /// App-local stand-ins. Everything conforms to the real protocols; the sync
    /// engine is inert until `IncrementalSyncEngine` is wired in here.
    static let previewStub = AppServices(
        makeLayout: { AppArchiveLayout(root: $0) },
        makeAPIClient: { environment, _ in StubCanvasAPIClient(environment: environment) },
        makeIndex: { url in StubFullTextIndex(url: url) },
        makeSyncEngine: { StubSyncEngine(reporter: $0.reporter) }
    )

    /// The real Canvas stack: `CanvasAPIClient` (whichever `CanvasAuthenticator`
    /// `AppEnvironment.signIn` built — Bearer PAT or captured session cookies),
    /// Core's `ArchiveLayout`, `AssetPipeline`, `IncrementalSyncEngine` — actual
    /// content sync (modules/pages/files/downloads persisted into SwiftData) —
    /// and `FTS5Index` for real full-text search. `CoreSyncEngineAdapter`
    /// bridges the engine's Core-shaped `plan`/`run` to the
    /// `SyncEngineProviding` surface the app's `SyncCoordinator` drives.
    /// `FTS5Index.init` can throw (a corrupt/locked SQLite file); fall back to
    /// the inert stub rather than leaving the archive unopenable — sync still
    /// works, only in-app search is affected.
    static let live = AppServices(
        makeLayout: { ArchiveLayout(root: $0) },
        makeAPIClient: { environment, authenticator in
            CanvasAPIClient(environment: environment, authenticator: authenticator)
        },
        makeIndex: liveIndex,
        makeSyncEngine: liveSyncEngine
    )

    private static func liveIndex(url: URL) async -> any FullTextIndexing {
        if let real = try? await FTS5Index(url: url) { return real }
        return StubFullTextIndex(url: url)
    }

    private static func liveSyncEngine(_ deps: SyncEngineDependencies) -> any SyncEngineProviding {
        guard let api = deps.api else {
            return StubSyncEngine(reporter: deps.reporter)   // not signed in yet
        }
        let pipeline = AssetPipeline(api: api, layout: deps.layout, videoLocalizer: videoLocalizer(for: deps))
        let engine = IncrementalSyncEngine(api: api,
                                           pipeline: pipeline,
                                           layout: deps.layout,
                                           index: deps.index,
                                           container: deps.container,
                                           progress: deps.reporter,
                                           media: deps.mediaPreferences)
        return CoreSyncEngineAdapter(engine: engine)
    }

    /// YouTube and lecture-capture download runs the `yt-dlp` chosen in
    /// Settings ▸ Media, else one installed on this Mac; with neither, video
    /// links stay links.
    private static func videoLocalizer(for deps: SyncEngineDependencies) -> any VideoLocalizing {
        #if os(macOS)
        guard let path = deps.mediaPreferences.ytdlpHelperPath.flatMap({ $0.isEmpty ? nil : $0 })
                ?? YTDLPVideoLocalizer.installedHelper() else {
            return DisabledVideoLocalizer()
        }
        return YTDLPVideoLocalizer(helperPath: path)
        #else
        return DisabledVideoLocalizer()
        #endif
    }
}

/// Which credential kind is on file for an account — persisted (UserDefaults,
/// not Keychain: it names a slot, it isn't a secret) so `restoreSessionIfPossible`
/// knows whether to rebuild a `BearerTokenAuthenticator` or a
/// `SessionCookieAuthenticator` without probing both Keychain services.
enum AuthMode: String, Sendable {
    case bearerToken
    case sessionCookies
}

// MARK: - AppEnvironment

enum AppEnvironmentError: LocalizedError {
    case notAnArchive(URL)
    case noArchiveOpen
    case archiveRecordMissing
    case emptyCookiePaste

    var errorDescription: String? {
        switch self {
        case .notAnArchive(let url): "No CanvasArchive metadata store was found in \(url.lastPathComponent)."
        case .noArchiveOpen: "No archive is open."
        case .archiveRecordMissing: "The archive folder has no Archive record."
        case .emptyCookiePaste: "That didn't look like a Cookie header — paste the full value copied from your browser's dev tools (\"name=value; name=value; …\")."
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
    /// Background HEVC pass over saved lecture videos, started after each sync.
    let compression = VideoCompressionService()
    private(set) var searchIndex: (any FullTextIndexing)?
    private(set) var apiClient: (any CanvasAPIProviding)?
    private(set) var sync: SyncCoordinator?

    /// Set after the launch-time credential probe (`restoreSessionIfPossible`)
    /// gets an auth failure back from Canvas — the stored token/cookies are
    /// there, but Canvas no longer accepts them. Drives the "please
    /// re-authenticate" prompt.
    private(set) var credentialNeedsAttention = false

    /// Surfaced so views can show inline errors without a throwing call site.
    var lastError: String?

    /// The last update check worth telling the person about; drives an alert.
    var updateResult: UpdateCheck.Result?

    /// Quietly (at launch) only a newer release is shown; asked for, every answer is.
    func checkForUpdate(quiet: Bool) async {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let result = await UpdateCheck.check(current: current)
        if !quiet || result.state == .newer { updateResult = result }
    }

    /// What the guided setup asks for once the new archive's window shows.
    enum AfterSetup: Sendable { case chooseCourses, signInAnotherWay }
    private var afterSetup: AfterSetup?
    func requestAfterSetup(_ step: AfterSetup) { afterSetup = step }
    func takeAfterSetup() -> AfterSetup? {
        defer { afterSetup = nil }
        return afterSetup
    }

    var isArchiveOpen: Bool { modelContainer != nil }
    var isAuthenticated: Bool { apiClient != nil }

    // Collaborators ------------------------------------------------------
    private let services: AppServices
    private let keychain = KeychainTokenStore()
    private let cookieStore = KeychainCredentialStore(service: "app.canvasarchive.cookies")
    private var securityScopedRoot: URL?

    private let lastArchiveBookmarkKey = "app.canvasarchive.lastArchiveBookmark"
    private func authModeKey(for account: String) -> String { "app.canvasarchive.authMode.\(account)" }

    init(services: AppServices = .live) {
        self.services = services
    }

    // MARK: Archive lifecycle

    /// Open an existing archive folder (must already contain a metadata store).
    func openArchive(at folder: URL) async throws {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if !scoped { /* not scoped (e.g. app container) — fine */ } }

        let layout = services.makeLayout(folder)
        guard FileManager.default.fileExists(atPath: layout.metadataStoreURL.path) else {
            if scoped { folder.stopAccessingSecurityScopedResource() }
            throw AppEnvironmentError.notAnArchive(folder)
        }
        // Idempotent (checks `.vendor-version`) — catches an archive created
        // before vendor install was wired in, or a pinned-version bump.
        if let realLayout = layout as? ArchiveLayout {
            try? realLayout.installVendorAssets(from: CanvasArchiveCoreResources.bundle)
        }

        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)
        let context = ModelContext(container)
        guard let archive = try context.fetch(FetchDescriptor<Archive>()).first else {
            if scoped { folder.stopAccessingSecurityScopedResource() }
            throw AppEnvironmentError.archiveRecordMissing
        }

        await adopt(container: container, layout: layout, archive: archive, root: folder, scoped: scoped)
        persistLastArchiveBookmark(for: folder)
        restoreSessionIfPossible(account: archive.id.uuidString)
    }

    /// Create a brand-new archive rooted at `exportDir`.
    func createArchive(baseURL: URL, label: String, exportDir: URL) async throws {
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
        // Offline KaTeX/MathJax + viewer chrome, so exported pages render math
        // and navigate correctly with zero network access. Best-effort: a
        // missing/stale vendor payload shouldn't block creating the archive.
        if let realLayout = layout as? ArchiveLayout {
            try? realLayout.installVendorAssets(from: CanvasArchiveCoreResources.bundle)
        }

        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)
        let context = ModelContext(container)
        let archive = Archive(title: label,
                              canvasBaseURL: baseURL.absoluteString,
                              accountLabel: label)
        archive.exportBookmark = try? ArchiveFolderLink.make(for: exportDir)
        context.insert(archive)
        try context.save()

        await adopt(container: container, layout: layout, archive: archive, root: exportDir, scoped: scoped)
        persistLastArchiveBookmark(for: exportDir)
    }

    /// Re-open whatever archive was open last launch. If it can't be found the
    /// welcome screen says why (`lastError`) instead of looking brand new.
    func restoreLastArchive() async {
        guard modelContainer == nil,
              let data = UserDefaults.standard.data(forKey: lastArchiveBookmarkKey)
        else { return }
        do {
            let link = try ArchiveFolderLink.resolve(data)
            try await openArchive(at: link.folder)   // saves a fresh link
        } catch {
            lastError = error.localizedDescription
        }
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
    /// The Keychain write is a single, user-initiated call (not a hot path), so
    /// it stays synchronous; reads are serialized behind `BearerTokenAuthenticator`.
    func signIn(token: String, baseURL: URL, requireBiometrics: Bool) throws {
        guard let account = currentAccountKey() else { throw AppEnvironmentError.noArchiveOpen }
        try keychain.save(token: token, account: account, requireBiometrics: requireBiometrics)
        try? cookieStore.delete(account: account)   // clear any stale session from a prior cookie sign-in
        UserDefaults.standard.set(AuthMode.bearerToken.rawValue, forKey: authModeKey(for: account))

        adoptBaseURLIfNeeded(baseURL)
        let environment = CanvasEnvironment(baseURL: baseURL, keychainAccount: account)
        let authenticator = BearerTokenAuthenticator(store: KeychainCredentialStore(service: "app.canvasarchive.token"),
                                                     account: account)
        apiClient = services.makeAPIClient(environment, authenticator)
        rebuildSyncStack()
    }

    /// Sign in with a captured browser session instead of a Personal Access
    /// Token — for institutions where a student can't self-issue one.
    /// `rawCookieHeader` is whatever was copied from the browser's dev tools
    /// (`"canvas_session=...; _csrf_token=...; ..."`); `csrfToken` overrides
    /// the `_csrf_token` cookie value if Canvas ever needs a distinct one.
    /// Stored in the Keychain as a JSON blob, same access-control posture as
    /// the PAT path — never held anywhere else.
    func signIn(rawCookieHeader: String, csrfToken: String?, baseURL: URL, requireBiometrics: Bool) throws {
        guard let account = currentAccountKey() else { throw AppEnvironmentError.noArchiveOpen }
        let session = SessionCookieAuthenticator.Session(rawCookieHeader: rawCookieHeader, csrfToken: csrfToken)
        guard !session.cookies.isEmpty else { throw AppEnvironmentError.emptyCookiePaste }

        let encoded = try JSONEncoder().encode(session)
        try cookieStore.save(String(decoding: encoded, as: UTF8.self), account: account)
        try? keychain.deleteToken(account: account)   // clear any stale PAT from a prior token sign-in
        UserDefaults.standard.set(AuthMode.sessionCookies.rawValue, forKey: authModeKey(for: account))

        adoptBaseURLIfNeeded(baseURL)
        let environment = CanvasEnvironment(baseURL: baseURL, keychainAccount: account)
        let authenticator = SessionCookieAuthenticator(store: cookieStore, account: account)
        apiClient = services.makeAPIClient(environment, authenticator)
        rebuildSyncStack()
    }

    /// After a sign-in through the Canvas window: a 120-day token when Canvas
    /// allows it (a browser session lasts about a day), else the session.
    /// Returns when the sign-in runs out, when a token was made.
    @discardableResult
    func signInFromBrowser(cookieHeader: String, baseURL: URL) async throws -> String? {
        guard let account = currentAccountKey() else { throw AppEnvironmentError.noArchiveOpen }
        if let long = await LongSignIn.request(baseURL: baseURL, cookieHeader: cookieHeader) {
            try signIn(token: long.token, baseURL: baseURL, requireBiometrics: false)
            UserDefaults.standard.set(long.tokenID, forKey: longSignInIDKey(for: account))
            UserDefaults.standard.set(long.expiresAt, forKey: longSignInExpiryKey(for: account))
            return long.expiresAt
        }
        try signIn(rawCookieHeader: cookieHeader, csrfToken: nil, baseURL: baseURL, requireBiometrics: false)
        UserDefaults.standard.removeObject(forKey: longSignInIDKey(for: account))
        UserDefaults.standard.removeObject(forKey: longSignInExpiryKey(for: account))
        return nil
    }

    /// When the 120-day sign-in runs out, if the app made one.
    var longSignInExpiry: String? {
        currentAccountKey().flatMap { UserDefaults.standard.string(forKey: longSignInExpiryKey(for: $0)) }
    }

    private func longSignInIDKey(for account: String) -> String { "app.canvasarchive.longSignInID.\(account)" }
    private func longSignInExpiryKey(for account: String) -> String { "app.canvasarchive.longSignInExpiry.\(account)" }

    func signOut() {
        if let account = currentAccountKey() {
            // The app's own 120-day token: remove it from the Canvas account too.
            if let id = UserDefaults.standard.object(forKey: longSignInIDKey(for: account)) as? Int,
               let token = try? keychain.readToken(account: account), let base = canvasBaseURL {
                Task { await LongSignIn.revoke(baseURL: base, token: token, tokenID: id) }
            }
            UserDefaults.standard.removeObject(forKey: longSignInIDKey(for: account))
            UserDefaults.standard.removeObject(forKey: longSignInExpiryKey(for: account))
            try? keychain.deleteToken(account: account)
            try? cookieStore.delete(account: account)
            UserDefaults.standard.removeObject(forKey: authModeKey(for: account))
        }
        apiClient = nil
        credentialNeedsAttention = false
        rebuildSyncStack()
    }

    /// Dismiss the "please re-authenticate" prompt — called whether the user
    /// acts on it (opens Settings) or just dismisses it. It reappears on the
    /// next launch-time probe if the credential is still bad.
    func acknowledgeCredentialWarning() {
        credentialNeedsAttention = false
    }

    // MARK: Re-authenticate prefill

    /// Which credential kind is currently on file, so "Re-authenticate…" can
    /// open the matching tab instead of always defaulting to Access Token.
    func currentAuthMode() -> AuthMode? {
        guard let account = currentAccountKey() else { return nil }
        return UserDefaults.standard.string(forKey: authModeKey(for: account)).flatMap(AuthMode.init(rawValue:))
    }

    /// The PAT currently in the Keychain for this archive's account, if any —
    /// read back so "Re-authenticate…" can show what's already there instead
    /// of a blank field. Never leaves this process; same Keychain item
    /// `signIn(token:...)` writes.
    func currentStoredToken() -> String? {
        guard let account = currentAccountKey() else { return nil }
        return try? keychain.readToken(account: account)
    }

    /// The session cookies currently in the Keychain for this archive's
    /// account, if any — same purpose as `currentStoredToken()` for the
    /// cookie sign-in path.
    func currentStoredCookieSession() -> SessionCookieAuthenticator.Session? {
        guard let account = currentAccountKey(),
              let raw = try? cookieStore.read(account: account),
              let data = raw.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(SessionCookieAuthenticator.Session.self, from: data)
    }

    // MARK: Credential validation

    /// Cheap authenticated probe (current user) run after the launch-time
    /// session restore. A `401`/expired-credential error flips
    /// `credentialNeedsAttention` so the UI can prompt the user to update it;
    /// any other failure (offline, Canvas hiccup, rate limit) is left alone —
    /// only an actual auth rejection should trigger a "please re-sign-in" nag.
    private func validateStoredCredential() async {
        guard let apiClient else { return }
        do {
            _ = try await apiClient.data(for: CanvasRequest(path: "users/self"))
            credentialNeedsAttention = false
        } catch CanvasAPIError.notAuthenticated, CanvasAPIError.unauthorizedStrippedRedirect {
            credentialNeedsAttention = true
        } catch {
            // Network/rate-limit/etc. — not evidence the credential itself is bad.
        }
    }

    private func adoptBaseURLIfNeeded(_ baseURL: URL) {
        if let archive = currentArchiveRecord(), archive.canvasBaseURL != baseURL.absoluteString {
            archive.canvasBaseURL = baseURL.absoluteString
            try? modelContainer?.mainContext.save()
            canvasBaseURL = baseURL
        }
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
                       scoped: Bool) async {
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
        self.searchIndex = await services.makeIndex(layout.searchIndexURL)
        rebuildSyncStack()
    }

    private func rebuildSyncStack() {
        compression.cancel()
        guard let layout, let index = searchIndex, let container = modelContainer else {
            sync = nil
            return
        }
        let services = self.services
        let api = self.apiClient
        let media = currentArchiveRecord()?.mediaPreferences ?? .default
        // The coordinator builds the engine with *itself* as the progress reporter.
        sync = SyncCoordinator { reporter in
            services.makeSyncEngine(.init(api: api,
                                          layout: layout,
                                          index: index,
                                          container: container,
                                          reporter: reporter,
                                          mediaPreferences: media))
        }
        sync?.onSyncFinished = { [weak self] in
            // Read at finish time: the download dialog may have changed it.
            guard let self else { return }
            let prefs = self.currentArchiveRecord()?.mediaPreferences ?? .default
            if prefs.officePDFCopies, let soffice = OfficePDFCopies.findSOffice() {
                let root = layout.coursesRoot
                Task.detached(priority: .utility) { OfficePDFCopies.makeCopies(coursesRoot: root, soffice: soffice) }
            }
            guard prefs.compressVideos else { return }
            self.compression.start(layout: layout)
        }
    }

    private func currentAccountKey() -> String? {
        currentArchiveRecord()?.id.uuidString
    }

    private func restoreSessionIfPossible(account: String) {
        // A silent probe: try to read the credential. If it is ACL-gated this
        // may prompt — acceptable on explicit "open archive", but a future
        // refinement is a non-prompting existence check + lazy unlock on
        // first API use.
        guard let base = canvasBaseURL else { return }
        let mode = UserDefaults.standard.string(forKey: authModeKey(for: account))
            .flatMap(AuthMode.init(rawValue:)) ?? .bearerToken

        let authenticator: any CanvasAuthenticator
        switch mode {
        case .bearerToken:
            guard let token = try? keychain.readToken(account: account), !token.isEmpty else { return }
            authenticator = BearerTokenAuthenticator(store: KeychainCredentialStore(service: "app.canvasarchive.token"),
                                                     account: account)
        case .sessionCookies:
            guard (try? cookieStore.read(account: account)) != nil else { return }
            authenticator = SessionCookieAuthenticator(store: cookieStore, account: account)
        }

        let environment = CanvasEnvironment(baseURL: base, keychainAccount: account)
        apiClient = services.makeAPIClient(environment, authenticator)
        rebuildSyncStack()
        Task { await validateStoredCredential() }
    }

    private func persistLastArchiveBookmark(for url: URL) {
        do {
            UserDefaults.standard.set(try ArchiveFolderLink.make(for: url), forKey: lastArchiveBookmarkKey)
        } catch {
            lastError = "CanvasArchive couldn't remember this archive for next time: \(error.localizedDescription)"
        }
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
    func indexedIDs(withPrefix prefix: String) async throws -> Set<String> { [] }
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

    func run(plan: SyncPlan, cancellation: SyncCancellationToken,
             media: MediaPreferences?) async throws -> SyncRunResult {
        let started = Date()
        await reporter.report(SyncProgress(phase: .done, detail: "Stub engine — nothing to do"))
        return SyncRunResult(startedAt: started, finishedAt: Date(),
                             itemsDiscovered: 0, itemsUpdated: 0, bytesDownloaded: 0,
                             requestCount: 0, failureCount: 0,
                             wasCancelled: cancellation.isCancelled)
    }

    func verifyOnDisk() async throws -> Int { 0 }
}

/// Bridges the real `IncrementalSyncEngine` (Core-shaped `plan`/`run`,
/// `CanvasDTO.Course` discovery, its own `SyncCancellationToken` type) to the
/// app-layer `SyncEngineProviding` surface `SyncCoordinator` drives.
///
/// `plan()` and `run()` are necessarily sequential on one adapter instance —
/// `run` re-executes the Core `SyncPlanSummary` `plan()` produced (its own
/// `generatedAt`/staleness check needs the exact object, not a
/// reconstruction), stashed in `lastCorePlan`. That matches how
/// `SyncCoordinator` actually drives this: build a plan, then run *that*
/// plan, one at a time, never interleaved across two in-flight plans.
actor CoreSyncEngineAdapter: SyncEngineProviding {
    private let engine: IncrementalSyncEngine
    private var lastCorePlan: CanvasArchiveCore.SyncPlanSummary?

    init(engine: IncrementalSyncEngine) {
        self.engine = engine
    }

    func discoverCourses() async throws -> [DiscoveredCourse] {
        let courses = try await engine.discoverCourses()
        return courses.map { dto in
            DiscoveredCourse(canvasID: dto.id.int,
                             name: dto.name ?? "Untitled Course",
                             courseCode: dto.courseCode ?? "",
                             term: dto.term?.name,
                             isOrganisation: CourseKind.isOrganisation(accountName: dto.account?.name,
                                                                       courseCode: dto.courseCode ?? ""))
        }
    }

    func plan(courseCanvasIDs: [Int]) async throws -> SyncPlan {
        let corePlan = try await engine.plan(courseCanvasIDs: courseCanvasIDs)
        lastCorePlan = corePlan
        return SyncPlan(
            courseCanvasIDs: corePlan.courseCanvasIDs,
            lines: corePlan.plans.map { coursePlan in
                SyncPlan.Line(courseCanvasID: coursePlan.courseCanvasID,
                              courseName: coursePlan.courseName,
                              newItems: coursePlan.items.filter { $0.action == .create }.count,
                              updatedItems: coursePlan.items.filter { $0.action == .updateRevision }.count,
                              assetCount: coursePlan.newAssetCount + coursePlan.updatedAssetCount,
                              estimatedBytes: coursePlan.downloadEstimate)
            },
            totalNewItems: corePlan.items(.create),
            totalUpdatedItems: corePlan.items(.updateRevision),
            totalAssets: corePlan.plans.reduce(0) { $0 + $1.newAssetCount + $1.updatedAssetCount },
            estimatedBytes: corePlan.totalDownloadsEstimate)
    }

    func run(plan: SyncPlan, cancellation: SyncCancellationToken,
             media: MediaPreferences?) async throws -> SyncRunResult {
        guard let corePlan = lastCorePlan, corePlan.courseCanvasIDs == plan.courseCanvasIDs else {
            throw SyncError.planRejected(reason: "no matching plan on hand — call plan(courseCanvasIDs:) again")
        }
        lastCorePlan = nil

        // Bridge the app's poll-based cancellation flag onto Core's own
        // `SyncCancellationToken` type (same shape, different module — the
        // engine's `init` requires its own type, not the app's).
        let coreToken = CanvasArchiveCore.SyncCancellationToken()
        let bridge = Task {
            while !cancellation.isCancelled {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(200))
            }
            coreToken.cancel()
        }
        defer { bridge.cancel() }

        let summary = try await engine.run(plan: corePlan, cancellation: coreToken,
                                           options: RunOptions(media: media))
        return SyncRunResult(startedAt: summary.startedAt,
                             finishedAt: summary.finishedAt,
                             itemsDiscovered: summary.itemsDiscovered,
                             itemsUpdated: summary.itemsUpdated,
                             bytesDownloaded: summary.bytesDownloaded,
                             requestCount: summary.requestCount,
                             failureCount: summary.failures.count,
                             unavailableCount: summary.unavailable.count,
                             keptEdits: summary.keptEdits.map(\.message),
                             wasCancelled: summary.wasCancelled)
    }

    @discardableResult
    func verifyOnDisk() async throws -> Int {
        try await engine.verifyOnDisk()
    }
}
