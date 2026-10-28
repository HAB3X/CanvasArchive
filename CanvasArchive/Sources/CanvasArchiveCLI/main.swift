import Foundation
import CanvasArchiveCore
import SwiftData

// =============================================================================
// canvasarchive-cli — headless front end over CanvasArchiveCore.
//
//   canvasarchive-cli login [--cookies]     (one time; prompts, stores in Keychain)
//   canvasarchive-cli logout
//   canvasarchive-cli courses
//   canvasarchive-cli sync --archive <dir> [--course <id> ...] [--dry-run]
//                          [--video-height 1080|720|480|360] [--no-compress]
//   canvasarchive-cli compress-videos --archive <dir>
//   canvasarchive-cli studio-download <Studio player link> --course <id> [--out <dir>]
//   canvasarchive-cli studio-launch-probe <course id> <studio launch url>
//
// Credentials, in order of preference (the token never goes on the command line):
//   1. the macOS Keychain, written by `canvasarchive-cli login`
//   2. CANVAS_BASE_URL + CANVAS_TOKEN environment variables
// =============================================================================

struct EnvCredentialStore: CredentialStore {
    let token: String
    func read(account: String) throws -> String { token }
    func save(_ value: String, account: String) throws {}
    func delete(account: String) throws {}
}

struct StderrReporter: SyncProgressReporting {
    func report(_ p: SyncProgress) async {
        let course = p.courseCanvasID.map { " [\($0)]" } ?? ""
        let counts = p.unitsTotal > 0 ? " \(p.unitsCompleted)/\(p.unitsTotal)" : ""
        FileHandle.standardError.write(
            Data("\(p.phase.rawValue)\(course)\(counts) \(p.detail)\n".utf8))
    }
}

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(code)
}

let keychain = KeychainCredentialStore(service: "app.canvasarchive.cli")

/// Reads a line with terminal echo disabled, so the secret is never shown.
/// Not `getpass`: macOS truncates it at 128 characters, and a `canvas_session`
/// cookie is over a thousand.
func readSecret(prompt: String) -> String {
    print(prompt, terminator: "")
    fflush(stdout)
    var original = termios()
    let isTTY = tcgetattr(STDIN_FILENO, &original) == 0
    if isTTY {
        var silent = original
        silent.c_lflag &= ~tcflag_t(ECHO)
        // Canonical mode caps a line at MAX_CANON (1024); read raw bytes instead.
        silent.c_lflag &= ~tcflag_t(ICANON)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &silent)
    }
    defer {
        if isTTY { tcsetattr(STDIN_FILENO, TCSAFLUSH, &original) }
        print("")
    }
    var bytes: [UInt8] = []
    var byte: UInt8 = 0
    while read(STDIN_FILENO, &byte, 1) == 1, byte != UInt8(ascii: "\n"), byte != UInt8(ascii: "\r") {
        bytes.append(byte)
    }
    return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

func makeClient() -> CanvasAPIClient {
    let env = ProcessInfo.processInfo.environment
    let baseString = env["CANVAS_BASE_URL"] ?? (try? keychain.read(account: "base-url"))
    guard let base = baseString, let url = URL(string: base), url.host != nil else {
        fail("no Canvas URL: run `canvasarchive-cli login`, or set CANVAS_BASE_URL")
    }
    let environment = CanvasEnvironment(baseURL: url, keychainAccount: "cli")
    if let token = env["CANVAS_TOKEN"], !token.isEmpty {
        let auth = BearerTokenAuthenticator(store: EnvCredentialStore(token: token), account: "cli")
        return CanvasAPIClient(environment: environment, authenticator: auth)
    }
    if (try? keychain.read(account: "session")) != nil {
        let auth = SessionCookieAuthenticator(store: keychain, account: "session")
        return CanvasAPIClient(environment: environment, authenticator: auth)
    }
    guard (try? keychain.read(account: "token")) != nil else {
        fail("no token: run `canvasarchive-cli login` (or `login --cookies`), or set CANVAS_TOKEN")
    }
    // The authenticator reads the Keychain itself; the token is not held here.
    let auth = BearerTokenAuthenticator(store: keychain, account: "token")
    return CanvasAPIClient(environment: environment, authenticator: auth)
}

let allArgs = Array(CommandLine.arguments.dropFirst())
guard let command = allArgs.first else {
    fail("usage: canvasarchive-cli login | logout | courses | sync --archive <dir> | studio-download <link> --course <id>")
}
let args = Array(allArgs.dropFirst())

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func options(_ name: String) -> [String] {
    var out: [String] = []
    for (i, a) in args.enumerated() where a == name && i + 1 < args.count { out.append(args[i + 1]) }
    return out
}

