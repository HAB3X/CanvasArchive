#if os(macOS)
import Testing
import Foundation
@testable import CanvasArchiveApp

@Suite("A course saved as a zip")
struct CourseZipTests {
    @Test("The course folder, with its name, ends up in the zip")
    func zips() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coursezip-\(UUID().uuidString)")
        let course = root.appendingPathComponent("ECON101-7")
        try FileManager.default.createDirectory(at: course.appendingPathComponent("files"), withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: course.appendingPathComponent("files/notes.txt"))
        let zip = root.appendingPathComponent("ECON101.zip")
        try CourseZip.write(courseDir: course, to: zip)

        let list = Process()
        list.executableURL = URL(fileURLWithPath: "/usr/bin/zipinfo")
        list.arguments = ["-1", zip.path]
        let out = Pipe()
        list.standardOutput = out
        try list.run(); list.waitUntilExit()
        let names = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(names.contains("ECON101-7/files/notes.txt"))
    }
}
#endif
