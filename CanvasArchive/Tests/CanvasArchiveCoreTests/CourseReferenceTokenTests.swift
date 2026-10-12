import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("$CANVAS_COURSE_REFERENCE$ tokens")
struct CourseReferenceTokenTests {

    private let resolver = CanvasReferenceResolver(canvasHost: "school.instructure.com", baseCourseID: 9)

    @Test("A module-item reference under the course token resolves to its stub")
    func moduleItem() throws {
        let r = try #require(resolver.resolve(rawValue: "$CANVAS_COURSE_REFERENCE$/modules/items/789",
                                              tag: "a", attr: "href"))
        #expect(r.rewrittenTarget == "modules/items/789.html")
    }

    @Test("Pages and assignments resolve too")
    func pagesAndAssignments() throws {
        let page = try #require(resolver.resolve(rawValue: "$CANVAS_COURSE_REFERENCE$/pages/week-1",
                                                 tag: "a", attr: "href"))
        #expect(page.rewrittenTarget == "pages/week-1.html")
        let asg = try #require(resolver.resolve(rawValue: "$CANVAS_COURSE_REFERENCE$/assignments/12",
                                                tag: "a", attr: "href"))
        #expect(asg.rewrittenTarget == "assignments/12.html")
    }

    @Test("A file under the course token keeps its file id")
    func file() throws {
        let r = try #require(resolver.resolve(rawValue: "$CANVAS_COURSE_REFERENCE$/files/55/download",
                                              tag: "a", attr: "href"))
        #expect(r.ref?.canvasFileID == 55)
    }
}
