import Testing
import Foundation
@testable import CanvasArchiveCore

// Response shapes mirror the live Griffith run of 2026-10-28 (field names and
// nesting only; every id, token and URL here is made up).

/// Answers Canvas API calls from a closure; nothing else is exercised.
fileprivate struct FakeCanvasAPI: CanvasAPIProviding {
    let respond: @Sendable (CanvasRequest) -> (Int, String)
    var environment: CanvasEnvironment {
        CanvasEnvironment(baseURL: URL(string: "https://lms.example.edu")!, keychainAccount: "test")
    }
    var rateLimit: RateLimitSnapshot { get async { RateLimitSnapshot(observedAt: Date()) } }
    func page<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> CanvasPage<T> {
        throw CanvasAPIError.transport(underlying: "unused in this test")
    }
    func all<T: Decodable & Sendable>(_ request: CanvasRequest, as type: T.Type) async throws -> [T] {
        throw CanvasAPIError.transport(underlying: "unused in this test")
    }
    func data(for request: CanvasRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = respond(request)
        let url = URL(string: "https://lms.example.edu/api/v1/\(request.path)")!
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    func downloadFile(canvasFileID: Int, downloadURL: URL, into destination: URL, expectedETag: String?,
                      progress: (@Sendable (Double) -> Void)?) async throws -> DownloadedFile {
        throw CanvasAPIError.transport(underlying: "unused in this test")
    }
}

/// Counts calls from a `@Sendable` closure.
fileprivate final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}

/// Records every Studio-side request so the test can check headers.
fileprivate actor RequestLog {
    var requests: [URLRequest] = []
    func add(_ r: URLRequest) { requests.append(r) }
}

@Suite("Canvas Studio client")
struct CanvasStudioClientTests {

    static let launch = URL(string: "https://studio.example.com/lti/launch?custom_arc_media_id=m-1&custom_arc_display_download=true")!

    static let launchForm = """
    <form action="https://studio.example.com/lti/launch" method="POST">
    <input type="hidden" name="oauth_signature" value="a+b/c=">
    <input type="hidden" name="custom_arc_media_id" value="m-1">
    </form>
    """

    /// `toolPage`: what the Canvas page hosting the tool answers (the backup
    /// route when the one-time launch is refused); nil = 404.
    fileprivate static func canvas(launchStatus: Int = 200, toolPage: String? = nil) -> FakeCanvasAPI {
        FakeCanvasAPI { req in
            if let page = req.absoluteURL {
                #expect(page.path() == "/courses/42/external_tools/retrieve")
                #expect(URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?
                    .first(where: { $0.name == "url" })?.value == launch.absoluteString)
                return toolPage.map { (200, "<html><body>\($0)<iframe name=\"tool_content\"></iframe></body></html>") } ?? (404, "")
            }
            #expect(req.path == "courses/42/external_tools/sessionless_launch")
            #expect(req.query.first(where: { $0.name == "url" })?.value == launch.absoluteString)
            return (launchStatus, #"{"id":1,"name":"Studio","url":"https://lms.example.edu/courses/42/external_tools/sessionless_launch?verifier=v"}"#)
        }
    }

