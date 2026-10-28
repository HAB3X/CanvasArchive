import Foundation

/// A classic quiz as fetched for the archive. Students can read a quiz's
/// settings and instructions, but Canvas usually refuses them its questions
/// (verified at Griffith 2026-10-28: 403 on `.../quizzes/:id/questions`), so
/// `questionsUnavailable` says why when there are none.
struct QuizRaw: Sendable {
    var quiz: CanvasQuizDTO
    var questions: [CanvasQuizQuestionDTO]
    var questionsUnavailable: String?
}

/// Renders a `QuizRaw` as the body of an archived quiz page.
enum QuizPage {

    static func html(_ raw: QuizRaw) -> String {
        let q = raw.quiz
        var rows: [(String, String)] = []
        if let type = q.quizType { rows.append(("Type", typeName(type))) }
        if let n = q.questionCount { rows.append(("Questions", "\(n)")) }
        if let p = q.pointsPossible { rows.append(("Points", format(p))) }
        if let t = q.timeLimit, t > 0 { rows.append(("Time limit", "\(t) minutes")) }
        if let a = q.allowedAttempts { rows.append(("Attempts", a < 0 ? "Unlimited" : "\(a)")) }
        if let due = q.dueAt { rows.append(("Due", due.formatted(date: .abbreviated, time: .shortened))) }

        var out = "<h1>\(HTMLParsing.encodeText(q.title ?? "Quiz"))</h1>\n"
        if !rows.isEmpty {
            out += "<table class=\"canvas-archive-quiz-details\">"
                + rows.map { "<tr><th>\(HTMLParsing.encodeText($0.0))</th><td>\(HTMLParsing.encodeText($0.1))</td></tr>" }.joined()
                + "</table>\n"
        }
        if let description = q.description, !description.isEmpty {
            out += "<h2>Instructions</h2>\n\(description)\n"
        }
        out += "<h2>Questions</h2>\n"
        if raw.questions.isEmpty {
            out += "<p class=\"canvas-archive-note\">\(HTMLParsing.encodeText(raw.questionsUnavailable ?? "This quiz has no questions."))</p>\n"
        } else {
            for (i, question) in raw.questions.enumerated() {
                out += "<section class=\"canvas-archive-quiz-question\"><h3>\(i + 1). "
                    + HTMLParsing.encodeText(question.questionName ?? "Question")
                    + (question.pointsPossible.map { " <small>(\(format($0)) pts)</small>" } ?? "")
                    + "</h3>\n\(question.questionText ?? "")\n"
                let answers = (question.answers ?? []).compactMap { $0.html?.isEmpty == false ? $0.html : $0.text.map(HTMLParsing.encodeText) }
                if !answers.isEmpty {
                    out += "<ul>" + answers.map { "<li>\($0)</li>" }.joined() + "</ul>\n"
                }
                out += "</section>\n"
            }
        }
        return out
    }

    private static func typeName(_ raw: String) -> String {
        switch raw {
        case "assignment": "Graded quiz"
        case "practice_quiz": "Practice quiz"
        case "graded_survey": "Graded survey"
        case "survey": "Survey"
        default: raw
        }
    }

    private static func format(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }
}
