import Testing
import Foundation
@testable import CanvasArchiveApp

@Suite("Grades as a spreadsheet")
struct GradesSpreadsheetTests {
    @Test("Same columns as the Windows/Linux app; quotes, percent and class statistics")
    func csv() {
        let due = ISO8601DateFormatter().date(from: "2026-09-01T00:00:00Z")
        let text = GradesSpreadsheet.csv([
            .init(assignment: "Assignment 1: Essay, part \"A\"", group: "Essays", score: 33, outOf: 40, status: "late",
                  classMean: 28.44, classLow: 12, classHigh: 39, due: due),
            .init(assignment: "Quiz", group: "Quizzes", score: nil, outOf: 10, status: "",
                  classMean: nil, classLow: nil, classHigh: nil, due: nil),
        ])
        let lines = text.dropFirst().split(separator: "\r\n").map(String.init)
        #expect(text.hasPrefix("\u{FEFF}Assignment,Group,Score,Out of,Percent,Status,Class mean,Class low,Class high,Due"))
        #expect(lines[1] == #""Assignment 1: Essay, part ""A""",Essays,33,40,82.5,late,28.4,12,39,2026-09-01T00:00:00Z"#)
        #expect(lines[2] == "Quiz,Quizzes,,10,,,,,,")
    }
}
