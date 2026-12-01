import Testing
import Foundation
import PDFKit
import AppKit
@testable import CanvasArchiveCore

@Suite("Words inside downloaded documents")
struct DocumentTextTests {

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("doctext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A zip of the given XML entries, made with the system's zip tool.
    private func zip(_ entries: [String: String], to url: URL) throws {
        let staging = url.deletingLastPathComponent().appendingPathComponent("staging-\(UUID().uuidString)")
        for (name, xml) in entries {
            let file = staging.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(xml.utf8).write(to: file)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = staging
        process.arguments = ["-q", "-r", url.path, "."]
        try process.run()
        process.waitUntilExit()
    }

    @Test("Word paragraphs")
    func word() throws {
        let url = try folder().appendingPathComponent("Reading.docx")
        try zip(["word/document.xml": #"<w:document><w:body><w:p><w:r><w:t xml:space="preserve">Heteroskedasticity &amp; you</w:t></w:r></w:p><w:p><w:r><w:t>Week 3</w:t></w:r></w:p></w:body></w:document>"#], to: url)
        #expect(DocumentText.extract(url) == "Heteroskedasticity & you\nWeek 3")
    }

    @Test("Slides in their order, slide 10 after slide 2")
    func slides() throws {
        let url = try folder().appendingPathComponent("Lecture.pptx")
        var entries: [String: String] = [:]
        for i in 1...11 { entries["ppt/slides/slide\(i).xml"] = "<p:sld><a:t>Topic \(i)</a:t></p:sld>" }
        try zip(entries, to: url)
        let text = DocumentText.extract(url)
        let two = try #require(text.range(of: "Topic 2\n")), ten = try #require(text.range(of: "Topic 10"))
        #expect(two.lowerBound < ten.lowerBound)
    }

    @Test("A PDF's text, and a scanned page through text recognition")
    func pdfAndScan() throws {
        let dir = try folder()
        // A page that is only a picture of words (no text layer), like a scan.
        let image = NSImage(size: NSSize(width: 1200, height: 400), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill()
            ("Opportunity cost" as NSString).draw(at: NSPoint(x: 60, y: 150),
                                                  withAttributes: [.font: NSFont.systemFont(ofSize: 96)])
            return true
        }
        let document = PDFDocument()
        document.insert(try #require(PDFPage(image: image)), at: 0)
        let scanned = dir.appendingPathComponent("Scan.pdf")
        #expect(document.write(to: scanned))
        #expect(DocumentText.extract(scanned).localizedCaseInsensitiveContains("opportunity cost"))
    }

    @Test("Damaged or other files give no text")
    func others() throws {
        let dir = try folder()
        let bad = dir.appendingPathComponent("broken.docx")
        try Data("not a zip".utf8).write(to: bad)
        #expect(DocumentText.extract(bad) == "")
        #expect(!DocumentText.canRead(dir.appendingPathComponent("photo.png")))
    }

    @Test("A file's course comes from its archive path")
    func courseFromPath() {
        #expect(IncrementalSyncEngine.courseID(inArchivePath: "courses/Corporate Finance (2201AFE)-16744/files/a.pdf") == 16744)
        #expect(IncrementalSyncEngine.courseID(inArchivePath: "inbox/attachments/x.pdf") == 0)
    }

    @Test("The index lists what it holds by prefix")
    func indexedIDs() async throws {
        let index = try await FTS5Index(inMemory: true)
        try await index.upsert([IndexDocument(id: "file:a.pdf#1", courseCanvasID: 1, kind: "file", title: "a", body: "x", deepLinkPath: "a.pdf"),
                                IndexDocument(id: "page:intro", courseCanvasID: 1, kind: "page", title: "i", body: "y", deepLinkPath: "p")])
        #expect(try await index.indexedIDs(withPrefix: "file:") == ["file:a.pdf#1"])
    }
}
