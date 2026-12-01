import Foundation
import AVFoundation
import os

// =============================================================================
// VideoCompressor.swift
//
// Re-encodes a saved lecture video to HEVC (H.265) with the system's hardware
// encoder, at the same size and frame rate and with the audio copied untouched.
//
// Measured on a Griffith Studio lecture (2026-10-28, 720p, 530 kbps H.264):
// 60% of the source video bit rate in HEVC kept slide text indistinguishable
// and only softened background texture and faces; the file shrank by about a
// third and encoding ran at about 12x real time on Apple silicon.
//
// The smaller file replaces the original only when it saves at least
// `minimumSaving`; otherwise the original is kept, the attempt deleted, and
// the file marked (extended attribute) so later passes skip it — at Griffith
// two thirds of Studio's 720p lectures are already too lean to shrink 15%,
// and re-encoding them after every sync would waste most of the pass. A
// video already in HEVC is left alone, so running it twice does nothing.
//
// `compressSavedVideos` is the whole-archive pass the app and CLI run in the
// background once a sync finishes, so a sync never waits on encoding.
// =============================================================================

public enum VideoCompressionResult: Sendable, Equatable {
    case compressed(fromBytes: Int64, toBytes: Int64)
    case alreadyHEVC
    /// The HEVC copy was not enough smaller, so the original was kept.
    case notWorthIt(fromBytes: Int64, toBytes: Int64)
    /// An earlier pass found this video not worth compressing.
    case previouslyKept
    /// Its video bit rate is already below `minimumSourceBitRate`; not tried.
    case alreadyLean
}

/// Running totals for a whole-archive compression pass.
public struct VideoCompressionPass: Sendable, Equatable {
    public var total = 0
    public var done = 0
    public var compressed = 0
    public var kept = 0
    public var failed = 0
    public var savedBytes: Int64 = 0
    public init() {}
}

public enum VideoCompressor {

    public static let defaultBitRateFactor = 0.6
    public static let defaultMinimumSaving = 0.15
    /// Videos below this video bit rate are not tried. Measured on 2026-10-29
    /// across 645 Griffith Studio videos: every one that shrank 15% had at
    /// least ~260 kbps of video; the ones that didn't were mostly ~100 kbps.
    public static let minimumSourceBitRate: Float = 250_000

    public static func compress(_ url: URL,
                                bitRateFactor: Double = defaultBitRateFactor,
                                minimumSaving: Double = defaultMinimumSaving) async throws -> VideoCompressionResult {
        if hasKeptMark(url) { return .previouslyKept }
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoCompressionError.noVideoTrack
        }
        let formats = try await video.load(.formatDescriptions)
        if formats.contains(where: { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC }) {
            return .alreadyHEVC
        }
        if try await video.load(.estimatedDataRate) < minimumSourceBitRate {
            setKeptMark(url)
            return .alreadyLean
        }

