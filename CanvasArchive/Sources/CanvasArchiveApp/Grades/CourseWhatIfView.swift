//
//  CourseWhatIfView.swift
//  CanvasArchiveApp
//
//  Course-level forecasting: "what do I need on this not-yet-graded
//  assignment to land a target grade?" Solved exactly (see WhatIfEngine),
//  not approximated.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct CourseWhatIfView: View {
    let courseID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @AppStorage(GradeCountryPreference.key) private var gradeCountryRaw = GradeCountry.australia.rawValue

    @State private var targetPercent: Double = 85
    @State private var selectedAssignmentID: PersistentIdentifier?

    private var course: Course? { modelContext.model(for: courseID) as? Course }
    private var country: GradeCountry { GradeCountry(rawValue: gradeCountryRaw) ?? .australia }

    /// Only assignments with points and no score yet make sense as a
    /// solve-for target — a graded item's score is fixed, not a variable.
    private func ungradedAssignments(_ course: Course) -> [Assignment] {
        course.assignments
            .filter { ($0.pointsPossible ?? 0) > 0 && $0.submission?.score == nil }
            .sorted { ($0.dueAt ?? .distantFuture) < ($1.dueAt ?? .distantFuture) }
    }

    var body: some View {
        Group {
            if let course {
                Form {
                    currentSection(course)
                    targetSection(course)
                    if !course.gradingScale.isEmpty {
                        Section("Grading scale") {
                            ForEach(course.gradingScale, id: \.name) { band in
                                LabeledContent(band.name,
                                               value: (band.value * 100).formatted(.number.precision(.fractionLength(0...1))) + "% and above")
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            } else {
                EmptyStateView(title: "Course Unavailable", message: "", systemImage: "chart.line.uptrend.xyaxis")
            }
        }
        .navigationTitle("What-If")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func currentSection(_ course: Course) -> some View {
        Section("Current") {
            if let percent = course.weightedPercentage {
                LabeledContent("Weighted Total", value: "\(percent.formatted(.number.precision(.fractionLength(1))))%")
                LabeledContent("Grade", value: GradeScaleEngine.label(for: percent, country: country))
            } else {
                Text("Nothing graded yet in this course.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func targetSection(_ course: Course) -> some View {
        let candidates = ungradedAssignments(course)
        if candidates.isEmpty {
            Section {
                Text("Every gradeable assignment in this course already has a score — nothing left to solve for.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section {
                Picker("Assignment", selection: $selectedAssignmentID) {
                    Text("Choose one…").tag(PersistentIdentifier?.none)
                    ForEach(candidates) { a in
                        Text(a.name).tag(PersistentIdentifier?.some(a.persistentModelID))
                    }
                }
                Stepper(value: $targetPercent, in: 0...100, step: 1) {
                    LabeledContent("Target overall grade", value: "\(targetPercent.formatted(.number.precision(.fractionLength(0))))%")
                }

                if let id = selectedAssignmentID, let target = candidates.first(where: { $0.persistentModelID == id }) {
                    result(for: target, course: course)
                }
            } header: {
                Text("What score do I need?")
            } footer: {
                Text("Solves exactly for the score needed on the chosen assignment, given everything else already graded, to reach the target overall percentage.")
            }
        }
    }

    @ViewBuilder private func result(for assignment: Assignment, course: Course) -> some View {
        let groups = course.whatIfGroups
        if let result = WhatIfEngine.requiredScore(groups: groups, targetItemID: assignment.canvasID,
                                                    targetPercent: targetPercent) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if result.isAchievable {
                    Label("Need \(result.requiredPoints.formatted(.number.precision(.fractionLength(1)))) / \(assignment.pointsPossible?.formatted() ?? "—") points (\(result.requiredPercentOfItem.formatted(.number.precision(.fractionLength(1))))%) on \(assignment.name).",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Palette.ok)
                } else if result.requiredPoints < 0 {
                    Label("Target already clinched regardless of \(assignment.name).",
                          systemImage: "checkmark.seal.fill")
                        .foregroundStyle(Palette.ok)
                } else {
                    Label("Not reachable — would need \(result.requiredPercentOfItem.formatted(.number.precision(.fractionLength(0))))% on \(assignment.name), more than 100%.",
                          systemImage: "xmark.circle.fill")
                        .foregroundStyle(Palette.bad)
                }
            }
            .font(.callout)
        } else {
            Text("This assignment isn't in a weighted group with a nonzero weight, so a target can't be solved for it.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

}
