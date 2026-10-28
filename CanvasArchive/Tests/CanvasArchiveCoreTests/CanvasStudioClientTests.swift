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

/// Records every Studio-side request so the test can check headers.
fileprivate actor RequestLog {
    var requests: [URLRequest] = []
    func add(_ r: URLRequest) { requests.append(r) }
}

@Suite("Canvas Studio client")
struct CanvasStudioClientTests {

    static let launch = URL(string: "https://studio.example.com/lti/launch?custom_arc_media_id=m-1&custom_arc_display_download=true")!

    fileprivate static func canvas(launchStatus: Int = 200) -> FakeCanvasAPI {
        FakeCanvasAPI { req in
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
                return reply(200, """
                <form action="https://studio.example.com/lti/launch" method="POST">
                <input type="hidden" name="oauth_signature" value="a+b/c=">
                <input type="hidden" name="custom_arc_media_id" value="m-1">
                </form>
                """)
            case ("POST", "studio.example.com", "/lti/launch"):
                return reply(200, "<html></html>",
                             at: URL(string: "https://studio.example.com/lti-app/bare-embed/m-1?lti_params=P1")!)
            case ("GET", _, "/api/lti/launch_params"):
                return reply(200, #"{"launch_type":"bare_embed","session":{"user":{"id":7},"token":"T"}}"#)
            case ("GET", _, "/api/media_management/media/m-1/lti_perspective"):
                return reply(200, #"{"perspective_id":"p-9"}"#)
            case ("GET", _, "/api/media_management/perspectives/p-9"):
                return reply(200, #"{"perspective":{"media":{"title":"Week 1","sources":\#(sources)}}}"#)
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

    @Test("A Studio video's file name is stable per media id")
    func stablePath() {
        let a = AssetPipeline.studioVideoPath(mediaID: "m-1", title: "Week 1")
        #expect(a == AssetPipeline.studioVideoPath(mediaID: "m-1", title: "Week 1"))
        #expect(a != AssetPipeline.studioVideoPath(mediaID: "m-2", title: "Week 1"))
        #expect(a.hasPrefix("media/video/") && a.hasSuffix(".mp4"))
    }
}
