import Foundation
import CryptoKit

// =============================================================================
// VideoLocalizer.swift
//
// Turning a YouTube (or other yt-dlp-supported) URL into an `.mp4` on disk.
//
// This is the one part of the asset pipeline that shells out to an external
// binary, and it is strictly opt-in:
//
//   * On iOS there is no `Process`; `DisabledVideoLocalizer` is the only
//     implementation and it always throws.
//   * On macOS, `YTDLPVideoLocalizer` runs a user-provided `yt-dlp` at
//     `MediaPreferences.ytdlpHelperPath`. If that path is nil the pipeline is
//     handed `DisabledVideoLocalizer` and no download is attempted.
//
// ---------------------------------------------------------------------------
// APP SANDBOX / ENTITLEMENTS  (macOS)
// ---------------------------------------------------------------------------
// A sandboxed app cannot `exec` an arbitrary binary. To ship this feature:
//
//   1. PREFERRED — bundle a self-contained `yt-dlp` (and `ffmpeg`) inside the
//      app at `Contents/Helpers/`, code-sign them with the app, and point
//      `ytdlpHelperPath` at the bundled copy. No extra entitlement is needed
//      to exec a binary inside your own signed bundle. `ffmpeg` is required
//      because the `bv*+ba` format below is muxed locally.
//
//   2. USER-SELECTED — let the user pick their own `yt-dlp` via `NSOpenPanel`.
//      That grants a security-scoped bookmark; the app must
//      `startAccessingSecurityScopedResource()` on it before constructing the
//      `Process`, and the binary must live OUTSIDE the container. Note that a
//      Homebrew `yt-dlp` is a Python script with a `#!` line — the sandbox
//      must then also be able to exec the interpreter, which in practice means
//      this route only works reliably for the standalone PyInstaller build of
//      yt-dlp. Ship option 1 if you can.
//
//   3. Network egress needs `com.apple.security.network.client`.
//
//   4. The child process inherits the sandbox. It is given a temp directory
//      INSIDE the container (`FileManager.default.temporaryDirectory`) as its
//      working + output dir, so it never needs write access anywhere else.
//      The finished file is moved to the archive destination by this code,
//      which already holds the security-scoped archive URL.
//
// A hard wall-clock timeout terminates the process (and its children) so a
// stalled download can never wedge a sync.
// =============================================================================

// MARK: - VideoLocalizing

public protocol VideoLocalizing: Sendable {
    /// Download `sourceURL` to `destination` (an `.mp4` path), capped at
    /// `maxHeight` pixels tall. Throws on any failure — the pipeline catches it
    /// and falls back to keeping the embed.
    func localize(sourceURL: URL, into destination: URL, maxHeight: Int) async throws -> DownloadedFile
}

// MARK: - DisabledVideoLocalizer

/// The no-op used on iOS and whenever no helper is configured.
public struct DisabledVideoLocalizer: VideoLocalizing {
    public init() {}

    public func localize(sourceURL: URL, into destination: URL, maxHeight: Int) async throws -> DownloadedFile {
        throw CanvasAPIError.transport(underlying: "video localization disabled")
    }
}

#if os(macOS)

// MARK: - YTDLPVideoLocalizer

public struct YTDLPVideoLocalizer: VideoLocalizing {

    /// Absolute path to a `yt-dlp` executable (bundled helper preferred — see
    /// the file header).
    public let helperPath: String
    /// Wall-clock ceiling for one download. Default 30 minutes.
    public let timeout: Duration
    /// Optional 0…1 progress sink, parsed from `--newline` output.
    public let onProgress: (@Sendable (Double) -> Void)?

    /// A `yt-dlp` already installed on this Mac (Homebrew, pip or pipx), for
    /// when Settings names none. Not sandboxed, the app can run it directly.
    public static func installedHelper() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp", "\(home)/.local/bin/yt-dlp"]
        for base in ["/Library/Frameworks/Python.framework/Versions", "\(home)/Library/Python"] {
            let versions = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
            candidates += versions.sorted(by: >).map { "\(base)/\($0)/bin/yt-dlp" }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public init(helperPath: String,
                timeout: Duration = .seconds(1800),
                onProgress: (@Sendable (Double) -> Void)? = nil) {
        self.helperPath = helperPath
        self.timeout = timeout
        self.onProgress = onProgress
    }

    public func localize(sourceURL: URL, into destination: URL, maxHeight: Int) async throws -> DownloadedFile {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: helperPath) else {
            throw CanvasAPIError.transport(underlying: "yt-dlp not executable at \(helperPath)")
        }

        // Sandbox-safe scratch dir inside the container.
        let work = fm.temporaryDirectory
            .appendingPathComponent("cav-video-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let outTemplate = work.appendingPathComponent("out.%(ext)s").path
        let format = "bv*[height<=?\(max(1, maxHeight))]+ba/b[height<=?\(max(1, maxHeight))]/b"
        let args = [
            sourceURL.absoluteString,
            "-f", format,
            "--no-playlist",
            "--newline",
            "--no-part",
            "--restrict-filenames",
            "--merge-output-format", "mp4",
            "-o", outTemplate
        ]

        let (status, lastLines) = try await Self.run(executable: helperPath,
                                                     arguments: args,
                                                     workingDirectory: work,
                                                     timeout: timeout,
                                                     onProgress: onProgress)
        guard status == 0 else {
            let why = lastLines.last { $0.hasPrefix("ERROR") } ?? lastLines.last ?? "no output"
            throw CanvasAPIError.transport(underlying: "yt-dlp exited \(status) for \(sourceURL.absoluteString): \(why)")
        }

        // Find the produced media file.
        let produced = (try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: [.fileSizeKey]))?
            .filter { $0.lastPathComponent.hasPrefix("out.") }
            .max(by: { (Self.size($0)) < (Self.size($1)) })
        guard let src = produced, Self.size(src) > 0 else {
            throw CanvasAPIError.transport(underlying: "yt-dlp produced no file for \(sourceURL.absoluteString)")
        }

        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: src, to: destination)