switch command {

case "login":
    var base = ProcessInfo.processInfo.environment["CANVAS_BASE_URL"] ?? ""
    if base.isEmpty {
        print("Canvas URL (e.g. https://lms.griffith.edu.au): ", terminator: "")
        base = (readLine() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let url: URL
    switch CanvasInstanceURL.parse(base) {
    case .success(let parsed): url = parsed
    case .failure(let problem): fail(problem.message)
    }
    do {
        if args.contains("--cookies") {
            // Browser-session sign-in, for students who can't create an access token:
            // the same `canvas_session` / `_csrf_token` pair the app's Cookies sign-in takes.
            let canvasSession = readSecret(prompt: "canvas_session cookie value (input hidden): ")
            guard !canvasSession.isEmpty else { fail("no canvas_session entered") }
            let csrf = readSecret(prompt: "_csrf_token cookie value (input hidden, Return to skip): ")
            let session = SessionCookieAuthenticator.Session(
                cookies: ["canvas_session": canvasSession].merging(csrf.isEmpty ? [:] : ["_csrf_token": csrf]) { a, _ in a },
                csrfToken: csrf.isEmpty ? nil : csrf)
            try keychain.save(String(decoding: try JSONEncoder().encode(session), as: UTF8.self), account: "session")
            try? keychain.delete(account: "token")
        } else {
            let token = readSecret(prompt: "Canvas access token (input hidden): ")
            guard !token.isEmpty else { fail("no token entered") }
            try keychain.save(token, account: "token")
            try? keychain.delete(account: "session")
        }
        try keychain.save(url.absoluteString, account: "base-url")
    } catch { fail("could not write to the Keychain: \(error)", code: 1) }
    print("Saved to the Keychain. Try: canvasarchive-cli courses")

case "logout":
    try? keychain.delete(account: "token")
    try? keychain.delete(account: "session")
    try? keychain.delete(account: "base-url")
    print("Removed the stored credentials and URL.")

case "courses":
    let api = makeClient()
    do {
        let courses = try await api.all(CanvasRequest.courses(), as: CanvasDTO.Course.self)
        for c in courses { print("\(c.id)\t\(c.name ?? c.courseCode ?? "?")") }
    } catch { fail("\(error)", code: 1) }

case "api-get":
    // api-get <path relative to /api/v1> [--max-bytes N]: read-only diagnostic
    // GET, printing the status and the start of the body.
    guard let path = args.first else { fail("api-get needs a path, e.g. courses/123/quizzes") }
    let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
    let query = parts.count > 1 ? (URLComponents(string: "?" + parts[1])?.queryItems ?? []) : []
    do {
        let (data, resp) = try await makeClient().data(for: CanvasRequest(path: parts[0], query: query))
        let limit = option("--max-bytes").flatMap(Int.init) ?? 4000
        print("HTTP \(resp.statusCode)  final: \(resp.url.map { "\($0.host ?? "")\($0.path)" } ?? "?")")
        print(String(decoding: data.prefix(limit), as: UTF8.self))
    } catch { fail("\(error)", code: 1) }

case "annotated-pdf":
    // annotated-pdf <course id> <assignment id> [--out <dir>]: save the marked-up
    // copy of each file in your submission.
    guard args.count >= 2, let c = Int(args[0]), let a = Int(args[1]) else {
        fail("annotated-pdf needs <course id> <assignment id>")
    }
    let api = makeClient()
    let outDir = URL(fileURLWithPath: option("--out") ?? FileManager.default.currentDirectoryPath, isDirectory: true)
    do {
        let (data, _) = try await api.data(for: CanvasRequest(path: "courses/\(c)/assignments/\(a)/submissions/self"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sub = try decoder.decode(CanvasDTO.Submission.self, from: data)
        for att in sub.attachments ?? [] {
            guard let preview = att.previewURL else { print("no preview for \(att.displayName ?? "?")"); continue }
            let pdf = try await CanvasDocViewer(api: api).annotatedPDF(previewURL: preview)
            let stem = URL(fileURLWithPath: att.displayName ?? "submission").deletingPathExtension().lastPathComponent
            let dest = outDir.appendingPathComponent("\(stem) (marked).pdf")
            try pdf.write(to: dest)
            print("Saved \(dest.path) (\(pdf.count / 1024) KB)")
        }
    } catch { fail("\(error)", code: 1) }

case "sync":
    guard let archivePath = option("--archive") else { fail("--archive <dir> is required") }
    let api = makeClient()
    let layout = ArchiveLayout(root: URL(fileURLWithPath: archivePath, isDirectory: true))
    do {
        try FileManager.default.createDirectory(at: layout.root, withIntermediateDirectories: true)
        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)
        // A new folder gets the same Archive row and offline viewer files the
        // app's "Create Archive" writes; the sync engine requires the row.
        let context = ModelContext(container)
        if try context.fetchCount(FetchDescriptor<Archive>()) == 0 {
            try? layout.installVendorAssets(from: CanvasArchiveCoreResources.bundle)
            let label = layout.root.lastPathComponent
            context.insert(Archive(title: label, canvasBaseURL: api.environment.baseURL.absoluteString,
                                   accountLabel: label))
            try context.save()
        }
        let index = try await FTS5Index(url: layout.searchIndexURL)
        var media = MediaPreferences.default
        if let h = option("--video-height").flatMap(Int.init) { media.maxVideoHeight = h }
        if args.contains("--no-compress") { media.compressVideos = false }
        var ytdlp = media
        ytdlp.ytdlpHelperPath = ProcessInfo.processInfo.environment["YTDLP_PATH"]
        let localizer: any VideoLocalizing = ytdlp.ytdlpHelperPath.map {
            YTDLPVideoLocalizer(helperPath: $0)
        } ?? DisabledVideoLocalizer()
        let pipeline = AssetPipeline(api: api, layout: layout, videoLocalizer: localizer)
        let engine = IncrementalSyncEngine(api: api, pipeline: pipeline, layout: layout,
                                           index: index, container: container,
                                           progress: StderrReporter(), media: ytdlp)

        var ids = options("--course").compactMap(Int.init)
        if ids.isEmpty { ids = try await engine.discoverCourses().compactMap { $0.id.int } }
        let plan = try await engine.plan(courseCanvasIDs: ids)
        print("planned \(plan.plans.count) course(s), \(plan.totalItems) item(s)")
        if args.contains("--dry-run") { exit(0) }
        let summary = try await engine.run(plan: plan, cancellation: SyncCancellationToken())
        print("""
        discovered \(summary.itemsDiscovered), updated \(summary.itemsUpdated), \
        \(summary.bytesDownloaded) bytes, \(summary.requestCount) requests, \
        \(summary.failures.count) failure(s)
        """)
        for f in summary.failures.prefix(25) { print("  failed: \(f)") }
        exit(summary.failures.isEmpty ? 0 : 1)
    } catch { fail("\(error)", code: 1) }

case "compress-videos":
    // compress-videos --archive <dir>: re-encode lecture videos already saved
    // (media/video in every course) the way a sync now does after downloading.
    guard let archivePath = option("--archive") else { fail("--archive <dir> is required") }
    let layout = ArchiveLayout(root: URL(fileURLWithPath: archivePath, isDirectory: true))
    let courseDirs = (try? FileManager.default.contentsOfDirectory(
        at: layout.coursesRoot, includingPropertiesForKeys: nil)) ?? []
    var saved: Int64 = 0
    var failures = 0
    for course in courseDirs.sorted(by: { $0.path < $1.path }) {
        let videoDir = layout.mediaDirectory(forCourseDir: course).appendingPathComponent("video")
        let videos = ((try? FileManager.default.contentsOfDirectory(at: videoDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "mp4" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for video in videos {
            do {
                switch try await VideoCompressor.compress(video) {
                case .compressed(let from, let to):
                    saved += from - to
                    print("compressed  \(video.lastPathComponent): \(from / 1_000_000) → \(to / 1_000_000) MB")
                case .alreadyHEVC:
                    print("already HEVC  \(video.lastPathComponent)")
                case .notWorthIt(let from, let to):
                    print("kept original  \(video.lastPathComponent) (HEVC was \(to / 1_000_000) of \(from / 1_000_000) MB)")
                }
            } catch {
                failures += 1
                print("FAILED  \(video.lastPathComponent): \(error)")
            }
        }
    }
    print("saved \(saved / 1_000_000) MB, \(failures) failure(s)")
    exit(failures == 0 ? 0 : 1)

case "studio-download":
    // studio-download <Studio player link> --course <id> [--out <dir>] [--max-height <px>]
    let parts = args.first.flatMap { URLComponents(string: $0) }
    let segments = parts?.path.split(separator: "/").map(String.init) ?? []
    guard let host = parts?.host, let p = segments.firstIndex(of: "perspective"), p + 1 < segments.count else {
        fail("studio-download needs a Studio player link ending in /perspective/<id>")
    }
    guard let courseID = option("--course").flatMap(Int.init) else {
        fail("--course <id> is required: Studio is opened through one of your courses")
    }
    let perspectiveID = segments[p + 1]
    let outDir = URL(fileURLWithPath: option("--out") ?? FileManager.default.currentDirectoryPath,
                     isDirectory: true)
    do {
        let video = try await CanvasStudioClient(api: makeClient())
            .video(perspectiveID: perspectiveID, courseID: courseID, studioHost: host)
        let maxHeight = option("--max-height").flatMap(Int.init) ?? 1080
        guard let chosen = StudioMediaSources.choose(from: video.sources, maxHeight: maxHeight) else {
            fail(StudioError.noDownloadableSource.message, code: 1)
        }
        let dest = outDir.appendingPathComponent(
            PathSanitizer.component(video.title ?? perspectiveID, maxLength: 100) + ".mp4")
        print("Downloading \"\(video.title ?? perspectiveID)\" (\(chosen.height)p) …")
        try await CanvasStudioClient.download(chosen.url, to: dest)
        print("Saved \(dest.path)")
    } catch let error as StudioError {
        fail(error.message, code: 1)
    } catch {
        fail("\(error)", code: 1)
    }

case "studio-launch-probe":
    guard args.count >= 2 else { fail("studio-launch-probe needs <course id> <studio launch url>") }
    await runStudioLaunchProbe(api: makeClient(), courseID: args[0], launchURL: args[1])

default:
    fail("unknown command '\(command)'")
}
