//
//  SubmissionReceiptView.swift
//  CanvasArchiveApp
//
//  A printable-style "receipt" for the student's own submission to one
//  assignment: when it was submitted, its workflow state, the score / grade if
//  it has been marked, and a table of every uploaded file with size and SHA-256.
//
//  Reachable today from the synthetic "Submissions" group in the files tree
//  (see `SubmissionsFolderView` in FilesTreeView.swift). Wiring a link in from
//  `AssignmentDetailView` is left to that file's owner — this view stands alone.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

/// Resolves the student-uploaded attachments for an assignment's submission,
/// de-duplicated. Shared by `SubmissionReceiptView` and `SubmissionsFolderView`.
enum SubmissionFiles {
    static func assets(for assignment: Assignment) -> [LocalAsset] {
        var seen = Set<UUID>()
        var result: [LocalAsset] = []

        func add(_ asset: LocalAsset) {
            if seen.insert(asset.id).inserted { result.append(asset) }
        }

        if let submission = assignment.submission {
            submission.attachments.forEach(add)
        }
        for asset in assignment.assets
        where asset.role == .submissionUpload || asset.relativePath.hasPrefix("submissions/") {
            add(asset)
        }
        return result
    }
}

struct SubmissionReceiptView: View {
    let assignment: Assignment

    @Environment(AppEnvironment.self) private var env

    private var submission: Submission? { assignment.submission }
    private var files: [LocalAsset] { SubmissionFiles.assets(for: assignment) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                summaryBlock
                filesBlock
            }
            .padding(Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Submission Receipt")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: Summary

    @ViewBuilder private var summaryBlock: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(assignment.name).font(.title2.bold())

            if let submission {
                SubmissionStatusBadge(submission: submission)

                Grid(alignment: .leading, horizontalSpacing: Spacing.m, verticalSpacing: Spacing.xs) {
                    receiptRow("Submitted",
                               submission.submittedAt.map { $0.formatted(date: .abbreviated, time: .standard) }
                               ?? "Not submitted")
                    if let state = submission.workflowState {
                        receiptRow("State", prettyState(state))
                    }
                    if let type = submission.submissionType {
                        receiptRow("Type", type.replacingOccurrences(of: "_", with: " ").capitalized)
                    }
                    if let attempt = submission.attempt {
                        receiptRow("Attempt", "\(attempt)")
                    }
                    if submission.late { receiptRow("Late", "Yes") }
                    if submission.excused { receiptRow("Excused", "Yes") }
                    if let score = submission.score {
                        receiptRow("Score",
                                   "\(score.formatted())\(assignment.pointsPossible.map { " / \($0.formatted())" } ?? "")")
                    }
                    if let grade = submission.grade {
                        receiptRow("Grade", grade)
                    }
                    if let gradedAt = submission.gradedAt {
                        receiptRow("Graded", gradedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .font(.callout)
            } else {
                Text("No submission on record for this assignment.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func receiptRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    // MARK: Files

    @ViewBuilder private var filesBlock: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            SectionHeader("Submitted Files") {
                Text("\(files.count)").font(.caption).foregroundStyle(.secondary)
            }

            if files.isEmpty {
                Text("No uploaded files.").foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: Spacing.m, verticalSpacing: Spacing.s) {
                    GridRow {
                        Text("File").gridColumnAlignment(.leading)
                        Text("Size")
                        Text("SHA-256")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    Divider()
                    ForEach(files) { asset in
                        GridRow {
                            Text(fileName(asset))
                                .lineLimit(2)
                            Text(sizeText(asset))
                                .monospacedDigit()
                            Text(asset.sha256 ?? "—")
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        Divider()
                    }
                }
            }
        }
    }

    // MARK: Helpers

    private func fileName(_ asset: LocalAsset) -> String {
        URL(filePath: asset.relativePath).lastPathComponent
    }

    private func sizeText(_ asset: LocalAsset) -> String {
        if asset.sizeBytes > 0 { return Format.bytes(asset.sizeBytes) }
        if let url = env.url(forRelativePath: asset.relativePath),
           let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
            return Format.bytes(Int64(size))
        }
        return "—"
    }

    private func prettyState(_ raw: String) -> String {
        switch raw {
        case "submitted": "Submitted"
        case "graded": "Graded"
        case "pending_review": "Pending review"
        case "unsubmitted": "Unsubmitted"
        default: raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
