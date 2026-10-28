import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Announcement and discussion attachments")
struct TopicAttachmentTests {

    private let attachments = [
        AttachmentRaw(canvasID: 9001, name: "Week 3 data.xlsx"),
        AttachmentRaw(canvasID: 9002, name: "Notes & tips.pdf"),
    ]

    @Test("Attachments are appended to the body as Canvas file links")
    func appendsLinks() throws {
        let html = try #require(IncrementalSyncEngine.withAttachments("<p>Hi</p>", attachments, courseID: 42))
        #expect(html.hasPrefix("<p>Hi</p>"))
        #expect(html.contains(#"<a href="/courses/42/files/9001/download">Week 3 data.xlsx</a>"#))
        #expect(html.contains("Notes &amp; tips.pdf"))
        #expect(IncrementalSyncEngine.withAttachments("<p>Hi</p>", [], courseID: 42) == "<p>Hi</p>")
        #expect(IncrementalSyncEngine.withAttachments(nil, [], courseID: 42) == nil)
    }

    @Test("Each attachment link resolves to a download saved under files/attachments with its real name")
    func linksResolveToDownloads() throws {
        let index = [9001: FileNameHint(displayName: "Week 3 data.xlsx",
                                        folderPath: IncrementalSyncEngine.attachmentsFolder)]
        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 42, fileIndex: index)
        let res = try #require(r.resolve(rawValue: "/courses/42/files/9001/download", tag: "a", attr: "href"))
        #expect(res.ref?.kind == .file)
        #expect(res.ref?.canvasFileID == 9001)
        #expect(res.ref?.plannedRelativePath == "files/attachments/Week 3 data.xlsx")
        #expect(res.rewrittenTarget == "files/attachments/Week 3 data.xlsx")
    }

    @Test("Reply attachments are read from both the attachments list and the legacy single attachment")
    func replyAttachmentsDecoded() throws {
        let json = """
        {"view":[{"id":1,"message":"<p>see file</p>","user_name":"A",
                  "attachments":[{"id":9001,"display_name":"a.pdf"}],
                  "replies":[{"id":2,"message":"<p>mine</p>","attachment":{"id":9002,"display_name":"b.docx"}},
                             {"id":3,"deleted":true,"attachments":[{"id":9003,"display_name":"gone.pdf"}]}]}]}
        """
        let view = try JSONDecoder().decode(DiscussionViewPayload.self, from: Data(json.utf8))
        let entries = IncrementalSyncEngine.flattenEntries(view.view ?? [], depth: 0, parent: nil)
        #expect(entries.map { $0.attachments.map(\.name) } == [["a.pdf"], ["b.docx"], []])
    }
}

@Suite("Files found by id")
struct FilesByIDTests {

    @Test("File ids are read from every Canvas file link shape in a body")
    func referencedIDs() {
        let html = """
        <a href="/courses/9/files/9311773?wrap=1">a</a>
        <a href="https://lms.griffith.edu.au/files/42/download?download_frd=1">b</a>
        <img src="/courses/9/files/7/preview"> <a href="/courses/9/files">all</a>
        """
        #expect(IncrementalSyncEngine.referencedFileIDs(inHTML: html) == [9311773, 42, 7])
    }

    @Test("Files that would land on the same path get their id added; unique names are untouched")
    func clashingNames() {
        func raw(_ id: Int, _ name: String, folder: Int? = nil) -> FileRaw {
            FileRaw(canvasID: id, name: name, folderId: folder, contentType: nil, size: 0, url: nil,
                    updatedAt: nil, lockedForUser: false, hiddenForUser: false,
                    unlockAt: nil, lockAt: nil, md5: nil)
        }
        let out = IncrementalSyncEngine.disambiguatedNames(
            [raw(1, "Week 1.pdf"), raw(2, "Week 1.pdf"), raw(3, "Notes.docx"), raw(4, "WEEK 1.PDF", folder: 5)],
            folderFullNames: [5: "course files/Other"])
        #expect(out.map(\.name) == ["Week 1 (1).pdf", "Week 1 (2).pdf", "Notes.docx", "WEEK 1.PDF"])
    }
}