        let sha = try StreamingSHA256.hexDigest(ofFileAt: destination)
        let bytes = Self.size(destination)
        return DownloadedFile(url: destination,
                              bytes: bytes,
                              sha256: sha,
                              etag: nil,
                              mimeType: "video/mp4",
                              followedPresignedRedirect: false)
    }

    private static func size(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
    }

    // MARK: Process plumbing

    /// Runs `executable` with `arguments`, streaming stdout/stderr lines to
    /// `onProgress` (parsing `[download]  42.3%`), and terminating the process
    /// tree if it outlives `timeout`. Returns the exit status and the last few
    /// non-progress lines, which hold yt-dlp's reason when it fails. The output
    /// is always read: an undrained pipe fills and blocks the child.
    static func run(executable: String,
                    arguments: [String],
                    workingDirectory: URL,
                    timeout: Duration,
                    onProgress: (@Sendable (Double) -> Void)?) async throws -> (Int32, [String]) {

        final class Holder: @unchecked Sendable {
            let process = Process()
            let pipe = Pipe()
            var buffer = Data()
            var lastLines: [String] = []
            let lock = NSLock()
        }
        let holder = Holder()
        holder.process.executableURL = URL(fileURLWithPath: executable)
        holder.process.arguments = arguments
        holder.process.currentDirectoryURL = workingDirectory
        // An app opened from Finder gets a bare PATH; yt-dlp needs ffmpeg
        // (usually Homebrew's) to merge separate video and audio streams.
        var environment = ProcessInfo.processInfo.environment
        let searchPath = [(executable as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin",
                          environment["PATH"] ?? "/usr/bin:/bin"]
        environment["PATH"] = searchPath.joined(separator: ":")
        holder.process.environment = environment
        holder.process.standardOutput = holder.pipe
        holder.process.standardError = holder.pipe

        // Splits what the helper printed into lines: progress goes to
        // `onProgress`, the rest is kept (the last few) to explain a failure.
        @Sendable func take(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            holder.lock.lock()
            holder.buffer.append(chunk)
            while let nl = holder.buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let lineData = holder.buffer.subdata(in: holder.buffer.startIndex..<nl)
                holder.buffer.removeSubrange(holder.buffer.startIndex...nl)
                guard let line = String(data: lineData, encoding: .utf8), !line.isEmpty else { continue }
                if let pct = parsePercent(line) {
                    onProgress?(pct)
                } else {
                    holder.lastLines = Array((holder.lastLines + [line]).suffix(5))
                }
            }
            holder.lock.unlock()
        }
        holder.pipe.fileHandleForReading.readabilityHandler = { fh in take(fh.availableData) }

        let status = try await withThrowingTaskGroup(of: Int32.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
                    holder.process.terminationHandler = { proc in
                        holder.pipe.fileHandleForReading.readabilityHandler = nil
                        // The helper can exit before its last lines were read
                        // (often the error that says why it failed): read the
                        // rest now. Our copy of the write end is closed first
                        // so the read ends at EOF.
                        try? holder.pipe.fileHandleForWriting.close()
                        take(holder.pipe.fileHandleForReading.readDataToEndOfFile())
                        cont.resume(returning: proc.terminationStatus)
                    }
                    do { try holder.process.run() }
                    catch { cont.resume(throwing: CanvasAPIError.transport(underlying: "spawn failed: \(error)")) }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                if holder.process.isRunning {
                    holder.process.terminate()          // SIGTERM the group leader
                }
                throw CanvasAPIError.transport(underlying: "video download timed out")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        let lastLines = holder.lock.withLock {
            let rest = String(decoding: holder.buffer, as: UTF8.self)
            return rest.isEmpty ? holder.lastLines : Array((holder.lastLines + [rest]).suffix(5))
        }
        return (status, lastLines)
    }

    static func parsePercent(_ line: String) -> Double? {
        // `[download]  42.3% of ~10.00MiB at 1.20MiB/s ETA 00:05`
        guard line.contains("[download]"), let pctRange = line.range(of: "%") else { return nil }
        let head = line[..<pctRange.lowerBound]
        let token = head.split(whereSeparator: { $0 == " " }).last.map(String.init) ?? ""
        guard let v = Double(token) else { return nil }
        return min(1.0, max(0.0, v / 100.0))
    }
}

#endif
