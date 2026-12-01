//
//  AssignmentListView.swift
//  CanvasArchiveApp
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct AssignmentListView: View {
    let courseCanvasID: Int

    @Query(sort: \Assignment.dueAt) private var all: [Assignment]
    @State private var exporting = false

    private var assignments: [Assignment] {
        all.filter { $0.course?.canvasID == courseCanvasID }
    }

    var body: some View {
        Group {
            if assignments.isEmpty {
                EmptyStateView(title: "No Assignments",
                               message: "This course has no assignments, or they haven't been synced.",
                               systemImage: "square.and.pencil")
            } else {
                List(assignments) { assignment in
                    NavigationLink {
                        AssignmentDetailView(assignmentID: assignment.persistentModelID)
                    } label: {
                        row(assignment)
                    }
                }
            }
        }
        .navigationTitle("Assignments")
        .toolbar {
            if !assignments.isEmpty {
                Button { exporting = true } label: {
                    Label("Export Grades", systemImage: "tablecells")
                }
                .help("Save every assignment's mark, with the class's statistics where shown, as a spreadsheet.")
            }
        }
        .fileExporter(isPresented: $exporting,
                      document: CSVTextDocument(text: GradesSpreadsheet.csv(GradesSpreadsheet.rows(for: assignments))),
                      contentType: .commaSeparatedText,
                      defaultFilename: "Grades") { _ in }
    }

    private func row(_ a: Assignment) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(a.name).font(.headline).lineLimit(2)
            HStack(spacing: Spacing.s) {
                if let due = a.dueAt {
                    Label(due.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                } else {
                    Label("No due date", systemImage: "calendar")
                }
                if let points = a.pointsPossible {
                    Text("· \(points.formatted()) pts")
                }
                if let mean = a.classMean {
                    Text("· class mean \(mean.formatted(.number.precision(.fractionLength(0...1))))"
                         + (a.classLow.map { ", low \($0.formatted())" } ?? "")
                         + (a.classHigh.map { ", high \($0.formatted())" } ?? ""))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let sub = a.submission {
                SubmissionStatusBadge(submission: sub)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Small graded/submitted indicator used in the list and detail header.
struct SubmissionStatusBadge: View {
    let submission: Submission

    var body: some View {
        switch submission.workflowState {
        case "graded":
            Badge(text: gradeText, systemImage: "checkmark.seal.fill", tint: Palette.ok)
        case "submitted", "pending_review":
            Badge(text: submission.late ? "Submitted late" : "Submitted",
                  systemImage: "paperplane.fill",
                  tint: submission.late ? Palette.warn : Palette.info)
        default:
            Badge(text: submission.excused ? "Excused" : "Not submitted",
                  systemImage: "circle.dashed", tint: Palette.neutral)
        }
    }

    private var gradeText: String {
        if let grade = submission.grade { return "Grade: \(grade)" }
        if let score = submission.score { return "Score: \(score.formatted())" }
        return "Graded"
    }
}
