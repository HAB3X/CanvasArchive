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
#if os(macOS)
import AppKit
#endif

struct CanvasArchiveApp: App {

    @State private var env = AppEnvironment()
    @AppStorage("app.appearance") private var appearanceRaw = AppAppearance.system.rawValue
    #if os(macOS)
    @AppStorage(MenuBarPreference.key) private var showMenuBarIcon = false
    @NSApplicationDelegateAdaptor(AppActivationDelegate.self) private var activationDelegate
    #endif

    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .system }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(env)
                .task { await env.restoreLastArchive() }
                .task { await env.checkForUpdate(quiet: true) }
                .alert(env.updateResult?.message ?? "",
                       isPresented: Binding(get: { env.updateResult != nil }, set: { if !$0 { env.updateResult = nil } })) {
                    if let result = env.updateResult, result.state != .current {
                        Button(result.state == .newer ? "Download" : "Open Releases Page") {
                            NSWorkspace.shared.open(result.url)
                        }
                    }
                    Button("OK", role: .cancel) {}
                }
                .preferredColorScheme(appearance.colorScheme)
                #if os(macOS)
                .frame(minWidth: 900, minHeight: 600)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1200, height: 820)
        .commands {
            SidebarCommands()
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await env.checkForUpdate(quiet: false) } }
            }
            CommandGroup(after: .newItem) {
                Button("Sync…") { NotificationCenter.default.post(name: .requestSync, object: nil) }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(!env.isArchiveOpen)
                Button("Quick Open…") { NotificationCenter.default.post(name: .requestQuickOpen, object: nil) }
                    .keyboardShortcut("k", modifiers: [.command])
                    .disabled(!env.isArchiveOpen)
                Button("Download Queue") { NotificationCenter.default.post(name: .requestDownloadQueue, object: nil) }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(!env.isArchiveOpen)
            }
        }
        #endif

        #if os(macOS)
        MenuBarExtra("CanvasArchive", systemImage: "books.vertical", isInserted: $showMenuBarIcon) {
            MenuBarStatus().environment(env)
        }

        Settings {
            SettingsScene()
                .environment(env)
                .preferredColorScheme(appearance.colorScheme)
                .frame(minWidth: 640, idealWidth: 860, maxWidth: 1100,
                       minHeight: 560, idealHeight: 720, maxHeight: .infinity)
        }
        #endif
    }
}

/// Explicit in-app Light/Dark/System override — independent of the Mac's own
/// System Settings ▸ Appearance, since the app should offer its own switch
/// rather than only inheriting the OS-wide one.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

#if os(macOS)
/// `swift run` (and even a bare double-clicked `.app` outside the usual Finder
/// launch path) doesn't always hand this process keyboard focus the way a
/// normal app launch would. Doing the activation call in `applicationDidFinishLaunching`
/// — after AppKit's run loop and window machinery actually exist — is what
/// makes it stick for every later window, including `.sheet`s and the
/// `Settings` scene; calling it from the SwiftUI `App`'s `init()` runs too
/// early to reliably affect key-window assignment for those.
final class AppActivationDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}
#endif

extension Notification.Name {
    /// Posted by the macOS menu command; observed by `RootView` to present the
    /// sync sheet.
    static let requestSync = Notification.Name("app.canvasarchive.requestSync")
    /// Posted when a course is opened, so its "new" badge clears.
    static let courseViewed = Notification.Name("app.canvasarchive.courseViewed")
    /// Posted by the Dashboard's "no credentials yet" empty state; observed by
    /// `RootView` to present Settings with the sign-in sheet front and center.
    static let requestSignIn = Notification.Name("app.canvasarchive.requestSignIn")
    /// Posted by the Cmd+K menu command; observed by `RootView` to present
    /// the quick-open course jumper.
    static let requestQuickOpen = Notification.Name("app.canvasarchive.requestQuickOpen")
    static let requestDownloadQueue = Notification.Name("app.canvasarchive.requestDownloadQueue")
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
