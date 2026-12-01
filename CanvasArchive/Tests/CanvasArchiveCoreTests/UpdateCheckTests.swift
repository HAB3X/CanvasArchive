import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Checking for a newer release")
struct UpdateCheckTests {
    @Test("A newer release is offered; the same or older is current; numbers compare as numbers")
    func compare() {
        let newer = UpdateCheck.decide(tag: "v0.4.0", htmlURL: "https://example/v0.4.0", current: "0.3.0")
        #expect(newer.state == .newer && newer.latest == "0.4.0" && newer.url.absoluteString == "https://example/v0.4.0")
        #expect(UpdateCheck.decide(tag: "v0.3.0", htmlURL: nil, current: "0.3.0").state == .current)
        #expect(UpdateCheck.decide(tag: "v0.9.9", htmlURL: nil, current: "0.10.0").state == .current)
    }

    @Test("No tag (private repository, offline) or a dev build is unknown, with the releases page")
    func unknown() {
        let r = UpdateCheck.decide(tag: nil, htmlURL: nil, current: "0.3.0")
        #expect(r.state == .unknown && r.url == UpdateCheck.releasesPage)
        #expect(UpdateCheck.decide(tag: "v0.4.0", htmlURL: nil, current: "dev").state == .unknown)
    }
}

@Suite("A course's grading scale")
struct GradingScaleTests {
    @Test("Canvas's grading_standards decode into bands, kept as JSON on the course")
    func decode() throws {
        let json = #"[{"id":3,"title":"Griffith grades","grading_scheme":[{"name":"HD","value":0.85},{"name":"F","value":0}]}]"#
        let standards = try CanvasJSON.decoder().decode([CanvasGradingStandardDTO].self, from: Data(json.utf8))
        #expect(standards.first?.bands == [GradingBand(name: "HD", value: 0.85), GradingBand(name: "F", value: 0)])
        let course = Course(canvasID: 7, name: "Economics", courseCode: "ECON101")
        course.gradingScale = standards[0].bands
        #expect(course.gradingScale.map(\.name) == ["HD", "F"])
    }
}
