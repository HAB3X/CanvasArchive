import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Planned paths agree between body links and written files")
struct PlannedPathConsistencyTests {

    @Test("A file with punctuation in its name is written where the body link points")
    func filePathMatchesResolver() throws {
        let raw = FileRaw(canvasID: 5, name: "Week 1: Intro?.pdf", folderId: 20, contentType: nil,
                          size: 1, url: nil, updatedAt: nil, lockedForUser: false,
                          hiddenForUser: false, unlockAt: nil, lockAt: nil, md5: nil)
        let layout = ArchiveLayout(root: URL(fileURLWithPath: "/tmp/arc"))
        let dir = URL(fileURLWithPath: "/tmp/arc/courses/X-1")
        let written = IncrementalSyncEngine.plannedFilePath(
            for: raw, filesDir: dir.appendingPathComponent("files"), courseDir: dir,
            folderFullNames: [20: "course files/Unit 1"], layout: layout)

        let resolver = CanvasReferenceResolver(
            canvasHost: "school.instructure.com", baseCourseID: 1,
            fileIndex: [5: FileNameHint(displayName: "Week 1: Intro?.pdf",
                                        folderPath: "course files/Unit 1")])
        let link = try #require(resolver.resolve(rawValue: "/courses/1/files/5/download",
                                                 tag: "a", attr: "href"))
        #expect(link.rewrittenTarget == written)
    }

    @Test("Module item stubs forward to the archived target")
    func stubTargets() {
        let page = ModuleItemStub.html(kind: "Page", title: "Intro", contentID: nil,
                                       pageSlug: "week-1", externalURL: nil, fileIndex: [:])
        #expect(page.contains("url=../../pages/week-1.html"))
        let asg = ModuleItemStub.html(kind: "Assignment", title: "A1", contentID: 50,
                                      pageSlug: nil, externalURL: nil, fileIndex: [:])
        #expect(asg.contains("url=../../assignments/50.html"))
        let file = ModuleItemStub.html(kind: "File", title: "Slides", contentID: 70, pageSlug: nil,
                                       externalURL: nil,
                                       fileIndex: [70: FileNameHint(displayName: "Slides.pdf",
                                                                    folderPath: "course files/Readings")])
        #expect(file.contains("url=../../files/Readings/Slides.pdf"))
    }

    @Test("External items link out; unknown ones say they were not saved; javascript: is refused")
    func stubExternal() {
        let ext = ModuleItemStub.html(kind: "ExternalUrl", title: "Site", contentID: nil, pageSlug: nil,
                                      externalURL: "https://example.com/x?a=1&b=2", fileIndex: [:])
        #expect(ext.contains("href=\"https://example.com/x?a=1&amp;b=2\""))
        let bad = ModuleItemStub.html(kind: "ExternalUrl", title: "Bad", contentID: nil, pageSlug: nil,
                                      externalURL: "javascript:alert(1)", fileIndex: [:])
        #expect(!bad.contains("javascript:"))
        #expect(bad.contains("was not saved"))
    }

    @Test("Stub paths match what the resolver rewrites module-item links to")
    func stubPath() throws {
        let r = CanvasReferenceResolver(canvasHost: "school.instructure.com", baseCourseID: 9)
        let link = try #require(r.resolve(rawValue: "/courses/9/modules/items/789", tag: "a", attr: "href"))
        #expect(link.rewrittenTarget == ModuleItemStub.relativePath(itemID: 789))
    }
}

@Suite("Archive-relative paths")
struct ArchiveRelativePathTests {
    @Test("A not-yet-written file under an existing /private/tmp root is inside the archive")
    func privateTmpAlias() throws {
        let rootPath = "/private/tmp/ca-root-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: rootPath, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: rootPath) }
        let layout = ArchiveLayout(root: URL(fileURLWithPath: rootPath, isDirectory: true))
        // Built from the path string, as the sync engine does, and not yet on disk.
        let pending = URL(fileURLWithPath: rootPath + "/courses/C-1/submissions/1-a.docx")
        #expect(layout.relativePath(for: pending) == "courses/C-1/submissions/1-a.docx")
    }
}
