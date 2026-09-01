//
//  TermDatesView.swift
//  CanvasArchiveApp
//
//  Advanced-mode editor: exact start/end dates per distinct Canvas `term`
//  string found in the archive (e.g. "Trimester 3 2024"). Feeds
//  `CourseTimeline.resolve` so course completion/progress is computed from
//  a real date instead of the automatic weeks-from-start estimate.
//

import SwiftUI
import SwiftData
import CanvasArchiveCore

struct TermDatesView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(AppEnvironment.self) private var env
    @Query(sort: \Course.term) private var courses: [Course]
    @Query(sort: \TermDefinition.name) private var termDefs: [TermDefinition]

    var body: some View {
        Form {
            if termDefs.isEmpty {
                Section {
                    Text("No terms found yet — sync some courses first.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(termDefs) { def in
                TermDateEditor(def: def)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Term Dates")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { ensureTermDefinitionsExist() }
    }

    private func ensureTermDefinitionsExist() {
        guard let archive = env.currentArchiveRecord() else { return }
        let existingNames = Set(termDefs.map(\.name))
        let neededNames = Set(courses.compactMap(\.term))
        var didInsert = false
        for name in neededNames where !existingNames.contains(name) {
            let def = TermDefinition(name: name)
            def.archive = archive
            modelContext.insert(def)
            didInsert = true
        }
        if didInsert { try? modelContext.save() }
    }
}

private struct TermDateEditor: View {
    @Bindable var def: TermDefinition
    @Environment(\.modelContext) private var modelContext
    @State private var hasStart: Bool
    @State private var hasEnd: Bool

    init(def: TermDefinition) {
        self.def = def
        _hasStart = State(initialValue: def.startDate != nil)
        _hasEnd = State(initialValue: def.endDate != nil)
    }

    var body: some View {
        Section {
            Toggle("Set start date", isOn: $hasStart)
                .onChange(of: hasStart) { _, on in
                    def.startDate = on ? (def.startDate ?? .now) : nil
                    save()
                }
            if hasStart {
                DatePicker("Start", selection: Binding(
                    get: { def.startDate ?? .now },
                    set: { def.startDate = $0; save() }
                ), displayedComponents: .date)
            }

            Toggle("Set end date", isOn: $hasEnd)
                .onChange(of: hasEnd) { _, on in
                    def.endDate = on ? (def.endDate ?? .now) : nil
                    save()
                }
            if hasEnd {
                DatePicker("End", selection: Binding(
                    get: { def.endDate ?? .now },
                    set: { newValue in
                        if let existing = def.endDate, newValue > existing {
                            def.extendEndDate(to: newValue)
                        } else {
                            def.endDate = newValue
                        }
                        save()
                    }
                ), displayedComponents: .date)
                if let original = def.originalEndDate {
                    Label("Originally \(original.formatted(date: .abbreviated, time: .omitted)) — extended",
                          systemImage: "arrow.right.circle")
                        .font(.caption).foregroundStyle(Palette.warn)
                        .lineLimit(2)
                }
            }
        } header: {
            Text(def.name).lineLimit(1).truncationMode(.tail)
        }
    }

    private func save() { try? modelContext.save() }
}
