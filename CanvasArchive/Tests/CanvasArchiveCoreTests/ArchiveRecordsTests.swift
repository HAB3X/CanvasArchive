import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Files written into the archive after a sync")
struct ArchiveRecordsTests {

    @Test("The manifest lists every saved file with its size and fingerprint")
    func manifest() {
        let text = ArchiveRecords.manifest([
            .init(path: "courses/B/b, c.pdf", bytes: 10, sha256: "bb", savedAt: nil),
            .init(path: "courses/A/a.pdf", bytes: 5, sha256: "aa", savedAt: nil)])
        #expect(text == "\u{FEFF}Path,Bytes,SHA-256,Saved\r\ncourses/A/a.pdf,5,aa,\r\n\"courses/B/b, c.pdf\",10,bb,\r\n")
    }

    @Test("What couldn't be saved, failures apart from what Canvas won't give")
    func notSaved() {
        let text = ArchiveRecords.notSaved(
            failures: [FailureEntry(kind: "file", canvasKey: "70", phase: "x", message: "HTTP 500")],
            unavailable: [FailureEntry(kind: "linkedFile", canvasKey: "101", phase: "x", message: "restricted (HTTP 403)")])
        #expect(text.contains("Failed,file,70,HTTP 500"))
        #expect(text.contains("Not available from Canvas,linkedFile,101,restricted (HTTP 403)"))
    }

    @Test("zipinfo's totals are read")
    func totals() {
        #expect(ArchiveRecords.parseTotals("3 files, 1234 bytes uncompressed, 567 bytes compressed:  54.0%")! == (3, 1234))
        #expect(ArchiveRecords.parseTotals("garbage") == nil)
    }

    @Test("A teacher's zip is unpacked beside it; entries can't escape the folder")
    func unpack() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zip-\(UUID().uuidString)/course/files")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let zip = dir.appendingPathComponent("Pack.zip")
        let make = Process()
        make.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        make.arguments = ["-I", "-c", """
            import sys, zipfile
            with zipfile.ZipFile(sys.argv[1], "w") as z:
                z.writestr("Week 1/notes.txt", "hello")
                z.writestr("../../escape.txt", "never")
                z.writestr("/abs.txt", "never")
            """, zip.path]
        try make.run(); make.waitUntilExit()
        #expect(ArchiveRecords.unpack(zip, version: "v1"))
        let folder = ArchiveRecords.unzippedFolder(for: zip)
        #expect(try String(contentsOf: folder.appendingPathComponent("Week 1/notes.txt"), encoding: .utf8) == "hello")
        let up = dir.deletingLastPathComponent().deletingLastPathComponent()
        #expect(!FileManager.default.fileExists(atPath: up.appendingPathComponent("escape.txt").path))
        #expect(!FileManager.default.fileExists(atPath: "/abs.txt"))
        // Same version: left alone.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Week 1/notes.txt"))
        #expect(ArchiveRecords.unpack(zip, version: "v1"))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Week 1/notes.txt").path))
    }
}

@Suite("A course's outside links")
struct OutsideLinksTests {
    @Test("Module links and links inside pages, with where; Canvas's own links left out")
    func collect() {
        let links = OutsideLinks.collect(
            sources: [("Week 1", #"<p><a href="https://www.rba.gov.au/statistics/">RBA</a> <a href="/courses/7/pages/intro">intro</a> <a href="https://lms.example.edu/courses/7">home</a></p>"#),
                      ("Essay", #"<a href="https://www.rba.gov.au/statistics/">again</a>"#)],
            moduleLinks: [("Gradescope quiz", "https://www.gradescope.com/courses/1")],
            canvasHost: "lms.example.edu")
        #expect(links.map(\.url) == ["https://www.gradescope.com/courses/1", "https://www.rba.gov.au/statistics/"])
        #expect(links[1].whereFound == ["Week 1", "Essay"])
        let page = OutsideLinks.html(courseName: "ECON101", links: links)
        #expect(page.contains("Gradescope quiz") && page.contains("on Week 1, Essay"))
    }
}

@Suite("A sync that won't fit on the disk")
struct FreeSpaceTests {
    let folder = URL(fileURLWithPath: "/tmp")

    @Test("Refused before anything changes, with both sizes in the message")
    func refuses() {
        do {
            try IncrementalSyncEngine.checkFreeSpace(needed: 5_000_000_000, at: folder, available: { _ in 3_000_000_000 })
            Issue.record("a sync needing 5 GB with 3 GB free should be refused")
        } catch SyncError.notEnoughSpace(let needed, let available) {
            #expect(needed == 5_000_000_000 && available == 3_000_000_000)
        } catch {
            Issue.record("unexpected \(error)")
        }
        let message = SyncError.notEnoughSpace(needed: 5_000_000_000, available: 3_000_000_000).description
        #expect(message.contains("5 GB") && message.contains("3 GB"))
    }

    @Test("Allowed with room to spare, or when the disk can't say")
    func allows() throws {
        try IncrementalSyncEngine.checkFreeSpace(needed: 1_000_000_000, at: folder, available: { _ in 2_000_000_000 })
        try IncrementalSyncEngine.checkFreeSpace(needed: 1_000_000_000, at: folder, available: { _ in nil })
        try IncrementalSyncEngine.checkFreeSpace(needed: 0, at: folder, available: { _ in 0 })
    }
}

@Suite("Files over the size limit")
struct SizeLimitTests {
    @Test("Skipped files are listed apart in not-saved.csv")
    func listed() {
        let text = ArchiveRecords.notSaved(failures: [], unavailable: [],
                                           skipped: [FailureEntry(kind: "file", canvasKey: "70", phase: "x",
                                                                  message: "Lecture.mp4: not downloaded: 2 GB is over your size limit")])
        #expect(text.contains("Skipped,file,70,Lecture.mp4: not downloaded: 2 GB is over your size limit"))
    }

    @Test("The setting survives a round trip and defaults to no limit")
    func setting() throws {
        #expect(MediaPreferences.default.maxFileBytes == 0)
        var prefs = MediaPreferences.default
        prefs.maxFileBytes = 500_000_000
        let decoded = try JSONDecoder().decode(MediaPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(decoded.maxFileBytes == 500_000_000)
    }
}
