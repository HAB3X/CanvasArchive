//
//  DailySync.swift
//  CanvasArchiveApp
//
//  The daily sync, also while the app is closed. Turning on "Automatic daily
//  sync" installs a per-user launchd job that starts this app with
//  `--daily-sync` once a day (or on wake, if the Mac slept through the time).
//  That launch opens no window: it syncs the courses ticked for sync, posts a
//  notification saying what's new, and quits. If the app is already open, the
//  open app's own hourly check does the sync instead.
//

import Foundation
import SwiftData
import UserNotifications
import os
#if os(macOS)
import AppKit
#endif
import CanvasArchiveCore

// MARK: - The launchd job

enum DailySyncJob {
    static let label = "app.canvasarchive.daily-sync"
    static let launchArgument = "--daily-sync"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/LaunchAgents/\(label).plist")
    }

    /// The job description: run `executable --daily-sync` at `hour`:`minute`.
    static func plist(executable: String, hour: Int, minute: Int) throws -> Data {
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, launchArgument],
            "StartCalendarInterval": ["Hour": hour, "Minute": minute],
            "ProcessType": "Background",
            "LowPriorityIO": true,
        ]
        return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }

    /// Write the job and load it, replacing any earlier one. The job points at
    /// this copy of the app, so moving the app means turning the setting on again.
    static func install(hour: Int, minute: Int) throws {
        guard let executable = Bundle.main.executablePath else { throw DailySyncError.noExecutable }
        let url = plistURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        unload()
        try plist(executable: executable, hour: hour, minute: minute).write(to: url, options: .atomic)
        let status = launchctl(["bootstrap", "gui/\(getuid())", url.path])
        guard status == 0 else { throw DailySyncError.launchctl(status) }
    }

    static func remove() {
        unload()
        try? FileManager.default.removeItem(at: plistURL)
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    /// At launch: a job left pointing at an old copy of the app (moved or
    /// replaced by a download) is pointed at this one.
    static func refresh(enabled: Bool) {
        guard enabled, Bundle.main.bundleURL.pathExtension == "app",
              let executable = Bundle.main.executablePath else { return }
        let current = (try? Data(contentsOf: plistURL))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            .flatMap { $0["ProgramArguments"] as? [String] }?.first
        guard current != executable else { return }
        try? install(hour: DailySyncSchedule.hour, minute: 0)
    }

    private static func unload() {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
    }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

enum DailySyncError: LocalizedError {
    case noExecutable
    case launchctl(Int32)

    var errorDescription: String? {
        switch self {
        case .noExecutable: "The app couldn't find its own program file."
        case .launchctl(let status): "macOS refused to schedule the daily sync (launchctl status \(status))."
        }
    }
}

// MARK: - Settings shared by the open app and the closed-app job

enum DailySyncSchedule {
    static let enabledKey = "sync.autoSync"
    static let lastRunKey = "sync.lastAutoSyncAt"
    static let hourKey = "sync.dailyHour"

    /// A sync this recent makes the day's run unnecessary. Less than a day, so
    /// a job that runs a few minutes early still syncs.
    static let minimumGap: TimeInterval = 20 * 3600

    static func isDue(lastRun: Date?, now: Date = .now) -> Bool {
        guard let lastRun else { return true }
        return now.timeIntervalSince(lastRun) >= minimumGap
    }

    static var hour: Int {
        UserDefaults.standard.object(forKey: hourKey) as? Int ?? 7
    }
}

// MARK: - The windowless run

@MainActor
enum HeadlessDailySync {
    private static let log = Logger(subsystem: "app.canvasarchive", category: "daily-sync")

    /// Sync and return the exit status. Never shows a window or asks for
    /// anything: when it can't sync on its own it says why in a notification.
    static func run() async -> Int32 {
        #if os(macOS)
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me }
        if !others.isEmpty {
            log.info("the app is open; it syncs on its own")
            return 0
        }
        #endif
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: DailySyncSchedule.enabledKey) else { return 0 }
        guard DailySyncSchedule.isDue(lastRun: defaults.object(forKey: DailySyncSchedule.lastRunKey) as? Date) else {
            return 0
        }
        // Touch ID can't be asked for without a window.
        if defaults.bool(forKey: "auth.requireBiometrics") {
            await SyncNotifier.post(title: "Daily sync skipped",
                                    body: "Your sign-in needs Touch ID. Open CanvasArchive to sync.")
            return 0
        }

        let env = AppEnvironment()
        await env.restoreLastArchive()
        guard let container = env.modelContainer, let sync = env.sync, env.isAuthenticated else {
            await SyncNotifier.post(title: "Daily sync skipped",
                                    body: env.lastError ?? "Open CanvasArchive and sign in to Canvas to keep syncing.")
            return 1
        }
        let ids = ((try? ModelContext(container).fetch(FetchDescriptor<Course>())) ?? [])
            .filter(\.selectedForSync).map(\.canvasID)
        guard !ids.isEmpty else { return 0 }

        defaults.set(Date.now, forKey: DailySyncSchedule.lastRunKey)
        sync.quickSync(courseCanvasIDs: ids)
        while sync.isBusy { try? await Task.sleep(for: .seconds(2)) }
        await SyncNotifier.notifyFinished(sync)
        return sync.lastError == nil ? 0 : 1
    }
}

// MARK: - Notifications

@MainActor
enum SyncNotifier {
    /// Ask once, when the person turns on something that notifies.
    static func requestPermission() async {
        guard canNotify else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    /// What a finished sync brought, or why it stopped.
    static func notifyFinished(_ sync: SyncCoordinator) async {
        if let error = sync.lastError {
            await post(title: "Sync stopped", body: error)
        } else if let run = sync.lastRun, let body = summary(of: run) {
            await post(title: "Canvas archive updated", body: body)
        }
    }

    /// "3 new items, 2 updated" or nil when nothing changed.
    static func summary(of run: SyncRunResult) -> String? {
        var parts: [String] = []
        if run.itemsDiscovered > 0 { parts.append("\(run.itemsDiscovered) new item\(run.itemsDiscovered == 1 ? "" : "s")") }
        if run.itemsUpdated > 0 { parts.append("\(run.itemsUpdated) updated") }
        if run.failureCount > 0 { parts.append("\(run.failureCount) couldn't be saved") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Notifications need an app bundle; a bare `swift run` has none.
    private static var canNotify: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    static func post(title: String, body: String) async {
        guard canNotify else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}
