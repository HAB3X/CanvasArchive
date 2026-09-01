//
//  CourseMediaOverrideView.swift
//  CanvasArchiveApp
//
//  Per-course media settings sheet. Writes `Course.mediaOverrideData`
//  (nil == inherit the archive default).
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct CourseMediaOverrideView: View {
    let courseID: PersistentIdentifier

    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    @State private var overrideEnabled = false
    @State private var prefs = MediaPreferences.default
    @State private var loaded = false

    private var course: Course? { modelContext.model(for: courseID) as? Course }
    private var archiveDefault: MediaPreferences {
        env.currentArchiveRecord()?.mediaPreferences ?? .default
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Override archive defaults for this course", isOn: $overrideEnabled)
                } footer: {
                    Text(overrideEnabled
                         ? "These settings apply only to this course."
                         : "This course follows the archive-wide media settings.")
                }

                if overrideEnabled {
                    Section("Media") {
                        MediaPreferencesControls(prefs: $prefs)
                    }
                } else {
                    Section("Inherited") {
                        LabeledContent("YouTube",
                                       value: archiveDefault.youtube == .downloadAndLocalize ? "Download & localize" : "Embed / link only")
                        LabeledContent("Max height", value: "\(archiveDefault.maxVideoHeight)p")
                        LabeledContent("External tools",
                                       value: archiveDefault.externalTools == .placeholderCard ? "Card + shortcut" : "Card only")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(course?.name ?? "Media Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
            .onAppear(perform: loadIfNeeded)
        }
        .frame(minWidth: 440, minHeight: 380)
    }

    private func loadIfNeeded() {
        guard !loaded, let course else { return }
        loaded = true
        if let data = course.mediaOverrideData,
           let decoded = try? JSONDecoder().decode(MediaPreferences.self, from: data) {
            overrideEnabled = true
            prefs = decoded
        } else {
            overrideEnabled = false
            prefs = archiveDefault
        }
    }

    private func save() {
        guard let course else { dismiss(); return }
        if overrideEnabled {
            course.mediaOverrideData = try? JSONEncoder().encode(prefs)
        } else {
            course.mediaOverrideData = nil
        }
        try? modelContext.save()
        dismiss()
    }
}
