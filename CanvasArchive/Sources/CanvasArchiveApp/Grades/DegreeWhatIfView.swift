//
//  DegreeWhatIfView.swift
//  CanvasArchiveApp
//
//  Global forecasting: current cumulative WAM/GPA, per-course exclusion
//  toggles ("what's my WAM without this one"), and a simulator for how many
//  future courses at an assumed grade it'd take to hit a target.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct DegreeWhatIfView: View {
    @Query(sort: \Course.name) private var courses: [Course]
    @AppStorage(GradeCountryPreference.key) private var gradeCountryRaw = GradeCountry.australia.rawValue

    /// Session-only simulation toggle — separate from `Course.isDropped`
    /// (a real, persisted "this course was withdrawn" flag you set from the
    /// course's own menu). This is just "hide it from the number for a
    /// moment," not a permanent record change.
    @State private var excludedIDs: Set<Int> = []

    @State private var targetWAM: Double = 75
    @State private var hypotheticalGrade: Double = 80
    @State private var hypotheticalCount: Int = 3

    private var country: GradeCountry { GradeCountry(rawValue: gradeCountryRaw) ?? .australia }
    private var marks: [DegreeRollup.CourseMark] { courses.courseMarks(excluding: excludedIDs) }
    private var currentWAM: Double? { DegreeRollup.wam(marks) }
    private var currentGPA: Double? { DegreeRollup.cumulativeGPA(marks, country: country) }

    var body: some View {
        Group {
            if courses.isEmpty {
                EmptyStateView(title: "No Courses Yet", message: "Sync some courses to see forecasts here.",
                               systemImage: "chart.line.uptrend.xyaxis")
            } else {
                Form {
                    currentSection
                    exclusionSection
                    simulatorSection
                }
                .formStyle(.grouped)
            }
        }
        .navigationTitle("Degree What-If")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: Current standing

    @ViewBuilder private var currentSection: some View {
        Section("Current Standing") {
            LabeledContent("WAM", value: currentWAM.map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "—")
            if country.gpaScaleMax != nil {
                LabeledContent("GPA", value: currentGPA.map { $0.formatted(.number.precision(.fractionLength(2))) } ?? "—")
            }
            LabeledContent("Courses counted", value: "\(marks.filter { $0.percent != nil && !$0.isDropped && !excludedIDs.contains($0.courseCanvasID) }.count) of \(courses.count)")
        }
    }

    // MARK: Exclusions

    @ViewBuilder private var exclusionSection: some View {
        Section {
            ForEach(courses.sorted { $0.name < $1.name }) { course in
                Toggle(isOn: exclusionBinding(for: course)) {
                    HStack(spacing: Spacing.xs) {
                        Text(course.name)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if course.isDropped {
                            Badge(text: "Dropped", tint: Palette.warn)
                        } else if course.isFailed {
                            Badge(text: "Failed", tint: Palette.bad)
                        }
                        Spacer(minLength: Spacing.s)
                        if let p = course.weightedPercentage {
                            Text(p.formatted(.number.precision(.fractionLength(1))) + "%")
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        } else {
                            Text("Ungraded")
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                }
                .disabled(course.isDropped)
            }
        } header: {
            Text("Include in WAM/GPA")
        } footer: {
            Text("Dropped courses (set from the course's own menu) are always excluded. Uncheck any other course here to see your WAM/GPA without it — this doesn't change anything permanently.")
        }
    }

    private func exclusionBinding(for course: Course) -> Binding<Bool> {
        Binding(
            get: { !excludedIDs.contains(course.canvasID) },
            set: { included in
                if included { excludedIDs.remove(course.canvasID) }
                else { excludedIDs.insert(course.canvasID) }
            }
        )
    }

    // MARK: Simulator

    @ViewBuilder private var simulatorSection: some View {
        Section {
            Stepper(value: $hypotheticalGrade, in: 0...100, step: 1) {
                LabeledContent("Assumed grade for future courses", value: "\(hypotheticalGrade.formatted(.number.precision(.fractionLength(0))))%")
            }
            Stepper(value: $hypotheticalCount, in: 0...20) {
                LabeledContent("Number of future courses", value: "\(hypotheticalCount)")
            }
            let projection = WhatIfEngine.projectWAM(currentCourses: marks,
                                                      hypotheticalCourseCount: hypotheticalCount,
                                                      hypotheticalGradePercent: hypotheticalGrade)
            LabeledContent("Projected WAM") {
                Text(projection.projectedWAM.formatted(.number.precision(.fractionLength(1))))
                    .font(.headline)
            }
        } header: {
            Text("Simulate Future Courses")
        }

        Section {
            Stepper(value: $targetWAM, in: 0...100, step: 1) {
                LabeledContent("Target WAM", value: "\(targetWAM.formatted(.number.precision(.fractionLength(0))))")
            }
            if let needed = WhatIfEngine.coursesNeeded(currentCourses: marks, targetWAM: targetWAM,
                                                       hypotheticalGradePercent: hypotheticalGrade) {
                LabeledContent("Courses needed at \(hypotheticalGrade.formatted(.number.precision(.fractionLength(0))))% each") {
                    Text("\(needed)").font(.headline)
                }
            } else {
                Text("Not reachable at that assumed grade — try a higher assumed grade above, or a lower target.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("How Many Courses To Reach a Target")
        }
    }
}
