import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("A file the student edited survives a new version")
struct StudentEditsTests {

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edits-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("An edited file is copied beside itself; an untouched one is not")
    func keepsOnlyEdited() throws {
        let dir = try folder()
        let slides = dir.appendingPathComponent("Slides.pdf")
        try Data("%PDF-slides".utf8).write(to: slides)
        let downloaded = try StreamingSHA256.hexDigest(ofFileAt: slides)

        #expect(try RetentionPolicy.keepStudentEdits(live: slides, recordedSHA256: downloaded) == nil)
        #expect(try RetentionPolicy.keepStudentEdits(live: slides, recordedSHA256: nil) == nil)

        try Data("%PDF-slides + my notes".utf8).write(to: slides)
        #expect(try RetentionPolicy.keepStudentEdits(live: slides, recordedSHA256: downloaded) == "Slides (my edits).pdf")
        #expect(try Data(contentsOf: dir.appendingPathComponent("Slides (my edits).pdf")) == Data("%PDF-slides + my notes".utf8))

        // A later edit never overwrites the first kept copy.
        try Data("%PDF-v2 + more notes".utf8).write(to: slides)
        #expect(try RetentionPolicy.keepStudentEdits(live: slides, recordedSHA256: downloaded) == "Slides (my edits 2).pdf")
        #expect(try Data(contentsOf: dir.appendingPathComponent("Slides (my edits).pdf")) == Data("%PDF-slides + my notes".utf8))
    }

    @Test("When the copy can't be made it says so, so the file is left alone")
    func failsLoudly() throws {
        let dir = try folder()
        let slides = dir.appendingPathComponent("Slides.pdf")
        try Data("%PDF-mine".utf8).write(to: slides)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        #expect(throws: (any Error).self) {
            try RetentionPolicy.keepStudentEdits(live: slides, recordedSHA256: "not-what-is-on-disk")
        }
    }
}
