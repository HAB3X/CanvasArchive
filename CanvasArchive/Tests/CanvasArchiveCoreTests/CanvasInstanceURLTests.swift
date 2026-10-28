import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Canvas institution URL parsing")
struct CanvasInstanceURLTests {

    @Test("a full https address is kept as its origin")
    func fullAddress() throws {
        let url = try CanvasInstanceURL.parse("https://lms.griffith.edu.au").get()
        #expect(url.absoluteString == "https://lms.griffith.edu.au")
    }

    @Test("a bare host gets https:// added")
    func bareHost() throws {
        let url = try CanvasInstanceURL.parse("  lms.griffith.edu.au  ").get()
        #expect(url.absoluteString == "https://lms.griffith.edu.au")
    }

    @Test("a pasted course link is cut back to the institution")
    func courseLink() throws {
        let url = try CanvasInstanceURL.parse("https://canvas.school.edu/courses/123/modules?x=1").get()
        #expect(url.absoluteString == "https://canvas.school.edu")
    }

    @Test("a name with no domain is refused with a reason")
    func nameOnly() {
        #expect(CanvasInstanceURL.parse("Griffith") == .failure(.notAnAddress))
    }

    @Test("http and empty input are refused")
    func refusals() {
        #expect(CanvasInstanceURL.parse("http://canvas.school.edu") == .failure(.notHTTPS))
        #expect(CanvasInstanceURL.parse("https://") == .failure(.empty))
        #expect(CanvasInstanceURL.parse("") == .failure(.empty))
    }
}
