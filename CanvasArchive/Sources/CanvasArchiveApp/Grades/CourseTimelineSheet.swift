//
//  CourseTimelineSheet.swift
//  CanvasArchiveApp
//
//  Per-course override of when it ran — for a course that doesn't follow
//  its term's default schedule, or one whose deadline was extended.
//  Reachable from CourseCardView's ••• menu.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct CourseTimelineSheet: View {
    let courseID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env
    @State private var hasStart: Bool
    @State private var hasEnd: Bool

    init(courseID: PersistentIdentifier) {
        self.courseID = courseID
        _hasStart = State(initialValue: false)
        _hasEnd = State(initialValue: false)
    }

    private var course: Course? { modelContext.model(for: courseID) as? Course }

    var body: some View {
        NavigationStack {
            Group {
                if let course {
                    form(for: course)
                } else {
                    EmptyStateView(title: "Course Unavailable", message: "", systemImage: "calendar")
                }
            }
            .navigationTitle("Timeline & Dates")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(minWidth: 420, minHeight: 380)
        .onAppear {
            if let course {
                hasStart = course.customStartDate != nil
                hasEnd = course.customEndDate != nil
            }
        }
    }

    @ViewBuilder private func form(for course: Course) -> some View {
        let termDefs = env.currentArchiveRecord()?.termDefinitions ?? []
        let resolved = CourseTimeline.resolve(course: course, termDefinitions: termDefs)

        Form {
            Section {
                LabeledContent("Currently using") { Text(sourceLabel(resolved.source)) }
                if let start = resolved.start {
                    LabeledContent("Effective start", value: start.formatted(date: .abbreviated, time: .omitted))
                }
                if let end = resolved.end {
                    LabeledContent("Effective end", value: end.formatted(date: .abbreviated, time: .omitted))
                }
                if let percent = CourseTimeline.percentElapsed(resolved) {
                    ProgressView(value: percent, total: 100)
                    Text("\(percent.formatted(.number.precision(.fractionLength(0))))% of the term elapsed")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if resolved.isExtended, let original = resolved.originalEnd {
                    Label("Extended — originally \(original.formatted(date: .abbreviated, time: .omitted))",
                          systemImage: "arrow.right.circle")
                        .font(.caption).foregroundStyle(Palette.warn)
                        .lineLimit(2)
                }
            } header: {
                Text("Resolved Timeline")
            } footer: {
                Text("Falls back in order: this course's own override below, then the term's dates (Settings), then an estimate from the sync start date.")
            }

            Section {
                Toggle("Override start date", isOn: $hasStart)
                    .onChange(of: hasStart) { _, on in
                        course.customStartDate = on ? (course.customStartDate ?? course.startAt ?? .now) : nil
                        save()
                    }
                if hasStart {
                    DatePicker("Start", selection: Binding(
                        get: { course.customStartDate ?? .now },
                        set: { course.customStartDate = $0; save() }
                    ), displayedComponents: .date)
                }

                Toggle("Override end date", isOn: $hasEnd)
                    .onChange(of: hasEnd) { _, on in
                        course.customEndDate = on ? (course.customEndDate ?? course.endAt ?? .now) : nil
                        save()
                    }
                if hasEnd {
                    DatePicker("End", selection: Binding(
                        get: { course.customEndDate ?? .now },
                        set: { newValue in
                            if let existing = course.customEndDate, newValue > existing {
                                course.extendEndDate(to: newValue)
                            } else {
                                course.customEndDate = newValue
                            }
                            save()
                        }
                    ), displayedComponents: .date)
                }
            } header: {
                Text("This Course's Override")
            } footer: {
                Text("Only needed if this course runs on a different schedule than its term, or you were granted an extension.")
            }
        }
        .formStyle(.grouped)
    }

    private func sourceLabel(_ source: CourseTimeline.Resolved.Source) -> String {
        switch source {
        case .courseOverride: "This course's override"
        case .termDefinition: "Term dates (Settings)"
        case .canvasDates: "Canvas's own dates"
        case .estimated: "Estimate from term length"
        case .unknown: "Unknown — no start date synced"
        }
    }

    private func save() { try? modelContext.save() }
}
