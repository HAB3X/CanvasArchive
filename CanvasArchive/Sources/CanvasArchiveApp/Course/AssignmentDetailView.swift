//
//  AssignmentDetailView.swift
//  CanvasArchiveApp
//
//  Prompt HTML, key dates, the rubric (with earned points when graded) and the
//  student's own submission (type, files, score/grade).
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct AssignmentDetailView: View {
    let assignmentID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var env

    private var assignment: Assignment? { modelContext.model(for: assignmentID) as? Assignment }

    var body: some View {
        Group {
            if let assignment {
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.xl) {
                        headerBlock(assignment)
                        promptBlock(assignment)
                        if !assignment.rubric.isEmpty { rubricBlock(assignment) }
                        submissionBlock(assignment)
                        if let sub = assignment.submission, !sub.comments.isEmpty {
                            feedbackBlock(sub)
                        }
                    }
                    .padding(Spacing.l)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                EmptyStateView(title: "Assignment Unavailable", message: "", systemImage: "square.and.pencil")
            }
        }
        .navigationTitle("Assignment")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: Header

    private func headerBlock(_ a: Assignment) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(a.name).font(.title2.bold())

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.l) {
                    dateColumn("Due", a.dueAt)
                    dateColumn("Available", a.unlockAt)
                    dateColumn("Until", a.lockAt)
                    if let points = a.pointsPossible {
                        VStack(alignment: .leading) {
                            Text("Points").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            Text(points.formatted()).font(.callout.weight(.medium)).lineLimit(1)
                        }
                        .fixedSize()
                    }
                    if let group = a.assignmentGroup, group.weightPercent > 0 {
                        VStack(alignment: .leading) {
                            Text("Weight").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            Text("\(group.weightPercent.formatted())% (\(group.name))")
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 220, alignment: .leading)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !a.submissionTypes.isEmpty {
                HStack(spacing: Spacing.xs) {
                    ForEach(a.submissionTypes, id: \.self) { type in
                        Badge(text: prettyType(type), tint: Palette.info)
                    }
                }
            }
            if let lock = a.lockStatus, lock.lockedForUser {
                Label(lock.lockExplanation ?? "Locked", systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(Palette.warn)
            }
            Toggle(isOn: Binding(get: { a.hasApprovedExtension },
                                 set: { a.hasApprovedExtension = $0 })) {
                Label("Approved Extension", systemImage: "calendar.badge.clock")
            }
            .toggleStyle(.switch)
            .help("Marks this assignment so a late submission shows as \"Extended\" instead of \"Late\" in the Calendar view.")
        }
    }

    private func dateColumn(_ label: String, _ date: Date?) -> some View {
        VStack(alignment: .leading) {
            Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Text(date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—")
                .font(.callout.weight(.medium))
                .lineLimit(1)
        }
        .fixedSize()
    }

    // MARK: Prompt

    @ViewBuilder private func promptBlock(_ a: Assignment) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            SectionHeader("Prompt")
            if let local = a.localPath, let url = env.url(forRelativePath: local) {
                LocalHTMLView(source: .file(url), readAccessRoot: env.archiveRoot)
                    .frame(minHeight: 240)
            } else if let html = a.descriptionHTML, !html.isEmpty {
                LocalHTMLView(source: .inline(html: html), readAccessRoot: env.archiveRoot)
                    .frame(minHeight: 240)
            } else {
                Text("No prompt recorded.").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Rubric

    private func rubricBlock(_ a: Assignment) -> some View {
        let criteria = a.rubric.sorted { $0.position < $1.position }
        let earned = criteria.compactMap(\.earnedPoints).reduce(0, +)
        let possible = criteria.map(\.points).reduce(0, +)
        return VStack(alignment: .leading, spacing: Spacing.s) {
            SectionHeader("Rubric") {
                Text("\(earned.formatted()) / \(possible.formatted()) pts")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: Spacing.m, verticalSpacing: Spacing.s) {
                GridRow {
                    Text("Criterion").gridColumnAlignment(.leading)
                    Text("Earned")
                    Text("Out of")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                Divider()
                ForEach(criteria) { c in
                    GridRow {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.descriptionText)
                            if let comments = c.earnedComments, !comments.isEmpty {
                                Text(comments).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Text(c.earnedPoints.map { $0.formatted() } ?? "—")
                        Text(c.points.formatted())
                    }
                    Divider()
                }
            }
        }
    }

    // MARK: Submission

    @ViewBuilder private func submissionBlock(_ a: Assignment) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            SectionHeader("Your Submission")
            if let sub = a.submission {
                SubmissionStatusBadge(submission: sub)

                Grid(alignment: .leading, horizontalSpacing: Spacing.m, verticalSpacing: Spacing.xs) {
                    if let type = sub.submissionType {
                        GridRow { Text("Type").foregroundStyle(.secondary); Text(prettyType(type)) }
                    }
                    if let submitted = sub.submittedAt {
                        GridRow { Text("Submitted").foregroundStyle(.secondary)
                                  Text(submitted.formatted(date: .abbreviated, time: .shortened)) }
                    }
                    if let score = sub.score {
                        GridRow { Text("Score").foregroundStyle(.secondary)
                                  Text("\(score.formatted())\(a.pointsPossible.map { " / \($0.formatted())" } ?? "")") }
                    }
                    if let grade = sub.grade {
                        GridRow { Text("Grade").foregroundStyle(.secondary); Text(grade) }
                    }
                    if let attempt = sub.attempt {
                        GridRow { Text("Attempt").foregroundStyle(.secondary); Text("\(attempt)") }
                    }
                }
                .font(.callout)

                if let body = sub.bodyHTML, !body.isEmpty {
                    Text(body.plainTextFromHTML)
                        .font(.body).textSelection(.enabled)
                        .padding(Spacing.s)
                        .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.s))
                }

                if !sub.attachments.isEmpty {
                    Text("Uploaded files").font(.caption).foregroundStyle(.secondary)
                    ForEach(sub.attachments) { AssetLinkButton(asset: $0) }
                }

                NavigationLink {
                    SubmissionReceiptView(assignment: a)
                } label: {
                    Label("Full submission receipt", systemImage: "doc.text.magnifyingglass")
                        .font(.callout)
                }
                .padding(.top, Spacing.xs)
            } else {
                Text("No submission on record.").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Marker feedback

    private func feedbackBlock(_ sub: Submission) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            SectionHeader("Marker Feedback")
            ForEach(sub.comments.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }) { comment in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(comment.authorName ?? "Instructor")
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: Spacing.s)
                        if let date = comment.createdAt {
                            Text(date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    Text(comment.comment).font(.body).textSelection(.enabled)
                }
                .padding(Spacing.s)
                .background(Palette.cardBackground, in: RoundedRectangle(cornerRadius: Radius.s))
            }
        }
    }

    private func prettyType(_ raw: String) -> String {
        switch raw {
        case "online_text_entry": "Text entry"
        case "online_upload": "File upload"
        case "online_url": "Website URL"
        case "media_recording": "Media recording"
        case "online_quiz": "Quiz"
        case "discussion_topic": "Discussion"
        case "none": "No submission"
        case "external_tool": "External tool"
        default: raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
