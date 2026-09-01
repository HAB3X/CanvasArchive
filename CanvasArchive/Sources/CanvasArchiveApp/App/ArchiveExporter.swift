//
//  ArchiveExporter.swift
//  CanvasArchiveApp
//
//  Zips the whole archive folder for backup/transfer.
//

import Foundation

#if os(macOS)
enum ArchiveExporter {
    enum ExportError: LocalizedError {
        case dittoFailed(Int32, String)

        var errorDescription: String? {
            switch self {
            case .dittoFailed(let code, let output):
                "ditto exited with status \(code)" + (output.isEmpty ? "" : ": \(output)")
            }
        }
    }

    /// Zips `archiveRoot` into `destinationZipURL` via `/usr/bin/ditto` — the
    /// same tool Finder's own "Compress" uses, already on every Mac, no extra
    /// dependency, and it preserves file metadata cleanly.
    static func exportZip(archiveRoot: URL, to destinationZipURL: URL) async throws {
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent",
                                 archiveRoot.path, destinationZipURL.path]
            let stderrPipe = Pipe()
            process.standardError = stderrPipe

            try process.run()
            process.waitUntilExit()

            if process.terminationStatus != 0 {
                let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let message = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw ExportError.dittoFailed(process.terminationStatus, message)
            }
        }.value
    }
}
#endif
