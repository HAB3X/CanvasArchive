import Testing
import Foundation
@testable import CanvasArchiveApp

@Suite("HTML to text")
struct HTMLTextTests {

    @Test("Entities decode, including numeric and hex")
    func entities() {
        #expect("Tom &amp; Jerry &#8212; &#x41;&nbsp;B &mdash; &hellip;".plainTextFromHTML
                == "Tom & Jerry — A B — …")
    }

    @Test("Paragraphs and list items keep their structure")
    func structure() {
        let t = "<p>Intro</p><ul><li>One</li><li>Two</li></ul><p>End</p>".plainTextFromHTML
        #expect(t == "Intro\n\n• One\n• Two\n\nEnd")
    }

    @Test("script and style content is dropped")
    func scriptDropped() {
        #expect("a<style>.x{color:red}</style><script>alert(1)</script>b".plainTextFromHTML == "ab")
    }

    @Test("A '>' inside a quoted attribute does not end the tag")
    func quotedAngle() {
        #expect(#"<a title="a > b" href="x">link</a>"#.plainTextFromHTML == "link")
    }

    @Test("A lone '<' in text survives")
    func loneLessThan() {
        #expect("1 < 2".plainTextFromHTML == "1 < 2")
    }

    @Test("Attributed output keeps links and emphasis")
    func attributed() throws {
        let a = #"<p>See <a href="https://example.com/x">this</a> <b>now</b></p>"#.attributedFromHTML
        #expect(String(a.characters) == "See this now")
        let linked = a.runs.filter { $0.link != nil }
        #expect(linked.count == 1)
        #expect(linked.first?.link == URL(string: "https://example.com/x"))
        let strong = a.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
        #expect(strong.count == 1)
    }

    @Test("Images are collected in order, data URIs skipped")
    func images() {
        let refs = HTMLText.images(in: #"<p><img src="a.png" alt="A"><img src="data:image/png;base64,xx"><img src="b.jpg"></p>"#)
        #expect(refs == [.init(src: "a.png", alt: "A"), .init(src: "b.jpg", alt: nil)])
    }

    @Test("Discussion document images are grouped by entry id")
    func entryImages() {
        let doc = """
        <p>prompt <img src="topic.png"></p>
        <article class="discussion-entry" data-entry-id="11"><p>hi</p><img src="media/img/one.png"></article>
        <article class="discussion-entry" data-entry-id="12"><img src="media/img/two.png"><img src="media/img/three.png"></article>
        """
        let m = HTMLText.entryImages(inDiscussionDocument: doc)
        #expect(m[11]?.map(\.src) == ["media/img/one.png"])
        #expect(m[12]?.map(\.src) == ["media/img/two.png", "media/img/three.png"])
        #expect(m.count == 2)
    }
}

@Suite("ICS folding")
struct ICSFoldingTests {

    @Test("Folded physical lines never exceed 75 octets, spaces included")
    func foldLimit() {
        let line = "SUMMARY:" + String(repeating: "é", count: 120)
        let folded = ICSExporter.fold(line)
        for part in folded.components(separatedBy: "\r\n") {
            #expect(part.utf8.count <= 75)
        }
        let unfolded = folded.replacingOccurrences(of: "\r\n ", with: "")
        #expect(unfolded == line)
    }
}
