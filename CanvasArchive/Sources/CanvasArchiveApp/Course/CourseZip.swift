//
//  CourseZip.swift
//  CanvasArchiveApp
//
//  One course's folder saved as a zip, for sharing or a backup.
//

import Foundation
#if os(macOS)
import AppKit

enum CourseZip {
    enum Failure: LocalizedError {
        case toolFailed(Int32)
        var errorDescription: String? {
            switch self {
            case .toolFailed(let status): "The zip couldn't be made (ditto exited with \(status))."
            }
        }
    }

    /// Zips `courseDir` (keeping its folder name) to `destination` with macOS's
    /// own `ditto`, which streams to disk: a course can be gigabytes.
    static func write(courseDir: URL, to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", courseDir.path, destination.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.toolFailed(process.terminationStatus) }
    }

    /// Asks where to save, then zips off the main thread.
    @MainActor
    static func exportWithSavePanel(courseDir: URL, suggestedName: String) async -> String? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = suggestedName + ".zip"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try await Task.detached { try write(courseDir: courseDir, to: url) }.value
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
#endif