        // Unique per attempt: two compressors must never share (or delete) a temp file.
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).compressing-\(UUID().uuidString).mp4")
        do {
            try await encode(asset: asset, video: video, to: temp, bitRateFactor: bitRateFactor)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }

        let before = try fileSize(url)
        let after = try fileSize(temp)
        guard Double(after) <= Double(before) * (1 - minimumSaving) else {
            try? FileManager.default.removeItem(at: temp)
            setKeptMark(url)
            return .notWorthIt(fromBytes: before, toBytes: after)
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        removeReplaceStaging(of: temp)
        return .compressed(fromBytes: before, toBytes: after)
    }

    /// On some volumes `replaceItemAt` leaves its staging copy beside the file
    /// (`<temp>.sb-<random>`; seen on a CI runner, 2026-12-01). It would only be
    /// swept by the next compression pass, so remove it now.
    private static func removeReplaceStaging(of temp: URL) {
        let dir = temp.deletingLastPathComponent()
        let prefix = temp.lastPathComponent + ".sb-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// Compresses every saved lecture video (`media/video/*.mp4` in each
    /// course), one at a time, reporting after each. Deletes temp files left by
    /// an interrupted pass first. Course files are never touched.
    ///
    /// Only one pass runs per archive at a time, across processes (the app and
    /// the CLI clashed on 2026-10-28): a pass that finds the archive's lock
    /// held returns at once with `total == 0`.
    public static func compressSavedVideos(in layout: any ArchiveLayoutProviding,
                                           progress: @Sendable (VideoCompressionPass) async -> Void = { _ in })
        async -> VideoCompressionPass {
        guard let lock = ArchiveLock(root: layout.root, name: ".video-compression.lock") else {
            log.notice("Another compression pass holds this archive; skipping")
            return VideoCompressionPass()
        }
        defer { lock.release() }
        let fm = FileManager.default
        var videos: [URL] = []
        let courses = (try? fm.contentsOfDirectory(at: layout.coursesRoot, includingPropertiesForKeys: nil)) ?? []
        for course in courses.sorted(by: { $0.path < $1.path }) {
            let dir = layout.mediaDirectory(forCourseDir: course).appendingPathComponent("video")
            for file in ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = file.lastPathComponent
                if name.hasPrefix("."), name.contains(".compressing") {
                    try? fm.removeItem(at: file)
                } else if !name.hasPrefix("."), file.pathExtension.lowercased() == "mp4" {
                    videos.append(file)
                }
            }
        }

        var pass = VideoCompressionPass()
        pass.total = videos.count
        await progress(pass)
        for video in videos {
            if Task.isCancelled { break }
            do {
                switch try await compress(video) {
                case let .compressed(from, to):
                    pass.compressed += 1
                    pass.savedBytes += from - to
                case .notWorthIt, .previouslyKept, .alreadyLean:
                    pass.kept += 1
                case .alreadyHEVC:
                    break
                }
            } catch {
                pass.failed += 1
                log.notice("Could not compress \(video.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            }
            pass.done += 1
            await progress(pass)
        }
        return pass
    }

    // MARK: Kept-original mark

    private static let keptAttribute = "app.canvasarchive.compression-kept"

    static func hasKeptMark(_ url: URL) -> Bool {
        getxattr(url.path, keptAttribute, nil, 0, 0, 0) >= 0
    }

    static func setKeptMark(_ url: URL) {
        var one: UInt8 = 1
        if setxattr(url.path, keptAttribute, &one, 1, 0, 0) != 0 {
            log.notice("Could not mark \(url.lastPathComponent, privacy: .public) as kept; a later pass will re-check it")
        }
    }

    private static let log = Logger(subsystem: "app.canvasarchive", category: "compression")

    private static func encode(asset: AVURLAsset, video: AVAssetTrack, to out: URL,
                               bitRateFactor: Double) async throws {
        let size = try await video.load(.naturalSize)
        let sourceRate = try await video.load(.estimatedDataRate)
        let fps = try await video.load(.nominalFrameRate)
        let transform = try await video.load(.preferredTransform)
        let audio = try await asset.loadTracks(withMediaType: .audio).first

        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(videoOut)

        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var compression: [String: Any] = [AVVideoAverageBitRateKey: max(100_000, Int(Double(sourceRate) * bitRateFactor))]
        if fps > 0 { compression[AVVideoExpectedSourceFrameRateKey] = fps }
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: compression])
        videoIn.expectsMediaDataInRealTime = false
        videoIn.transform = transform
        writer.add(videoIn)

        var pairs: [(AVAssetWriterInput, AVAssetReaderOutput)] = [(videoIn, videoOut)]
        if let audio {
            // Copied as-is: audio is a small share of a lecture and re-encoding it only loses quality.
            let audioOut = AVAssetReaderTrackOutput(track: audio, outputSettings: nil)
            reader.add(audioOut)
            let hint = try await audio.load(.formatDescriptions).first
            let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            audioIn.expectsMediaDataInRealTime = false
            writer.add(audioIn)
            pairs.append((audioIn, audioOut))
        }

        guard reader.startReading() else { throw reader.error ?? VideoCompressionError.readFailed }
        guard writer.startWriting() else { throw writer.error ?? VideoCompressionError.writeFailed }
        writer.startSession(atSourceTime: .zero)

        await withTaskGroup(of: Void.self) { group in
            for (index, (input, output)) in pairs.enumerated() {
                let pump = SamplePump(input: input, output: output)
                group.addTask {
                    await pump.run(on: DispatchQueue(label: "canvasarchive.compress.\(index)"))
                }
            }
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw reader.error ?? VideoCompressionError.readFailed
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? VideoCompressionError.writeFailed }
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
        Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
}

/// An exclusive, non-blocking `flock` on a file in the archive. Held for the
/// lifetime of a compression pass; released explicitly or when the process exits.
final class ArchiveLock: @unchecked Sendable {
    private let fd: Int32

    init?(root: URL, name: String) {
        let fd = open(root.appendingPathComponent(name).path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        self.fd = fd
    }

    func release() {
        flock(fd, LOCK_UN)
        close(fd)
    }
}

public enum VideoCompressionError: Error, Sendable {
    case noVideoTrack, readFailed, writeFailed
}

/// Moves every sample from one reader output into one writer input.
/// AVFoundation's reader/writer objects are not `Sendable`, but each pump only
/// touches its own pair on its own serial queue.
private final class SamplePump: @unchecked Sendable {
    let input: AVAssetWriterInput
    let output: AVAssetReaderOutput

    init(input: AVAssetWriterInput, output: AVAssetReaderOutput) {
        self.input = input
        self.output = output
    }

    func run(on queue: DispatchQueue) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) { [self] in
                while input.isReadyForMoreMediaData {
                    guard let sample = output.copyNextSampleBuffer(), input.append(sample) else {
                        input.markAsFinished()
                        done.resume()
                        return
                    }
                }
            }
        }
    }
}
