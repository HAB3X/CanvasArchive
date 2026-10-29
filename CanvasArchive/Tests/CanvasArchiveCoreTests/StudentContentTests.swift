import Testing
import Foundation
@testable import CanvasArchiveCore

// Shapes from the live Griffith probes of 2026-10-28; ids and text made up.

@Suite("Quizzes, marked copies, module pages and progress")
struct StudentContentTests {

    private func quiz(_ json: String) throws -> CanvasQuizDTO {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(CanvasQuizDTO.self, from: Data(json.utf8))
    }

    @Test("A quiz page shows its settings and instructions, and says why questions are missing")
    func quizWithoutQuestions() throws {
        let q = try quiz(#"""
        {"id":36356,"title":"A1: Quiz (10%)","quiz_type":"assignment","question_count":20,
         "points_possible":10,"time_limit":30,"allowed_attempts":1,"description":"<p>Read Module 2.</p>"}
        """#)
        let html = QuizPage.html(QuizRaw(quiz: q, questions: [], questionsUnavailable: "Canvas doesn't let students download this quiz's questions, so they aren't in the archive."))
        #expect(html.contains("<h1>A1: Quiz (10%)</h1>"))
        #expect(html.contains("<th>Type</th><td>Graded quiz</td>"))
        #expect(html.contains("<th>Questions</th><td>20</td>"))
        #expect(html.contains("<th>Time limit</th><td>30 minutes</td>"))
        #expect(html.contains("<p>Read Module 2.</p>"))
        #expect(html.contains("Canvas doesn&#39;t let students") || html.contains("Canvas doesn't let students"))
    }

    @Test("A quiz page lists questions and answers when Canvas provides them")
    func quizWithQuestions() throws {
        let q = try quiz(#"{"id":1,"title":"Practice","quiz_type":"practice_quiz","allowed_attempts":-1}"#)
        let questions = try JSONDecoder().decode([CanvasQuizQuestionDTO].self, from: Data(#"""
        [{"id":5,"question_name":"Q1","question_text":"<p>What is 2+2?</p>","points_possible":1,
          "answers":[{"text":"3"},{"html":"<b>4</b>"}]}]
        """#.utf8))
        let html = QuizPage.html(QuizRaw(quiz: q, questions: questions, questionsUnavailable: nil))
        #expect(html.contains("<th>Attempts</th><td>Unlimited</td>"))
        #expect(html.contains("<h3>1. Q1 <small>(1 pts)</small></h3>"))
        #expect(html.contains("<li>3</li><li><b>4</b></li>"))
    }

    @Test("Quiz and module links resolve to their saved pages")
    func quizAndModulePaths() throws {
        let stub = ModuleItemStub.html(kind: "Quiz", title: "A1", contentID: 36356, pageSlug: nil,
                                       externalURL: nil, fileIndex: [:])
        #expect(stub.contains("../../quizzes/36356.html"))

        let r = CanvasReferenceResolver(canvasHost: "lms.griffith.edu.au", baseCourseID: 32983)
        let res = try #require(r.resolve(rawValue: "https://lms.griffith.edu.au/courses/32983/modules/185529",
                                         tag: "a", attr: "href"))
        #expect(res.rewrittenTarget == "modules/185529.html")

        let page = ModuleItemStub.moduleHTML(name: "Assessment 1", items: [(id: 9, title: "Details", indent: 1)])
        #expect(page.contains("<h1>Assessment 1</h1>"))
        #expect(page.contains(#"<a href="items/9.html">Details</a>"#))
    }

    @Test("A DocViewer session is cut from wherever the preview landed")
    func docViewerSession() throws {
        let landed = URL(string: "https://canvadocs-syd.instructure.com/1/sessions/abc.def/view?theme=dark")!
        #expect(CanvasDocViewer.sessionURL(from: landed)?.absoluteString
                == "https://canvadocs-syd.instructure.com/1/sessions/abc.def")
        #expect(CanvasDocViewer.sessionURL(from: URL(string: "https://lms.example.edu/login")!) == nil)
        #expect(CanvasDocViewer.absolute("/api/v1/canvadoc_session?blob=x",
                                         base: URL(string: "https://lms.example.edu")!)?.absoluteString
                == "https://lms.example.edu/api/v1/canvadoc_session?blob=x")
    }

    @Test("A marked copy is saved beside the marker's files, named after the submission")
    func markedCopyPath() {
        let f = AnnotatableFile(canvasID: 5676443, name: "Assessment 2 - Marcus Chandler.pdf", previewURL: "/x")
        #expect(f.plannedRelativePath.hasPrefix("submissions/feedback/5676443-"))
        #expect(f.plannedRelativePath.hasSuffix(" (marked).pdf"))
    }

    @Test("Course progress counts items and only videos written during this run")
    func courseProgress() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("media/video"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("media/video/old.mp4")
        try Data(count: 50).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: old.path)

        let progress = CourseProgress(courseDir: dir, total: 2)
        try Data(count: 100).write(to: dir.appendingPathComponent("media/video/new.mp4"))
        await progress.countVideo("media/video/new.mp4")
        await progress.countVideo("media/video/new.mp4")      // counted once
        await progress.countVideo("media/video/old.mp4")      // reused from an earlier sync
        await progress.countVideo("media/video/missing.mp4")
        let first = await progress.itemDone()
        #expect(first.completed == 1 && first.total == 2 && first.bytes == 100)
        _ = await progress.itemDone()
        #expect(await progress.itemDone().completed == 2)     // never past the total
    }

    @Test("The rate limiter counts every request it lets through")
    func requestCount() async {
        let limiter = TokenBucketRateLimiter()
        await limiter.willSend()
        await limiter.willSend()
        #expect(await limiter.snapshot.requestsSent == 2)
    }

    @Test("Every Studio video in a course is found once, from page embeds and module links")
    func studioLaunchesFoundOnce() {
        let launch = "https://school.instructuremedia.com/lti/launch?custom_arc_media_id=m-1"
        let wrapped = "https://lms.example.edu/courses/1/external_tools/retrieve?url="
            + launch.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let body = #"<iframe title="Week 1" src="\#(wrapped.replacingOccurrences(of: "&", with: "&amp;"))"></iframe>"#
        let other = #"<iframe src="https://school.instructuremedia.com/lti/launch?custom_arc_media_id=m-2"></iframe>"#
        let found = IncrementalSyncEngine.studioLaunches(
            bodies: [body, body, other],
            moduleLinks: [(url: wrapped, title: "Week 1 lecture"), (url: "https://example.com/x", title: "Web")])
        #expect(found.map(\.mediaID) == ["m-1", "m-2"])
        #expect(found.first?.title == "Week 1")
    }

    @Test("A saved Studio video is reused whatever title it was saved under")
    func savedVideoReused() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = AssetPipeline.studioVideoPath(mediaID: "m-1", title: "Week 1")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("media/video"), withIntermediateDirectories: true)
        try Data(count: 10).write(to: dir.appendingPathComponent(saved))
        #expect(AssetPipeline.savedStudioVideo(mediaID: "m-1", courseDir: dir) == saved)
        #expect(AssetPipeline.studioVideoPath(mediaID: "m-1", title: "Week 1 lecture") != saved)
        #expect(AssetPipeline.savedStudioVideo(mediaID: "m-2", courseDir: dir) == nil)
    }
}

@Suite("Organisations")
struct CourseKindTests {
    @Test("Organisations are told apart by sub-account or ORG_ code (Griffith's real values)")
    func classify() {
        #expect(CourseKind.isOrganisation(accountName: "Organisations", courseCode: "Respect at Griffith"))
        #expect(CourseKind.isOrganisation(accountName: "GBS Student Hub Organisations", courseCode: "ORG_GBS_StudentHub"))
        #expect(CourseKind.isOrganisation(accountName: "Accessibility", courseCode: "ORG_ORG_ACCESSPLUS"))
        #expect(!CourseKind.isOrganisation(accountName: "Griffith Business School",
                                           courseCode: "Engaging Australia and the Asia-Pacific (1005GBS_3235/GBS105_2234)"))
        #expect(!CourseKind.isOrganisation(accountName: nil, courseCode: "Econometric Analysis (2315AFE_3255)"))
    }
}
