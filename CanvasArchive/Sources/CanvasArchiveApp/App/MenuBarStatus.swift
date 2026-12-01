//
//  MenuBarStatus.swift
//  CanvasArchiveApp
//
//  The optional menu-bar icon (Settings ▸ General): sync progress at a
//  glance, Sync Now for the courses ticked for sync, and a way back to the
//  window.
//

#if os(macOS)
import SwiftUI
import SwiftData
import AppKit
import CanvasArchiveCore

enum MenuBarPreference {
    static let key = "app.menuBarIcon"
}

struct MenuBarStatus: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        if let sync = env.sync, sync.isBusy {
            Text("Syncing: \(Int((sync.progressFraction * 100).rounded()))%")
            if let rate = sync.throughputLabel { Text(rate) }
            if sync.queuedCourseCount > 0 { Text("\(sync.queuedCourseCount) more queued") }
        } else if let last = lastSynced {
            Text("Last synced \(last.formatted(.relative(presentation: .named)))")
        } else {
            Text(env.isArchiveOpen ? "Not synced yet" : "No archive open")
        }
        Divider()
        Button("Sync Now", action: syncNow)
            .disabled(!env.isAuthenticated || env.sync?.isBusy ?? true)
        Button("Open CanvasArchive") {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
        Divider()
        Button("Quit CanvasArchive") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var selectedCourses: [Course] {
        guard let container = env.modelContainer else { return [] }
        return ((try? ModelContext(container).fetch(FetchDescriptor<Course>())) ?? []).filter(\.selectedForSync)
    }

    private var lastSynced: Date? {
        selectedCourses.compactMap(\.syncMeta.lastFetchedAt).max()
    }

    private func syncNow() {
        let ids = selectedCourses.map(\.canvasID)
        guard !ids.isEmpty, let sync = env.sync else { return }
        sync.quickSync(courseCanvasIDs: ids)
    }
}
#endif
