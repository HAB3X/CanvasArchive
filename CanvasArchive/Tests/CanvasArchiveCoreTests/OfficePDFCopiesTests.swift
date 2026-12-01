import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("PDF copies of slides and Word files")
struct OfficePDFCopiesTests {
    /// Stands in for LibreOffice: writes <stem>.pdf, except for files named "broken".
    static let fake: OfficePDFCopies.Converter = { _, original, outDir in
        guard !original.lastPathComponent.contains("broken") else { return }
        let body = (try? Data(contentsOf: original)) ?? Data()
        try (Data("%PDF ".utf8) + body).write(to: outDir.appendingPathComponent(
            original.deletingPathExtension().lastPathComponent + ".pdf"))
    }

    @Test("Copies sit beside the original, never replace a teacher's PDF, and follow changes")
    func copies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("office-\(UUID().uuidString)")
        let files = root.appendingPathComponent("ABC-1/files/Week 1")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("slides".utf8).write(to: files.appendingPathComponent("Slides.pptx"))
        try Data("own".utf8).write(to: files.appendingPathComponent("Slides.pdf"))
        try Data("notes".utf8).write(to: files.appendingPathComponent("Notes.docx"))
        try Data("?".utf8).write(to: files.appendingPathComponent("broken.doc"))
        #expect(OfficePDFCopies.makeCopies(coursesRoot: root, soffice: "soffice", convert: Self.fake) == 2)
        #expect(try String(contentsOf: files.appendingPathComponent("Slides.pptx.pdf"), encoding: .utf8) == "%PDF slides")
        #expect(try String(contentsOf: files.appendingPathComponent("Slides.pdf"), encoding: .utf8) == "own")
        #expect(OfficePDFCopies.makeCopies(coursesRoot: root, soffice: "soffice", convert: Self.fake) == 0)
        // The original changed after its copy: remade.
        let copy = files.appendingPathComponent("Notes.docx.pdf")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100)], ofItemAtPath: copy.path)
        #expect(OfficePDFCopies.makeCopies(coursesRoot: root, soffice: "soffice", convert: Self.fake) == 1)
    }
}
