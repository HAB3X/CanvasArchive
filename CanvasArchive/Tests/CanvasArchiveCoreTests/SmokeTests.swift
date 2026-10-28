import Testing
import Foundation
@testable import CanvasArchiveCore

// Baseline sanity checks. Subsystem-specific suites (LinkHeaderParser,
// FilenameSanitizer, ContentHasher, FTS5Index, CanvasReferenceResolver) are
// added alongside each subsystem.

@Suite("CanvasArchiveCore smoke")
struct SmokeTests {

    @Test("MediaPreferences round-trips through JSON")
    func mediaPrefsCodable() throws {
        var prefs = MediaPreferences.default
        prefs.youtube = .downloadAndLocalize
        prefs.maxVideoHeight = 1080
        let data = try JSONEncoder().encode(prefs)
        let back = try JSONDecoder().decode(MediaPreferences.self, from: data)
        #expect(back.youtube == .downloadAndLocalize)
        #expect(back.maxVideoHeight == 1080)
    }

    @Test("SyncMeta defaults to pending, revision 0")
    func syncMetaDefaults() {
        let m = SyncMeta()
        #expect(m.state == .pending)
        #expect(m.revision == 0)
        #expect(m.contentHash == nil)
    }

    @Test("CanvasRequest.courses appends syllabus_body include")
    func coursesIncludesSyllabus() {
        let req = CanvasRequest.courses()
        #expect(req.query.contains { $0.name == "include[]" && $0.value == "syllabus_body" })
        #expect(req.path == "courses")
    }

    @Test("CanvasEnvironment builds the /api/v1 root")
    func apiRoot() throws {
        let env = CanvasEnvironment(
            baseURL: try #require(URL(string: "https://canvas.school.edu")),
            keychainAccount: "test"
        )
        #expect(env.apiRoot.absoluteString == "https://canvas.school.edu/api/v1")
    }

    // MARK: - Charset (mojibake fix)

    @Test("ensuringUTF8Charset injects a charset when none is declared")
    func charsetInjected() {
        let out = HTMLParsing.ensuringUTF8Charset("<html><head><title>x</title></head><body>“hi”</body></html>")
        #expect(out.lowercased().contains("<meta charset=\"utf-8\">"))
        // Lands inside <head>, before the title.
        let headStart = out.range(of: "<head", options: .caseInsensitive)!.lowerBound
        let meta = out.range(of: "meta charset", options: .caseInsensitive)!.lowerBound
        let title = out.range(of: "<title", options: .caseInsensitive)!.lowerBound
        #expect(headStart < meta && meta < title)
    }

    @Test("ensuringUTF8Charset is a no-op when a charset is already present")
    func charsetIdempotent() {
        let src = "<html><head><meta charset=\"UTF-8\"><title>x</title></head><body>y</body></html>"
        #expect(HTMLParsing.ensuringUTF8Charset(src) == src)
    }

    @Test("ensuringUTF8Charset creates a head for a bare fragment")
    func charsetBareFragment() {
        let out = HTMLParsing.ensuringUTF8Charset("<p>plain Canvas rich-text body</p>")
        #expect(out.contains("<meta charset=\"utf-8\">"))
        #expect(out.contains("<p>plain Canvas rich-text body</p>"))
    }

    // MARK: - Canvas Studio embed detection

    @Test("A Studio external_tools/retrieve embed is detected with its download permission + media id")
    func studioEmbedDetected() throws {
        // Verbatim from a Griffith wiki-page body (entity-encoded `&amp;`).
        let body = """
        <p><iframe class="lti-embed" title="Module 1-2" \
        src="https://lms.griffith.edu.au/courses/27747/external_tools/retrieve?display=borderless&amp;\
        url=https%3A%2F%2Fgriffith-prod.instructuremedia.com%2Flti%2Flaunch%3F\
        custom_arc_display_download%3Dtrue%26custom_arc_launch_type%3Dbare_embed%26\
        custom_arc_media_id%3D8f1b100a-4ea0-4137-965b-87ec05fd2163-24621%26custom_arc_start_at%3D0" \
        width="720" height="420"></iframe></p>
        """
        let detector = YouTubeAndMediaDetector(canvasHost: "lms.griffith.edu.au")
        let matches = detector.matches(in: body)
        let studio = try #require(matches.first)
        guard case .canvasMedia(let mediaID) = studio.classification else {
            Issue.record("expected .canvasMedia, got \(studio.classification)"); return
        }
        #expect(mediaID == "8f1b100a-4ea0-4137-965b-87ec05fd2163-24621")
        #expect(studio.downloadPermitted == true)
        // The trailing 24621 is Studio's own number; Studio resolves the whole id.
        #expect(studio.studioMediaID == "8f1b100a-4ea0-4137-965b-87ec05fd2163-24621")
    }

