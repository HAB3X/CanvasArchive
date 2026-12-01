//
//  ArchiveRecords.swift
//  CanvasArchiveCore
//
//  Plain files written into the archive after each sync, readable without the
//  app: what was saved, what couldn't be, and teacher zips unpacked.
//

import Foundation

public enum ArchiveRecords {

    /// One saved file for `manifest.csv`.
    public struct SavedFile: Sendable {
        public var path: String
        public var bytes: Int64
        public var sha256: String?
        public var savedAt: Date?
        public init(path: String, bytes: Int64, sha256: String?, savedAt: Date?) {
            self.path = path; self.bytes = bytes; self.sha256 = sha256; self.savedAt = savedAt
        }
    }

    /// `manifest.csv`: every saved file with its size and SHA-256, to check later
    /// that the archive (or a copy of it) is whole. Same columns as the
    /// Windows/Linux port's.
    public static func manifest(_ files: [SavedFile]) -> String {
        let iso = ISO8601DateFormatter()
        let rows = files.sorted { $0.path < $1.path }.map {
            [field($0.path), String($0.bytes), $0.sha256 ?? "", $0.savedAt.map { iso.string(from: $0) } ?? ""]
                .joined(separator: ",")
        }
        return csv(header: "Path,Bytes,SHA-256,Saved", rows)
    }

    /// `not-saved.csv`: what the last sync couldn't save, and why: failures
    /// (worth another try) and what Canvas won't give (restricted or deleted).
    public static func notSaved(failures: [FailureEntry], unavailable: [FailureEntry],
                                skipped: [FailureEntry] = []) -> String {
        func row(_ outcome: String, _ e: FailureEntry) -> String {
            [outcome, field(e.kind), field(e.canvasKey), field(e.message)].joined(separator: ",")
        }
        let rows = failures.map { row("Failed", $0) } + unavailable.map { row("Not available from Canvas", $0) }
            + skipped.map { row("Skipped", $0) }
        return csv(header: "Outcome,Kind,Canvas id,Reason", rows)
    }

    private static func csv(header: String, _ rows: [String]) -> String {
        "\u{FEFF}" + ([header] + rows).joined(separator: "\r\n") + "\r\n"
    }

    private static func field(_ s: String) -> String {
        s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" })
            ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }

    // MARK: Teacher zips

    public static let maxUnzippedBytes: Int64 = 2_000_000_000
    public static let maxUnzippedFiles = 10_000
    static let sourceNote = ".canvasarchive-source"

    public static func unzippedFolder(for zip: URL) -> URL {
        zip.deletingLastPathComponent()
            .appendingPathComponent("\(zip.deletingPathExtension().lastPathComponent) (unzipped)", isDirectory: true)
    }

    /// Unpacks `zip` beside itself (`Name (unzipped)/`) unless this `version`
    /// (its SHA-256) is already unpacked. Refuses one that would unpack to more
    /// than 2 GB or 10,000 files; `unzip` itself drops `../` and leading `/`
    /// from entry names, so nothing lands outside the folder. Returns whether
    /// the folder holds this version.
    @discardableResult
    public static func unpack(_ zip: URL, version: String) -> Bool {
        #if os(macOS)
        let folder = unzippedFolder(for: zip)
        let note = folder.appendingPathComponent(sourceNote)
        if (try? String(contentsOf: note, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == version {
            return true
        }
        guard let totals = run("/usr/bin/zipinfo", ["-t", zip.path]).flatMap({ String(data: $0, encoding: .utf8) }),
              let (files, bytes) = parseTotals(totals),
              files <= maxUnzippedFiles, bytes <= maxUnzippedBytes else { return false }
        try? FileManager.default.removeItem(at: folder)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
              // Status 1 is "finished, with warnings", e.g. the `../` entries it skipped.
              run("/usr/bin/unzip", ["-qq", "-o", zip.path, "-d", folder.path], okStatuses: [0, 1]) != nil
        else { return false }
        try? Data(version.utf8).write(to: note)
        return true
        #else
        return false
        #endif
    }

    /// `zipinfo -t`: "3 files, 1234 bytes uncompressed, 567 bytes compressed:  54.0%".
    static func parseTotals(_ text: String) -> (files: Int, bytes: Int64)? {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "," })
        guard let filesAt = words.firstIndex(where: { $0.hasPrefix("file") }), filesAt > 0,
              let bytesAt = words.firstIndex(where: { $0 == "bytes" }), bytesAt > 0,
              let files = Int(words[filesAt - 1]), let bytes = Int64(words[bytesAt - 1]) else { return nil }
        return (files, bytes)
    }

    #if os(macOS)
    private static func run(_ tool: String, _ arguments: [String], okStatuses: Set<Int32> = [0]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return okStatuses.contains(process.terminationStatus) ? data : nil
    }
    #endif
}
