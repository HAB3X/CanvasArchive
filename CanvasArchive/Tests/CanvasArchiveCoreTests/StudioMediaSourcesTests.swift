import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Studio media source parsing")
struct StudioMediaSourcesTests {

    private func parse(_ json: String) -> [StudioMediaSource] {
        StudioMediaSources.parse(Data(json.utf8))
    }

    @Test("media_sources object, string and int heights")
    func mediaSourcesObject() {
        let s = parse("""
        {"media_sources":[
          {"url":"https://cdn.example/a.mp4","content_type":"video/mp4","height":"360"},
          {"url":"https://cdn.example/b.mp4","content_type":"video/mp4","height":720}]}
        """)
        #expect(s.map(\.height) == [360, 720])
    }

    @Test("bare array and media_object wrapper")
    func arrayAndWrapper() {
        #expect(parse(#"[{"url":"https://x/y.mp4","content_type":"video/mp4","height":480}]"#).count == 1)
        #expect(parse(#"{"media_object":{"media_sources":[{"url":"https://x/y.mp4","height":480}]}}"#).count == 1)
    }

    @Test("a video file object counts, a PDF file object does not")
    func fileObjects() {
        #expect(parse(#"{"id":1,"content-type":"video/mp4","url":"https://x/f.mp4"}"#).count == 1)
        #expect(parse(#"{"id":1,"content-type":"application/pdf","url":"https://x/f.pdf"}"#).isEmpty)
    }

    @Test("audio-only and non-http renditions are skipped")
    func skipsNonVideo() {
        let s = parse("""
        {"media_sources":[
          {"url":"https://x/a.m4a","content_type":"audio/mp4"},
          {"url":"ftp://x/b.mp4","content_type":"video/mp4"},
          {"url":"https://x/c.mp4","content_type":"video/mp4","height":240}]}
        """)
        #expect(s.count == 1)
        #expect(s[0].height == 240)
    }

    @Test("garbage input yields no sources")
    func garbage() {
        #expect(parse("not json").isEmpty)
        #expect(parse("{}").isEmpty)
    }

    @Test("choose prefers the best rendition under the cap, else the smallest")
    func choosing() {
        let a = StudioMediaSource(url: URL(string: "https://x/360")!, height: 360, contentType: nil)
        let b = StudioMediaSource(url: URL(string: "https://x/720")!, height: 720, contentType: nil)
        let c = StudioMediaSource(url: URL(string: "https://x/1080")!, height: 1080, contentType: nil)
        #expect(StudioMediaSources.choose(from: [a, b, c], maxHeight: 720)?.height == 720)
        #expect(StudioMediaSources.choose(from: [b, c], maxHeight: 480)?.height == 720)
        #expect(StudioMediaSources.choose(from: [], maxHeight: 720) == nil)
    }
}
