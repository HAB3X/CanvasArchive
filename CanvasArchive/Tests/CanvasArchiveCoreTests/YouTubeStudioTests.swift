import Testing
import Foundation
@testable import CanvasArchiveCore

// =============================================================================
// YouTubeStudioTests.swift
//
// Focused coverage for the hardened Canvas Studio (instructuremedia) embed
// detection in `YouTubeAndMediaDetector`:
//
//   * a direct `*.instructuremedia.com` iframe with no `external_tools/retrieve`
//     wrapper
//   * a bare-UUID `custom_arc_media_id`, kept verbatim on `studioMediaID`
//   * the classic wrapper + `<uuid>-<int>` id. The trailing integer is Studio's
//     own number, not a Canvas file id (verified live 2026-10-28: Studio
//     resolves the whole id via `media/:id/lti_perspective`), so `canvasFileID`
//     stays nil and the unwrapped launch lands on `studioLaunchURL`.
// =============================================================================

@Suite("Canvas Studio embed detection")
struct YouTubeStudioTests {

    private func firstCanvasMedia(in body: String,
                                  host: String = "lms.griffith.edu.au")
        -> YouTubeAndMediaDetector.Match? {
        YouTubeAndMediaDetector(canvasHost: host)
            .matches(in: body)
            .first { if case .canvasMedia = $0.classification { return true } else { return false } }
    }

    @Test("A direct *.instructuremedia.com iframe src is parsed without a retrieve wrapper")
    func directInstructureMediaHost() throws {
        let mediaID = "8f1b100a-4ea0-4137-965b-87ec05fd2163-24621"
        let body = """
        <p><iframe class="lti-embed" title="Module 1-2" \
        src="https://griffith-prod.instructuremedia.com/lti/launch?\
        custom_arc_media_id=\(mediaID)&amp;custom_arc_display_download=true&amp;\
        custom_arc_launch_type=bare_embed" width="720" height="420"></iframe></p>
        """
        let m = try #require(firstCanvasMedia(in: body))
        guard case .canvasMedia(let cls) = m.classification else {
            Issue.record("expected .canvasMedia, got \(m.classification)"); return
        }
        #expect(cls == mediaID)
        #expect(m.downloadPermitted == true)
        #expect(m.studioMediaID == mediaID)
        #expect(m.studioLaunchURL?.host == "griffith-prod.instructuremedia.com")
    }

    @Test("A direct instructuremedia iframe still parses without the lti-embed class")
    func directInstructureMediaNoClassHint() throws {
        let mediaID = "8f1b100a-4ea0-4137-965b-87ec05fd2163-24621"
        let body = """
        <iframe src="https://griffith-prod.instructuremedia.com/lti/launch?\
        custom_arc_media_id=\(mediaID)&amp;custom_arc_display_download=true"></iframe>
        """
        let m = try #require(firstCanvasMedia(in: body))
        #expect(m.studioMediaID == mediaID)
        #expect(m.downloadPermitted == true)
    }

    @Test("A bare-UUID media id keeps studioMediaID and its launch URL")
    func bareUUIDMediaID() throws {
        let mediaID = "e6fac58f-7c04-4339-9aee-8e64959957f8"
        let body = """
        <p><iframe class="lti-embed" title="CAPM in 3 minutes" \
        src="https://lms.griffith.edu.au/courses/30757/external_tools/retrieve?display=borderless&amp;\
        url=https%3A%2F%2Fgriffith-prod.instructuremedia.com%2Flti%2Flaunch%3F\
        custom_arc_launch_type%3Dbare_embed%26\
        custom_arc_media_id%3D\(mediaID)%26custom_arc_start_at%3D0"></iframe></p>
        """
        let m = try #require(firstCanvasMedia(in: body))
        guard case .canvasMedia(let cls) = m.classification else {
            Issue.record("expected .canvasMedia, got \(m.classification)"); return
        }
        #expect(cls == mediaID)
        #expect(m.studioMediaID == mediaID)
        #expect(m.studioLaunchURL?.path == "/lti/launch")
        #expect(m.downloadPermitted == false)
    }

    @Test("The classic retrieve wrapper is unwrapped to the Studio launch; the trailing int is not a Canvas file id")
    func wrapperWithTrailingInteger() throws {
        let mediaID = "7ae2d9f8-04d5-4d95-9ed1-9691cf65f92b-35820"
        let body = """
        <p><iframe class="lti-embed" title="3233AFE_Week1_1.2" \
        src="https://lms.griffith.edu.au/courses/30757/external_tools/retrieve?display=borderless&amp;\
        url=https%3A%2F%2Fgriffith-prod.instructuremedia.com%2Flti%2Flaunch%3F\
        custom_arc_display_download%3Dtrue%26custom_arc_launch_type%3Dbare_embed%26\
        custom_arc_media_id%3D\(mediaID)%26custom_arc_start_at%3D0"></iframe></p>
        """
        let m = try #require(firstCanvasMedia(in: body))
        guard case .canvasMedia(let cls) = m.classification else {
            Issue.record("expected .canvasMedia, got \(m.classification)"); return
        }
        #expect(cls == mediaID)
        #expect(m.studioMediaID == mediaID)
        let launch = try #require(m.studioLaunchURL)
        #expect(launch.host == "griffith-prod.instructuremedia.com")
        #expect(URLComponents(url: launch, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "custom_arc_media_id" })?.value == mediaID)
        #expect(m.downloadPermitted == true)
    }

