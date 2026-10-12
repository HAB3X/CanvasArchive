import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Links to files with awkward names")
struct LinkEncodingTests {

    @Test("The static site encodes '#', '%' and spaces in hrefs")
    func exporterEncodesHrefs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cav-link-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = ArchiveLayout(root: root)

        let file = FileNodeSummary(id: 1, isFolder: false, name: "Lecture #3 (50% done).pdf",
                                   relativePath: "courses/ECON-1/files/Lecture #3 (50% done).pdf",
                                   sizeBytes: 10)
        let course = CourseSummary(canvasID: 1, name: "Econ", courseCode: "ECON",
                                   directoryRelativePath: "courses/ECON-1", fileTree: [file])
        try StaticSiteExporter().export(
            ArchiveSnapshot(title: "T", canvasBaseURL: "https://x", courses: [course]), using: layout)

        let page = try String(contentsOf: root.appendingPathComponent("courses/ECON-1/files.html"),
                              encoding: .utf8)
        #expect(page.contains("Lecture%20%233%20(50%25%20done).pdf"))
        #expect(!page.contains("href=\"../../courses/ECON-1/files/Lecture #3"))
    }
}
