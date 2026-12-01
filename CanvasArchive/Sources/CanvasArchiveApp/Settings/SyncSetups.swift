//
//  SyncSetups.swift
//  CanvasArchiveApp
//
//  Saved sync setups: which courses are ticked for sync plus the video and
//  file settings, kept under a name ("Everything", "This term, no videos")
//  to switch between. Stored per archive in UserDefaults; nothing secret.
//

import SwiftUI
import CanvasArchiveCore

struct SyncSetup: Codable, Equatable, Identifiable {
    var id: String { name }
    var name: String
    var courseCanvasIDs: [Int]
    var media: MediaPreferences
}

enum SyncSetupStore {
    static func key(archiveID: UUID) -> String { "sync.setups.\(archiveID.uuidString)" }

    static func load(archiveID: UUID, defaults: UserDefaults = .standard) -> [SyncSetup] {
        guard let data = defaults.data(forKey: key(archiveID: archiveID)) else { return [] }
        return (try? JSONDecoder().decode([SyncSetup].self, from: data)) ?? []
    }

    static func save(_ setups: [SyncSetup], archiveID: UUID, defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(setups), forKey: key(archiveID: archiveID))
    }

    /// Add or replace (same name, any case) and keep the list in name order.
    static func upserting(_ setup: SyncSetup, into setups: [SyncSetup]) -> [SyncSetup] {
        (setups.filter { $0.name.caseInsensitiveCompare(setup.name) != .orderedSame } + [setup])
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// The Settings section: apply, save and delete setups.
struct SyncSetupsSection: View {
    @Bindable var archive: Archive
    @State private var setups: [SyncSetup] = []
    @State private var naming = false
    @State private var newName = ""
    @State private var applied: String?

    var body: some View {
        Section {
            ForEach(setups) { setup in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(setup.name)
                        Text("\(setup.courseCanvasIDs.count) course\(setup.courseCanvasIDs.count == 1 ? "" : "s")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if applied == setup.name { Image(systemName: "checkmark").foregroundStyle(.green) }
                    Button("Use") { apply(setup) }
                    Button(role: .destructive) { delete(setup) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete \(setup.name)")
                }
            }
            Button("Save Current Setup…") { newName = ""; naming = true }
        } header: {
            Text("Saved setups")
        } footer: {
            Text("A setup is the courses ticked for sync plus the video and file settings above.")
        }
        .onAppear { setups = SyncSetupStore.load(archiveID: archive.id) }
        .alert("Name this setup", isPresented: $naming) {
            TextField("e.g. This term, no videos", text: $newName)
            Button("Save") { saveCurrent() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func saveCurrent() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let setup = SyncSetup(name: name,
                              courseCanvasIDs: archive.courses.filter(\.selectedForSync).map(\.canvasID).sorted(),
                              media: archive.mediaPreferences)
        setups = SyncSetupStore.upserting(setup, into: setups)
        SyncSetupStore.save(setups, archiveID: archive.id)
        applied = name
    }

    private func apply(_ setup: SyncSetup) {
        let ticked = Set(setup.courseCanvasIDs)
        for course in archive.courses { course.selectedForSync = ticked.contains(course.canvasID) }
        archive.mediaPreferences = setup.media
        applied = setup.name
    }

    private func delete(_ setup: SyncSetup) {
        setups.removeAll { $0.name == setup.name }
        SyncSetupStore.save(setups, archiveID: archive.id)
        if applied == setup.name { applied = nil }
    }
}