    fileprivate static func studio(log: RequestLog, sources: String) -> CanvasStudioClient.HTTP {
        { request in
            await log.add(request)
            let url = request.url!
            func reply(_ status: Int, _ body: String, at: URL? = nil) -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: at ?? url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            switch (request.httpMethod ?? "GET", url.host ?? "", url.path) {
            case ("GET", "lms.example.edu", _):
                return reply(200, launchForm)
            case ("POST", "studio.example.com", "/lti/launch"):
                return reply(200, "<html></html>",
                             at: URL(string: "https://studio.example.com/lti-app/bare-embed/m-1?lti_params=P1")!)
            case ("GET", _, "/api/lti/launch_params"):
                return reply(200, #"{"launch_type":"bare_embed","session":{"user":{"id":7},"token":"T"}}"#)
            case ("GET", _, "/api/media_management/media/m-1/lti_perspective"):
                return reply(200, #"{"perspective_id":"p-9"}"#)
            case ("GET", _, "/api/media_management/perspectives/p-9"):
                return reply(200, #"{"perspective":{"media":{"id":"24616","title":"Week 1","sources":\#(sources)}}}"#)
            case ("GET", _, "/api/media_management/media/24616/caption_files"):
                // Shape seen live on griffith-prod.instructuremedia.com (2026-10-29).
                return reply(200, #"""
                {"caption_files":[
                 {"id":"5134","url":"/api/media_management/caption_files/g-24616","srclang":"en","label":"English",
                  "kind":"captions","subtitle_format":"srt","status":"generated","is_empty":"0"},
                 {"id":"5135","url":"/api/media_management/caption_files/g-2","srclang":"fr","label":"French",
                  "kind":"captions","subtitle_format":"srt","status":"processing","is_empty":"0"}]}
                """#)
            default:
                return reply(404, "")
            }
        }
    }

    static let fourSources = """
    [{"definition":"highest","mime_type":"video/mp4","download_url":"https://cdn.example.com/h.mp4","metadata":{"height":1080}},
     {"definition":"high","mime_type":"video/mp4","download_url":"https://cdn.example.com/m.mp4","metadata":{"height":720}},
     {"definition":"standard","mime_type":"video/mp4","download_url":"https://cdn.example.com/s.mp4","metadata":{"height":480}},
     {"definition":"low","mime_type":"audio/mp4","download_url":"https://cdn.example.com/a.m4a","metadata":{"height":0}}]
    """

    @Test("Walks launch → Studio session → perspective and returns the video renditions")
    func happyPath() async throws {
        let log = RequestLog()
        let video = try await CanvasStudioClient(api: Self.canvas(), http: Self.studio(log: log, sources: Self.fourSources))
            .video(courseID: 42, launchURL: Self.launch)
        #expect(video.title == "Week 1")
        #expect(video.sources.map(\.height) == [1080, 720, 480])   // audio-only skipped
        #expect(StudioMediaSources.choose(from: video.sources, maxHeight: 720)?.url.lastPathComponent == "m.mp4")
        // Finished caption tracks only, with Studio-relative URLs made absolute.
        #expect(try video.captions.get() == [StudioCaption(
            language: "en", label: "English", format: "srt",
            url: URL(string: "https://studio.example.com/api/media_management/caption_files/g-24616")!)])

        let requests = await log.requests
        // The LTI form is posted with every field, reserved characters escaped.
        let post = try #require(requests.first { $0.httpMethod == "POST" })
        #expect(String(decoding: post.httpBody ?? Data(), as: UTF8.self)
            == "oauth_signature=a%2Bb%2Fc%3D&custom_arc_media_id=m-1")
        // Studio API calls carry Studio's own auth, never a Canvas credential.
        let perspective = try #require(requests.first { $0.url?.path == "/api/media_management/perspectives/p-9" })
        #expect(perspective.value(forHTTPHeaderField: "Authorization") == #"Bearer user_id="7", token="T""#)
        #expect(perspective.value(forHTTPHeaderField: "X-Lti-Params") == "P1")
    }

    @Test("When Canvas refuses the one-time launch, the tool page a browser opens gets the video")
    func backupRoute() async throws {
        let log = RequestLog()
        let video = try await CanvasStudioClient(api: Self.canvas(launchStatus: 401, toolPage: Self.launchForm),
                                                 http: Self.studio(log: log, sources: Self.fourSources))
            .video(courseID: 42, launchURL: Self.launch)
        #expect(video.title == "Week 1")
        #expect(!video.sources.isEmpty)
    }

    @Test("A refused launch and a source-less video fail with a reason, not silently")
    func failures() async {
        let log = RequestLog()
        await #expect(throws: StudioError.launchRefused(401)) {
            try await CanvasStudioClient(api: Self.canvas(launchStatus: 401),
                                         http: Self.studio(log: log, sources: Self.fourSources))
                .video(courseID: 42, launchURL: Self.launch)
        }
        await #expect(throws: StudioError.noDownloadableSource) {
            try await CanvasStudioClient(api: Self.canvas(), http: Self.studio(log: log, sources: "[]"))
                .video(courseID: 42, launchURL: Self.launch)
        }
    }

    @Test("A Studio module item and a page embed resolve to the same launch")
    func moduleItemLaunch() throws {
        let launch = "https://school.instructuremedia.com/lti/launch?custom_arc_media_id=m-1"
        let moduleURL = "https://lms.example.edu/courses/42/external_tools/retrieve?display=borderless&url="
            + launch.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let fromModule = try #require(YouTubeAndMediaDetector.studioLaunch(from: moduleURL))
        #expect(fromModule.url.absoluteString == launch)
        #expect(fromModule.mediaID == "m-1")
        #expect(YouTubeAndMediaDetector.studioLaunch(from: "https://lms.example.edu/courses/42/external_tools/retrieve?url=https%3A%2F%2Fgradescope.com%2Fx") == nil)
    }

    @Test("A saved Studio module item plays the local video instead of linking out")
    func moduleStubPlaysVideo() {
        let html = ModuleItemStub.html(kind: "ExternalTool", title: "Week 1", contentID: nil, pageSlug: nil,
                                       externalURL: "https://lms.example.edu/x", fileIndex: [:],
                                       localVideo: "media/video/Week 1-abc.mp4")
        #expect(html.contains(#"<video controls"#))
        #expect(html.contains(#"src="../../media/video/Week%201-abc.mp4""#))
        #expect(!html.contains("Open in browser"))
    }

    @Test("A page saved by an older localizer or other media settings is rewritten even when Canvas reports no change")
    func olderLocalizerRewrites() {
        let media = MediaPreferences.default
        let current = "abc" + IncrementalSyncEngine.localizerKey(media)
        #expect(IncrementalSyncEngine.savedWithCurrentLocalizer(current, media: media))
        #expect(!IncrementalSyncEngine.savedWithCurrentLocalizer("abc:r2", media: media))
        #expect(!IncrementalSyncEngine.savedWithCurrentLocalizer("abc", media: media))
        #expect(!IncrementalSyncEngine.savedWithCurrentLocalizer(nil, media: media))
        var youtube = media
        youtube.youtube = media.youtube == .downloadAndLocalize ? .embedLinkOnly : .downloadAndLocalize
        #expect(!IncrementalSyncEngine.savedWithCurrentLocalizer(current, media: youtube))
        #expect(!IncrementalSyncEngine.savedWithCurrentLocalizer(current + IncrementalSyncEngine.retryMarker, media: media))
        var quality = media
        quality.maxVideoHeight = 360   // doesn't change a page's HTML
        #expect(IncrementalSyncEngine.savedWithCurrentLocalizer(current, media: quality))
    }

    @Test("A YouTube video embedded on two pages is downloaded once")
    func youTubeDownloadedOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yt-\(UUID().uuidString)")
        let pages = root.appendingPathComponent("courses/X-1/pages")
        try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let localizer = CountingVideoLocalizer()
        let api = Self.canvas()
        let pipeline = AssetPipeline(api: api, layout: ArchiveLayout(root: root), videoLocalizer: localizer)
        var media = MediaPreferences.default
        media.youtube = .downloadAndLocalize
        let embed = #"<iframe src="https://www.youtube.com/embed/dQw4w9WgXcQ"></iframe>"#
        for _ in 0..<2 {
            let result = try await pipeline.localize(html: embed, baseCourseID: 1, destinationHTMLDir: pages, media: media)
            #expect(result.html.contains(#"<video controls preload="metadata" src="../media/video/dQw4w9WgXcQ.mp4">"#))
        }
        #expect(await localizer.calls == 1)
    }

    @Test("A video recorded in the Canvas editor gets its captions, fetched once")
    func editorVideoCaptions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tracks-\(UUID().uuidString)")
        let pages = root.appendingPathComponent("courses/X-1/pages")
        try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let calls = CallCounter()
        let api = FakeCanvasAPI { request in
            guard request.path == "media_attachments/77/media_tracks" else { return (404, "{}") }
            calls.add()
            return (200, #"""
            [{"locale":"en","content":"1\r\n00:00:01,000 --> 00:00:02,000\r\nHello there\r\n"},
             {"locale":"en","content":"WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nA second English track"},
             {"locale":"fr","content":"  "}, {"content":"WEBVTT"}]
            """#)
        }
        let pipeline = AssetPipeline(api: api, layout: ArchiveLayout(root: root))
        let page = #"<iframe src="/media_attachments_iframe/77?type=video&embedded=true"></iframe>"#
        let index = [77: FileNameHint(displayName: "Recording.mp4")]
        for _ in 0..<2 {
            let result = try await pipeline.localize(html: page, baseCourseID: 1, destinationHTMLDir: pages,
                                                     media: .default, fileIndex: index)
            #expect(result.html.contains(#"src="../files/Recording.mp4""#))
            #expect(result.html.contains(#"<track kind="captions" src="../files/Recording.en.vtt" srclang="en""#))
            #expect(result.html.contains("Hello there"))
            #expect(!result.html.contains("Recording.fr.vtt"))
        }
        #expect(calls.count == 1)
        let vtt = try String(contentsOf: root.appendingPathComponent("courses/X-1/files/Recording.en.vtt"), encoding: .utf8)
        #expect(vtt.hasPrefix("WEBVTT") && vtt.contains("00:00:01.000 --> 00:00:02.000"))
    }

    @Test("A saved video plays with its caption tracks, and its transcript sits beneath it")
    func captionedVideo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("captions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("media/video"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = "media/video/Week 1-abc.mp4"
        let srt = "1\r\n00:00:01,000 --> 00:00:03,500\r\nWelcome to <i>week one</i>.\r\n\r\n2\r\n00:00:04,000 --> 00:00:06,000\r\nToday: regression & dummies.\r\n"
        let vtt = Captions.webVTT(from: srt, format: "srt")
        #expect(vtt.hasPrefix("WEBVTT\n\n"))
        #expect(vtt.contains("00:00:01.000 --> 00:00:03.500"))
        let captionPath = Captions.path(forVideo: video, language: "en")
        #expect(captionPath == "media/video/Week 1-abc.en.vtt")
        try Data(vtt.utf8).write(to: dir.appendingPathComponent(captionPath))
        // The video's marker and other videos' tracks aren't mistaken for its captions.
        try Data().write(to: dir.appendingPathComponent(Captions.checkedMarker(forVideo: video)))
        try Data("WEBVTT\n".utf8).write(to: dir.appendingPathComponent("media/video/Week 10-xyz.en.vtt"))

        #expect(Captions.cues(fromWebVTT: vtt) == [
            Captions.Cue(start: 1, end: 3.5, text: "Welcome to week one."),
            Captions.Cue(start: 4, end: 6, text: "Today: regression & dummies.")])
        #expect(Captions.seconds("01:02:03.500") == 3723.5)
        #expect(Captions.cues(fromWebVTT: "WEBVTT\n\n1\nnot a time --> x\nHello\n").isEmpty)
        #expect(Captions.files(besideVideo: dir.appendingPathComponent(video)).map(\.language) == ["en"])

        let saved = Captions.saved(forVideo: video, courseDir: dir)
        #expect(saved.map(\.path) == [captionPath])
        #expect(saved.first?.label == "English")
        #expect(saved.first?.transcript == "Welcome to week one. Today: regression & dummies.")

        let html = ModuleItemStub.html(kind: "ExternalTool", title: "Week 1", contentID: nil, pageSlug: nil,
                                       externalURL: "https://lms.example.edu/x", fileIndex: [:],
                                       localVideo: video, captions: saved)
        #expect(html.contains(#"<track kind="captions" src="../../media/video/Week%201-abc.en.vtt" srclang="en" label="English" default>"#))
        #expect(html.contains("Today: regression &amp; dummies."))
    }

    @Test("A Studio video's file name is stable per media id")
    func stablePath() {
        let a = AssetPipeline.studioVideoPath(mediaID: "m-1", title: "Week 1")
        #expect(a == AssetPipeline.studioVideoPath(mediaID: "m-1", title: "Week 1"))
        #expect(a != AssetPipeline.studioVideoPath(mediaID: "m-2", title: "Week 1"))
        #expect(a.hasPrefix("media/video/") && a.hasSuffix(".mp4"))
    }
}

/// Writes a stand-in video and counts how often it was asked to.
private actor CountingVideoLocalizer: VideoLocalizing {
    private(set) var calls = 0
    func localize(sourceURL: URL, into destination: URL, maxHeight: Int) async throws -> DownloadedFile {
        calls += 1
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("VIDEO".utf8).write(to: destination)
        return DownloadedFile(url: destination, bytes: 5, sha256: "", etag: nil, mimeType: "video/mp4",
                              followedPresignedRedirect: false)
    }
}

@Suite("Audio-only lecture copies")
struct LectureAudioTests {
    @Test("Studio's audio rendition is found; video renditions aren't mistaken for it")
    func findsAudio() {
        let sources: [[String: Any]] = [
            ["mime_type": "video/mp4", "download_url": "https://cdn.example.com/m.mp4", "metadata": ["height": 720]],
            ["mime_type": "audio/mp4", "download_url": "https://cdn.example.com/a.m4a", "metadata": ["height": 0]],
        ]
        #expect(StudioMediaSources.audio(perspectiveSources: sources) == URL(string: "https://cdn.example.com/a.m4a"))
        #expect(StudioMediaSources.audio(perspectiveSources: [sources[0]]) == nil)
    }

    @Test("The lecture page links the audio copy beside the video")
    func linksAudio() {
        let html = Captions.videoElement(video: "media/video/Week 1-ab.mp4", captions: [], prefix: "../",
                                         audio: "media/video/Week 1-ab.m4a")
        #expect(html.contains(#"<a href="../media/video/Week%201-ab.m4a">Listen to the audio only</a>"#))
        #expect(!Captions.videoElement(video: "v.mp4", captions: [], prefix: "../").contains("audio only"))
    }
}
