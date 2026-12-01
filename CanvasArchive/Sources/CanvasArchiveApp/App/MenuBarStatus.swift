//
//  MenuBarStatus.swift
//  CanvasArchiveApp
//
//  The optional menu-bar icon (Settings ▸ Appearance): sync progress, Sync
//  Now for the courses ticked for sync, and a way back to the window.
//
//  Built on NSStatusItem, not SwiftUI's MenuBarExtra: a MenuBarExtra scene
//  reading the app's observable state made every window redraw without end
//  (the app froze at 100% CPU). This menu is filled only as it opens.
//

#if os(macOS)
import AppKit
import SwiftData
import CanvasArchiveCore

enum MenuBarPreference {
    static let key = "app.menuBarIcon"
}

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    static let shared = MenuBarController()

    private weak var env: AppEnvironment?
    private var item: NSStatusItem?
    private var observer: NSObjectProtocol?

    /// Called once the app's environment exists; follows the setting from then on.
    func attach(_ env: AppEnvironment) {
        self.env = env
        update()
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    private func update() {
        let wanted = UserDefaults.standard.bool(forKey: MenuBarPreference.key)
        if wanted, item == nil {
            let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            status.button?.image = NSImage(systemSymbolName: "books.vertical", accessibilityDescription: "CanvasArchive")
            let menu = NSMenu()
            menu.delegate = self
            status.menu = menu
            item = status
        } else if !wanted, let status = item {
            NSStatusBar.system.removeStatusItem(status)
            item = nil
        }
    }

    // Filled each time it opens, so it is always current and costs nothing otherwise.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for line in statusLines() {
            let row = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            row.isEnabled = false
            menu.addItem(row)
        }
        menu.addItem(.separator())
        let sync = NSMenuItem(title: "Sync Now", action: #selector(syncNow), keyEquivalent: "")
        sync.target = self
        sync.isEnabled = (env?.isAuthenticated ?? false) && !(env?.sync?.isBusy ?? true)
        menu.addItem(sync)
        let open = NSMenuItem(title: "Open CanvasArchive", action: #selector(openWindow), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit CanvasArchive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func statusLines() -> [String] {
        guard let env else { return ["CanvasArchive"] }
        if let sync = env.sync, sync.isBusy {
            var lines = ["Syncing: \(Int((sync.progressFraction * 100).rounded()))%"]
            if let rate = sync.throughputLabel { lines.append(rate) }
            if sync.queuedCourseCount > 0 { lines.append("\(sync.queuedCourseCount) more queued") }
            return lines
        }
        if let last = env.currentArchiveRecord()?.lastSyncedAt {
            return ["Last synced \(last.formatted(.relative(presentation: .named)))"]
        }
        return [env.isArchiveOpen ? "Not synced yet" : "No archive open"]
    }

    @objc private func syncNow() {
        guard let env, let sync = env.sync, let container = env.modelContainer else { return }
        let ids = ((try? container.mainContext.fetch(FetchDescriptor<Course>())) ?? [])
            .filter(\.selectedForSync).map(\.canvasID)
        if !ids.isEmpty { sync.quickSync(courseCanvasIDs: ids) }
    }

    @objc private func openWindow() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
    }
}
#endif
