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
}