    @Test("parseArcMedia keeps the media id verbatim and reads the download flag")
    func parseArcMediaHelper() {
        let withInt = YouTubeAndMediaDetector.parseArcMedia(fromLaunchQueryItems: [
            URLQueryItem(name: "custom_arc_media_id", value: "abc-def-99"),
            URLQueryItem(name: "custom_arc_display_download", value: "true"),
        ])
        #expect(withInt.mediaID == "abc-def-99")
        #expect(withInt.permitted == true)

        let bareUUID = YouTubeAndMediaDetector.parseArcMedia(fromLaunchQueryItems: [
            URLQueryItem(name: "custom_arc_media_id", value: "e6fac58f-7c04-4339-9aee-8e64959957f8"),
        ])
        #expect(bareUUID.mediaID == "e6fac58f-7c04-4339-9aee-8e64959957f8")
        #expect(bareUUID.permitted == false)

        let none = YouTubeAndMediaDetector.parseArcMedia(fromLaunchQueryItems: [])
        #expect(none.mediaID == nil)
    }

    @Test("A /media_objects_iframe/<id> embed keeps its media id")
    func mediaObjectsIframeID() throws {
        let body = #"<iframe src="https://lms.griffith.edu.au/media_objects_iframe/m-abc123"></iframe>"#
        let m = try #require(firstCanvasMedia(in: body))
        guard case .canvasMedia(let id) = m.classification else {
            Issue.record("expected .canvasMedia"); return
        }
        #expect(id == "m-abc123")
    }

    @Test("Blank, SSO-forwarder and canvadoc frames are page chrome, not embeds")
    func pageChromeIsIgnored() {
        let detector = YouTubeAndMediaDetector(canvasHost: "lms.griffith.edu.au")
        for src in ["about:blank", "https://sso.canvaslms.com/post_message_forwarding?rev=1",
                    "/api/v1/canvadoc_session?blob=%7B%7D"] {
            #expect(detector.matches(in: "<iframe src=\"\(src)\"></iframe>").isEmpty, "\(src)")
        }
        #expect(detector.matches(in: #"<iframe src="https://griffith.h5p.com/content/1/embed"></iframe>"#).count == 1)
    }

    @Test("An Echo360 LTI launch is its own vendor, not Canvas media")
    func echo360IsAVendor() throws {
        let url = "https://lms.griffith.edu.au/courses/16744/external_tools/retrieve?display=borderless&amp;"
            + "url=https%3A%2F%2Fecho360.net.au%2Flti%2F96a1be19-2f64-4ddd%3FmediaId%3D931b56d7"
        let m = try #require(YouTubeAndMediaDetector(canvasHost: "lms.griffith.edu.au")
            .matches(in: "<iframe class=\"lti-embed\" src=\"\(url)\"></iframe>").first)
        #expect(m.classification == .externalLTI(vendor: .echo360))
    }

    @Test("A Canvas-uploaded video, linked or framed, resolves to its saved file")
    func mediaAttachmentResolvesToFile() throws {
        // Canvas routes `media_attachments_iframe/:attachment_id`: an ordinary file id.
        let index = [9943091: FileNameHint(displayName: "Workshop Recording.mp4")]
        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 32983, fileIndex: index)
        for raw in ["/media_attachments_iframe/9943091?type=video&embedded=true",
                    "https://lms.griffith.edu.au/media_attachments_iframe/9943091?embedded=true&type=video"] {
            let res = try #require(r.resolve(rawValue: raw, tag: "a", attr: "href"))
            #expect(res.ref?.canvasFileID == 9943091)
            #expect(res.rewrittenTarget == "files/Workshop Recording.mp4")
        }
        #expect(IncrementalSyncEngine.referencedFileIDs(
            inHTML: #"<iframe src="/media_attachments_iframe/9943091?type=video"></iframe>"#) == [9943091])
    }

    @Test("A frame the link pass pointed at a saved video counts as local")
    func localVideoSource() {
        #expect(AssetPipeline.isLocalVideo("../files/Workshop%20Recording.mp4?type=video"))
        #expect(!AssetPipeline.isLocalVideo("/media_attachments_iframe/9943091"))
        #expect(!AssetPipeline.isLocalVideo("https://cdn.example.com/a.mp4"))
        #expect(!AssetPipeline.isLocalVideo("../pages/intro.html"))
    }
}
