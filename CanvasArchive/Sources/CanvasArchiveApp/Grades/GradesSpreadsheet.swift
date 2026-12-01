//
//  GradesSpreadsheet.swift
//  CanvasArchiveApp
//
//  A course's marks as a spreadsheet (.csv), the same columns as the
//  Windows/Linux app's grades.csv.
//

import SwiftUI
import UniformTypeIdentifiers
import CanvasArchiveCore

enum GradesSpreadsheet {

    struct Row: Equatable {
        var assignment: String
        var group: String
        var score: Double?
        var outOf: Double?
        var status: String
        var classMean: Double?
        var classLow: Double?
        var classHigh: Double?
        var due: Date?
    }

    static func rows(for assignments: [Assignment]) -> [Row] {
        assignments.map { a in
            let sub = a.submission
            return Row(assignment: a.name, group: a.assignmentGroup?.name ?? "Assignments",
                       score: sub?.score, outOf: a.pointsPossible,
                       status: sub?.excused == true ? "excused" : sub?.late == true ? "late" : "",
                       classMean: a.classMean, classLow: a.classLow, classHigh: a.classHigh, due: a.dueAt)
        }
    }

    /// UTF-8 with a byte-order mark, so Excel reads accents correctly.
    static func csv(_ rows: [Row]) -> String {
        func number(_ v: Double?) -> String {
            guard let v else { return "" }
            let rounded = (v * 10).rounded() / 10
            return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
        }
        func field(_ s: String) -> String {
            s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" })
                ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }
        let iso = ISO8601DateFormatter()
        var lines = ["Assignment,Group,Score,Out of,Percent,Status,Class mean,Class low,Class high,Due"]
        for r in rows {
            let percent: String = {
                guard let s = r.score, let o = r.outOf, o > 0 else { return "" }
                return String(format: "%.1f", 100 * s / o)
            }()
            lines.append([field(r.assignment), field(r.group), number(r.score), number(r.outOf), percent, r.status,
                          number(r.classMean), number(r.classLow), number(r.classHigh),
                          r.due.map { iso.string(from: $0) } ?? ""].joined(separator: ","))
        }
        return "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
    }
}

/// Text-backed `FileDocument` for exporting the spreadsheet.
struct CSVTextDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
