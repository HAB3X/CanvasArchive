//
//  DegreeStatsView.swift
//  CanvasArchiveApp
//
//  Overall academic statistics: course counts by status, degree timeline
//  span, submission on-time rate, and a grade distribution chart.
//

import SwiftUI
import SwiftData
import Charts
import CanvasArchiveCore

struct DegreeStatsView: View {
    @Query(sort: \Course.startAt) private var courses: [Course]
    @Environment(AppEnvironment.self) private var env
    @AppStorage(GradeCountryPreference.key) private var gradeCountryRaw = GradeCountry.australia.rawValue

    private var country: GradeCountry { GradeCountry(rawValue: gradeCountryRaw) ?? .australia }
    private var termDefs: [TermDefinition] { env.currentArchiveRecord()?.termDefinitions ?? [] }
    private func status(_ course: Course) -> CourseTimeline.Status {
        CourseTimeline.status(CourseTimeline.resolve(course: course, termDefinitions: termDefs))
    }

    var body: some View {
        Group {
            if courses.isEmpty {
                EmptyStateView(title: "No Courses Yet", message: "Sync some courses to see stats here.",
                               systemImage: "chart.bar.xaxis")
            } else {
                Form {
                    courseCountsSection
                    progressSection
                    timelineSection
                    submissionsSection
                    gradeDistributionSection
                }
                .formStyle(.grouped)
            }
        }
        .navigationTitle("Degree Stats")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: Course counts

    private var active: [Course] { courses.filter { $0.outcome == .active } }
    private var upcoming: [Course] { active.filter { status($0) == .upcoming } }
    private var inProgress: [Course] { active.filter { status($0) == .inProgress } }
    private var completed: [Course] { active.filter { status($0) == .completed } }
    private var dropped: [Course] { courses.filter { $0.outcome == .dropped } }
    private var failed: [Course] { courses.filter { $0.outcome == .failed } }

    @ViewBuilder private var courseCountsSection: some View {
        Section("Courses") {
            LabeledContent("Total", value: "\(courses.count)")
            if !upcoming.isEmpty {
                LabeledContent("Upcoming", value: "\(upcoming.count)")
            }
            LabeledContent("In Progress", value: "\(inProgress.count)")
            LabeledContent("Completed", value: "\(completed.count)")
            LabeledContent("Dropped / Withdrawn", value: "\(dropped.count)")
            LabeledContent("Failed", value: "\(failed.count)")
        }
    }

    // MARK: Progress

    @ViewBuilder private var progressSection: some View {
        if !inProgress.isEmpty {
            Section {
                ForEach(inProgress) { course in
                    let resolved = CourseTimeline.resolve(course: course, termDefinitions: termDefs)
                    if let percent = CourseTimeline.percentElapsed(resolved) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(course.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: Spacing.s)
                                Text("\(percent.formatted(.number.precision(.fractionLength(0))))%")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            ProgressView(value: percent, total: 100)
                        }
                    }
                }
            } header: {
                Text("Term Progress")
            } footer: {
                Text("Set exact term/course dates in Settings → Academic Terms for accuracy — otherwise this is estimated from each course's sync start date.")
            }
        }
    }

    // MARK: Timeline

    @ViewBuilder private var timelineSection: some View {
        if let earliest = courses.compactMap(\.startAt).min() {
            Section("Degree Timeline") {
                let years = Date.now.timeIntervalSince(earliest) / (365.25 * 24 * 3600)
                LabeledContent("Enrolled", value: "\(earliest.formatted(.dateTime.month(.abbreviated).year())) – Present")
                LabeledContent("Span", value: "\(years.formatted(.number.precision(.fractionLength(1)))) years")
            }
        }
    }

    // MARK: Submissions

    private var allAssignments: [Assignment] { courses.flatMap(\.assignments) }
    private var withDueDate: [Assignment] { allAssignments.filter { $0.dueAt != nil } }
    private var submitted: [Assignment] { allAssignments.filter { $0.submission?.submittedAt != nil } }
    private var pending: [Assignment] { allAssignments.filter { $0.submission?.submittedAt == nil } }
    private var onTimeCount: Int {
        submitted.filter { !($0.submission?.late ?? false) }.count
    }
    private var lateCount: Int {
        submitted.filter { $0.submission?.late ?? false }.count
    }
    private var onTimeRate: Double? {
        guard !submitted.isEmpty else { return nil }
        return Double(onTimeCount) / Double(submitted.count) * 100
    }

    @ViewBuilder private var submissionsSection: some View {
        Section("Submissions") {
            LabeledContent("Submitted", value: "\(submitted.count)")
            LabeledContent("Pending", value: "\(pending.count)")
            LabeledContent("On-Time Rate", value: onTimeRate.map { "\($0.formatted(.number.precision(.fractionLength(1))))%" } ?? "—")
            LabeledContent("Late Submissions", value: "\(lateCount)")
        }
    }

    // MARK: Grade distribution

    private struct GradeCount: Identifiable {
        var id: String { label }
        var label: String
        var count: Int
    }

    private var gradeDistribution: [GradeCount] {
        let bands = GradeScaleEngine.bands(for: country).sorted { $0.minPercent > $1.minPercent }
        var counts: [String: Int] = [:]
        for label in bands.map(\.label) { counts[label] = 0 }
        for course in courses where !course.isDropped {
            guard let percent = course.weightedPercentage else { continue }
            let label = GradeScaleEngine.label(for: percent, country: country)
            counts[label, default: 0] += 1
        }
        return bands.map { GradeCount(label: $0.label, count: counts[$0.label] ?? 0) }
    }

    @ViewBuilder private var gradeDistributionSection: some View {
        Section("Grade Distribution") {
            let gradedCount = gradeDistribution.reduce(0) { $0 + $1.count }
            if gradedCount == 0 {
                Text("No graded courses yet.").foregroundStyle(.secondary)
            } else {
                Chart(gradeDistribution) { row in
                    BarMark(x: .value("Grade", row.label), y: .value("Courses", row.count))
                        .foregroundStyle(Palette.info)
                        .annotation(position: .top) {
                            if row.count > 0 {
                                Text("\(row.count)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                }
                .frame(height: 180)
                .padding(.vertical, Spacing.s)
            }
        }
    }
}
