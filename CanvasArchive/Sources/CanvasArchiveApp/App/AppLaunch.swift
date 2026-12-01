//
//  AppLaunch.swift
//  CanvasArchiveApp
//
//  Entry point. Normally starts the app. With `--daily-sync` (the daily
//  launchd job) it syncs without a window and quits. With `--self-check` it checks that a
//  packaged app can find what it ships with, prints one line per check and
//  exits, without opening a window: the release build and CI run it, under
//  Rosetta too, to prove the download works on a Mac without the build folder.
//

import Foundation
import CanvasArchiveCore

@main
enum AppLaunch {
    static func main() {
        if CommandLine.arguments.contains("--self-check") {
            exit(PackagedSelfCheck.run() ? 0 : 1)
        }
        if CommandLine.arguments.contains(DailySyncJob.launchArgument) {
            Task { @MainActor in exit(await HeadlessDailySync.run()) }
            dispatchMain()
        }
        CanvasArchiveApp.main()
    }
}

enum PackagedSelfCheck {
    static func run() -> Bool {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        print("architecture: \(arch)\(isTranslated ? " (Rosetta)" : "")")

        let bundle = CanvasArchiveCoreResources.bundle
        let inApp = bundle.bundleURL.path.hasPrefix(Bundle.main.bundleURL.path + "/")
        print("resource bundle: \(bundle.bundleURL.path) \(inApp ? "(inside the app)" : "(OUTSIDE the app)")")
        let katex = bundle.url(forResource: "vendor", withExtension: nil)?.appending(path: "katex")
        let hasVendor = katex.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        print("offline maths files: \(hasVendor ? "found" : "MISSING")")

        let ok = hasVendor && (inApp || Bundle.main.bundleURL.pathExtension != "app")
        print(ok ? "self-check passed" : "self-check FAILED")
        return ok
    }

    /// True when an Intel build runs on Apple Silicon through Rosetta.
    private static var isTranslated: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
    }
}
