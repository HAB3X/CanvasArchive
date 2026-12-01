import Foundation

// =============================================================================
// NewQuizzes.swift
//
// A Canvas New Quiz is an assignment (`is_quiz_lti_assignment`) whose
// questions live in the separate New Quizzes service. Its page says so, and
// keeps the quiz's instructions when that service shares them with students
// (`GET /api/quiz/v1/courses/:id/quizzes/:assignment_id`, Canvas's documented
// New Quizzes API). Many schools don't; then only the note is added. The
// Windows/Linux app's engine.new_quiz_html does the same.
// =============================================================================

public enum NewQuizzes {

    /// The quiz's instructions, or nil when the service won't say.
    static func instructions(api: any CanvasAPIProviding, courseID: Int, assignmentID: Int) async -> String? {
        let url = api.environment.baseURL.appending(path: "api/quiz/v1/courses/\(courseID)/quizzes/\(assignmentID)")
        guard let (data, response) = try? await api.optionalData(for: CanvasRequest(absoluteURL: url)),
              (200..<300).contains(response.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["instructions"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    public static func noteHTML(instructions: String?) -> String {
        var html = "<p class=\"canvas-archive-note\"><strong>Canvas New Quiz.</strong> The questions and your answers "
            + "stay in Canvas; this copy keeps the quiz details, your score and any feedback.</p>\n"
        if let instructions {
            html += "<section class=\"quiz-instructions\"><h2>Quiz instructions</h2>\n\(instructions)</section>\n"
        }
        return html
    }
}