    @Test("A Studio embed without display_download stays download-blocked")
    func studioEmbedNoDownload() throws {
        let body = """
        <iframe class="lti-embed" src="https://lms.griffith.edu.au/courses/1/external_tools/retrieve?\
        url=https%3A%2F%2Fx.instructuremedia.com%2Flti%2Flaunch%3F\
        custom_arc_media_id%3Dabc-99%26custom_arc_launch_type%3Dbare_embed"></iframe>
        """
        let m = try #require(YouTubeAndMediaDetector(canvasHost: "lms.griffith.edu.au").matches(in: body).first)
        #expect(m.downloadPermitted == false)
        #expect(m.studioMediaID == "abc-99")
    }

    // A real "3233AFE_3261 / 1.1 Investment Policy" page body: two Studio
    // videos (only the first download-enabled by the instructor) and several
    // inline `<img src=".../files/:id/preview">` figures central to the course.
    private static let investmentBody = """
    <p><iframe class="lti-embed" title="3233AFE_Week1_1.2" \
    src="https://lms.griffith.edu.au/courses/30757/external_tools/retrieve?display=borderless&amp;\
    url=https%3A%2F%2Fgriffith-prod.instructuremedia.com%2Flti%2Flaunch%3F\
    custom_arc_display_download%3Dtrue%26custom_arc_launch_type%3Dbare_embed%26\
    custom_arc_media_id%3D7ae2d9f8-04d5-4d95-9ed1-9691cf65f92b-35820%26custom_arc_start_at%3D0"></iframe></p>
    <p><iframe class="lti-embed" title="CAPM in 3 minutes" \
    src="https://lms.griffith.edu.au/courses/30757/external_tools/retrieve?display=borderless&amp;\
    url=https%3A%2F%2Fgriffith-prod.instructuremedia.com%2Flti%2Flaunch%3F\
    custom_arc_launch_type%3Dbare_embed%26\
    custom_arc_media_id%3De6fac58f-7c04-4339-9aee-8e64959957f8-35809%26custom_arc_start_at%3D0"></iframe></p>
    <p><img id="3422172" src="https://lms.griffith.edu.au/courses/30757/files/8705140/preview" \
    alt="1.1 saa benchmark asset classes.png" \
    data-api-endpoint="https://lms.griffith.edu.au/api/v1/courses/30757/files/8705140" \
    data-api-returntype="File" loading="lazy"></p>
    <p><img id="3422520" src="https://lms.griffith.edu.au/courses/30757/files/8704972/download" \
    alt="1.1 investment objectives3.jpg" \
    data-api-endpoint="https://lms.griffith.edu.au/api/v1/courses/30757/files/8704972" \
    data-api-returntype="File" loading="lazy"></p>
    """

    @Test("Both Studio videos are found; only the instructor-enabled one is downloadable")
    func investmentPageVideos() {
        let matches = YouTubeAndMediaDetector(canvasHost: "lms.griffith.edu.au")
            .matches(in: Self.investmentBody)
        let studio = matches.compactMap { m -> (Bool, String?)? in
            if case .canvasMedia = m.classification { return (m.downloadPermitted, m.studioMediaID) }
            return nil
        }
        #expect(studio.count == 2)
        #expect(studio.contains { $0 == (true, "7ae2d9f8-04d5-4d95-9ed1-9691cf65f92b-35820") })  // 1.2 Investment Policies
        #expect(studio.contains { $0 == (false, "e6fac58f-7c04-4339-9aee-8e64959957f8-35809") }) // CAPM re-host
    }

    @Test("Inline course figures on `/files/:id/preview` and `/download` resolve to downloadable image refs")
    func investmentPageImages() throws {
        let resolver = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 30757)
        for (raw, id) in [
            ("https://lms.griffith.edu.au/courses/30757/files/8705140/preview", 8705140),
            ("https://lms.griffith.edu.au/courses/30757/files/8704972/download", 8704972),
        ] {
            let res = try #require(resolver.resolve(rawValue: raw, tag: "img", attr: "src"))
            #expect(res.isInternal)
            let ref = try #require(res.ref)
            #expect(ref.kind == .image)
            #expect(ref.canvasFileID == id)
            #expect(res.rewrittenTarget?.isEmpty == false)   // tag gets repointed to a local path
        }
    }

    @Test("`instructure_file_link` anchors to PPTX / DOCX / XLSX resolve to downloadable file refs")
    func workshopResourceDocLinks() throws {
        // Verbatim from the "1.4 Workshop Resources" page body.
        let resolver = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 30757)
        for (raw, id) in [
            ("https://lms.griffith.edu.au/courses/30757/files/8705160?wrap=1", 8705160),  // Module 1 PowerPoint
            ("https://lms.griffith.edu.au/courses/30757/files/8705189?wrap=1", 8705189),  // Workshop Exercises
        ] {
            let res = try #require(resolver.resolve(rawValue: raw, tag: "a", attr: "href"))
            #expect(res.isInternal)
            let ref = try #require(res.ref)
            #expect(ref.kind == .file)
            #expect(ref.canvasFileID == id)   // → downloaded via /files/<id>/download?download_frd=1
            #expect(res.rewrittenTarget?.isEmpty == false)
        }
    }
}
