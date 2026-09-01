import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Localized-HTML relative-path depth")
struct CourseContextTests {

    private let root = URL(fileURLWithPath: "/Users/x/Archive", isDirectory: true)

    @Test("ArchiveLayout scheme: <root>/courses/<c>/<section>/x.html is 1 deep in the course")
    func realLayoutDepth() {
        let htmlDir = root.appending(path: "courses/3233AFE-30757/pages", directoryHint: .isDirectory)
        let ctx = AssetPipeline.courseContext(root: root, htmlDir: htmlDir)
        #expect(ctx.depthWithinCourse == 1)          // prefix "../"
        #expect(ctx.depthFromArchiveRoot == 3)       // prefix "../../../" to vendor/
        #expect(ctx.courseDir.lastPathComponent == "3233AFE-30757")
    }

    @Test("Nested section: <root>/courses/<c>/html/pages/x.html is 2 deep")
    func nestedLayoutDepth() {
        let htmlDir = root.appending(path: "courses/ABC-1/html/pages", directoryHint: .isDirectory)
        let ctx = AssetPipeline.courseContext(root: root, htmlDir: htmlDir)
        #expect(ctx.depthWithinCourse == 2)          // prefix "../../"
        #expect(ctx.courseDir.lastPathComponent == "ABC-1")
    }

    @Test("A file written at the course root itself is depth 0")
    func courseRootDepth() {
        let dir = root.appending(path: "courses/ABC-1", directoryHint: .isDirectory)
        let ctx = AssetPipeline.courseContext(root: root, htmlDir: dir)
        #expect(ctx.depthWithinCourse == 0)
        #expect(ctx.courseDir.lastPathComponent == "ABC-1")
    }

    @Test("An htmlDir outside the archive root falls back safely")
    func outsideRoot() {
        let ctx = AssetPipeline.courseContext(root: root,
                                              htmlDir: URL(fileURLWithPath: "/tmp/loose/pages"))
        #expect(ctx.depthWithinCourse == 0)
        #expect(ctx.depthFromArchiveRoot == 1)
    }
}
