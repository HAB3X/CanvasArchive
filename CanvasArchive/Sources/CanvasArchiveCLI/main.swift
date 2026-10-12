import Foundation
import CanvasArchiveCore

// =============================================================================
// canvasarchive-cli — headless front end over CanvasArchiveCore.
//
//   canvasarchive-cli courses
//   canvasarchive-cli sync --archive <dir> [--course <id> ...] [--dry-run]
//   canvasarchive-cli studio-probe <media-uuid | file-id>
//
// Environment (the token never goes on the command line):
//   CANVAS_BASE_URL   e.g. https://lms.griffith.edu.au
//   CANVAS_TOKEN      a Canvas Personal Access Token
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

func makeClient() -> CanvasAPIClient {
    let env = ProcessInfo.processInfo.environment
    guard let base = env["CANVAS_BASE_URL"], let url = URL(string: base), url.host != nil else {
        fail("set CANVAS_BASE_URL (e.g. https://lms.example.edu)")
    }
    guard let token = env["CANVAS_TOKEN"], !token.isEmpty else {
        fail("set CANVAS_TOKEN to a Canvas personal access token")
    }
    let environment = CanvasEnvironment(baseURL: url, keychainAccount: "cli")
    let auth = BearerTokenAuthenticator(store: EnvCredentialStore(token: token), account: "cli")
    return CanvasAPIClient(environment: environment, authenticator: auth)
}

let allArgs = Array(CommandLine.arguments.dropFirst())
guard let command = allArgs.first else {
    fail("usage: canvasarchive-cli courses | sync --archive <dir> | studio-probe <id>")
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
