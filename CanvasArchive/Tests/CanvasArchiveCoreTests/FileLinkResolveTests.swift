import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Document / file link resolution")
struct FileLinkResolveTests {

    @Test("With no file index, a body /files/:id link falls back to files/by-id/<id>")
    func noIndexFallsBackToById() throws {
        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 30757)
        let res = try #require(r.resolve(
            rawValue: "https://lms.griffith.edu.au/courses/30757/files/8705160?wrap=1",
            tag: "a", attr: "href"))
        #expect(res.ref?.plannedRelativePath == "files/by-id/8705160")
    }

    @Test("A file index gives the body link a real name + folder + extension")
    func indexResolvesRealPath() throws {
        let index: [Int: FileNameHint] = [
            8705160: FileNameHint(displayName: "Module 1 Slides.pptx",
                                  folderPath: "course files/Week 1/Lectures"),
            8705189: FileNameHint(displayName: "Workshop Exercises.docx", folderPath: nil),
        ]
        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au",
                                        baseCourseID: 30757, fileIndex: index)

        let pptx = try #require(r.resolve(
            rawValue: "https://lms.griffith.edu.au/courses/30757/files/8705160/download?download_frd=1",
            tag: "a", attr: "href"))
        #expect(pptx.ref?.kind == .file)
        #expect(pptx.ref?.canvasFileID == 8705160)
        #expect(pptx.ref?.plannedRelativePath == "files/Week 1/Lectures/Module 1 Slides.pptx")
        #expect(pptx.rewrittenTarget == "files/Week 1/Lectures/Module 1 Slides.pptx")

        let docx = try #require(r.resolve(
            rawValue: "/courses/30757/files/8705189/preview", tag: "a", attr: "href"))
        #expect(docx.ref?.plannedRelativePath == "files/Workshop Exercises.docx")
    }

    @Test("Same id, body link and file listing converge on one path (dedupe)")
    func bodyAndListingConverge() throws {
        let index: [Int: FileNameHint] = [
            99: FileNameHint(displayName: "reading.pdf", folderPath: "course files/Unit 2"),
        ]
        let r = CanvasReferenceResolver(canvasHost: "school.instructure.com",
                                        baseCourseID: 1, fileIndex: index)
        let a = r.resolve(rawValue: "/files/99/download", tag: "a", attr: "href")?.ref?.plannedRelativePath
        let b = r.resolve(rawValue: "https://school.instructure.com/courses/1/files/99", tag: "a", attr: "href")?.ref?.plannedRelativePath
        #expect(a == "files/Unit 2/reading.pdf")
        #expect(a == b)
    }

    @Test("An <img> on /files/:id still classifies as image even with a file index")
    func imageStaysImage() throws {
        let index: [Int: FileNameHint] = [7: FileNameHint(displayName: "figure.png")]
        let r = CanvasReferenceResolver(canvasHost: "school.instructure.com",
                                        baseCourseID: 1, fileIndex: index)
        let res = try #require(r.resolve(rawValue: "/courses/1/files/7/preview", tag: "img", attr: "src"))
        #expect(res.ref?.kind == .image)
        #expect(res.ref?.plannedRelativePath == "files/figure.png")
    }
}
