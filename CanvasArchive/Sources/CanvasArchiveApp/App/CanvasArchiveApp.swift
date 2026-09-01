//
//  CanvasArchiveApp.swift
//  CanvasArchiveApp
//
//  App entry point. One `AppEnvironment` is created here and injected into the
//  environment; the SwiftData `ModelContainer` is *not* attached at the scene
//  root because it only exists once an archive is open — `RootView` attaches it
//  on the loaded branch instead (see RootView.swift).
//

import SwiftUI
import CanvasArchiveCore

@main
struct CanvasArchiveApp: App {

    @State private var env = AppEnvironment()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(env)
                .task { env.restoreLastArchive() }
                #if os(macOS)
                .frame(minWidth: 900, minHeight: 600)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1200, height: 820)
        .commands {
            SidebarCommands()
            CommandGroup(after: .newItem) {
                Button("Sync…") { NotificationCenter.default.post(name: .requestSync, object: nil) }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(!env.isArchiveOpen)
            }
        }
        #endif

        #if os(macOS)
        Settings {
            SettingsScene()
                .environment(env)
                .frame(width: 620, height: 560)
        }
        #endif
    }
}

extension Notification.Name {
    /// Posted by the macOS menu command; observed by `RootView` to present the
    /// sync sheet.
    static let requestSync = Notification.Name("app.canvasarchive.requestSync")
}

#if os(macOS)
/// Hosts `SettingsView` inside the macOS `Settings` scene, attaching the archive
/// `ModelContainer` when one is open.
struct SettingsScene: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            if let container = env.modelContainer {
                SettingsView().modelContainer(container)
            } else {
                EmptyStateView(title: "No Archive Open",
                               message: "Open or create an archive to change its settings.",
                               systemImage: "externaldrive")
                .padding()
            }
        }
    }
}
#endif
