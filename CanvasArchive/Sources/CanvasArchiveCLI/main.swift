import Foundation
import CanvasArchiveCore

// =============================================================================
// canvasarchive-cli — headless front end over CanvasArchiveCore.
//
//   canvasarchive-cli login                 (one time; prompts, stores in Keychain)
//   canvasarchive-cli logout
//   canvasarchive-cli courses
//   canvasarchive-cli sync --archive <dir> [--course <id> ...] [--dry-run]
//   canvasarchive-cli studio-probe <media-uuid | file-id>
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

/// Reads a line with terminal echo disabled, so the token is never shown.
func readSecret(prompt: String) -> String {
    guard let p = getpass(prompt) else { return "" }
    return String(cString: p).trimmingCharacters(in: .whitespacesAndNewlines)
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
    guard (try? keychain.read(account: "token")) != nil else {
        fail("no token: run `canvasarchive-cli login`, or set CANVAS_TOKEN")
    }
    // The authenticator reads the Keychain itself; the token is not held here.
    let auth = BearerTokenAuthenticator(store: keychain, account: "token")
    return CanvasAPIClient(environment: environment, authenticator: auth)
}

let allArgs = Array(CommandLine.arguments.dropFirst())
guard let command = allArgs.first else {
    fail("usage: canvasarchive-cli login | logout | courses | sync --archive <dir> | studio-probe <id>")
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
    let token = readSecret(prompt: "Canvas access token (input hidden): ")
    guard !token.isEmpty else { fail("no token entered") }
    do {
        try keychain.save(url.absoluteString, account: "base-url")
        try keychain.save(token, account: "token")
    } catch { fail("could not write to the Keychain: \(error)", code: 1) }
    print("Saved to the Keychain. Try: canvasarchive-cli courses")

case "logout":
    try? keychain.delete(account: "token")
    try? keychain.delete(account: "base-url")
    print("Removed the stored token and URL.")

case "courses":
    let api = makeClient()
    do {
        let courses = try await api.all(CanvasRequest.courses(), as: CanvasDTO.Course.self)
        for c in courses { print("\(c.id)\t\(c.name ?? c.courseCode ?? "?")") }
    } catch { fail("\(error)", code: 1) }

case "sync":
    guard let archivePath = option("--archive") else { fail("--archive <dir> is required") }
    let api = makeClient()
    let layout = ArchiveLayout(root: URL(fileURLWithPath: archivePath, isDirectory: true))
    do {
        try FileManager.default.createDirectory(at: layout.root, withIntermediateDirectories: true)
        let container = try CanvasArchiveSchema.container(at: layout.metadataStoreURL)
        let index = try await FTS5Index(url: layout.searchIndexURL)
        let media = MediaPreferences.default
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

case "studio-probe":
    guard let ident = args.first else { fail("studio-probe needs a media uuid or numeric file id") }
    let api = makeClient()
    let base = api.environment.baseURL
    var requests: [(String, CanvasRequest)] = []
    if let fileID = Int(ident) {
        requests.append(("media_attachments/\(fileID)/info",
                         CanvasRequest(absoluteURL: base.appendingPathComponent("media_attachments/\(fileID)/info"))))
        requests.append(("media_attachments/\(fileID)", CanvasRequest(path: "media_attachments/\(fileID)")))
        requests.append(("files/\(fileID)", CanvasRequest(path: "files/\(fileID)")))
        requests.append(("media_attachments/\(fileID)/media_sources",
                         CanvasRequest(absoluteURL: base.appendingPathComponent("media_attachments/\(fileID)/media_sources"))))
    } else {
        requests.append(("media_objects/\(ident)/info",
                         CanvasRequest(absoluteURL: base.appendingPathComponent("media_objects/\(ident)/info"))))
        requests.append(("media_objects/\(ident)?include[]=sources",
                         CanvasRequest(path: "media_objects/\(ident)",
                                       query: [URLQueryItem(name: "include[]", value: "sources")])))
        requests.append(("media_objects/\(ident)/media_sources",
                         CanvasRequest(absoluteURL: base.appendingPathComponent("media_objects/\(ident)/media_sources"))))
    }
    for (label, req) in requests {
        do {
            let (data, resp) = try await api.data(for: req)
            let body = String(decoding: data.prefix(600), as: UTF8.self)
            print("\(resp.statusCode)  \(label)\n    \(body.replacingOccurrences(of: "\n", with: " "))\n")
        } catch {
            print("ERR  \(label)\n    \(error)\n")
        }
    }

default:
    fail("unknown command '\(command)'")
}
