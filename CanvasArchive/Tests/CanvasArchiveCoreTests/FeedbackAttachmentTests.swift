import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Instructor feedback files")
struct FeedbackAttachmentTests {

    @Test("Comment attachments and media comments become download refs")
    func feedbackRefs() throws {
        let json = """
        {"id": 1, "attempt": 1, "attachments": [{"id": 80, "display_name": "essay.docx", "url": "https://x/files/80/download"}],
         "submission_comments": [
           {"id": 5, "author_name": "Prof", "comment": "Nice",
            "attachments": [{"id": 82, "display_name": "marked up.pdf", "url": "https://x/files/82/download"}]},
           {"id": 6, "author_name": "Prof", "comment": "",
            "media_comment": {"url": "https://x/media/mc1", "media_type": "audio", "media_id": "m_1"}}]}
        """
        let dto = try CanvasJSON.decoder().decode(CanvasDTO.Submission.self, from: Data(json.utf8))
        let draft = try #require(IncrementalSyncEngine.submissionDraft(from: dto))
        let paths = draft.attachmentRefs.map(\.plannedRelativePath)
        #expect(paths.contains { $0.hasPrefix("submissions/80-") })
        #expect(paths.contains("submissions/feedback/82-marked up.pdf"))
        let media = try #require(draft.attachmentRefs.first { $0.kind == .media })
        #expect(media.originalURL == "https://x/media/mc1")
        #expect(media.plannedRelativePath.hasPrefix("submissions/feedback/media-"))
        #expect(media.plannedRelativePath.hasSuffix(".mp3"))
    }
}
