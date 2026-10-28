import Foundation
import AVFoundation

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
// `minimumSaving`; otherwise the original is kept and the attempt deleted. A
// video already in HEVC is left alone, so running it twice does nothing.
// =============================================================================

public enum VideoCompressionResult: Sendable, Equatable {
    case compressed(fromBytes: Int64, toBytes: Int64)
    case alreadyHEVC
    /// The HEVC copy was not enough smaller, so the original was kept.
    case notWorthIt(fromBytes: Int64, toBytes: Int64)
}

public enum VideoCompressor {

    public static let defaultBitRateFactor = 0.6
    public static let defaultMinimumSaving = 0.15

    public static func compress(_ url: URL,
                                bitRateFactor: Double = defaultBitRateFactor,
                                minimumSaving: Double = defaultMinimumSaving) async throws -> VideoCompressionResult {
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoCompressionError.noVideoTrack
        }
        let formats = try await video.load(.formatDescriptions)
        if formats.contains(where: { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC }) {
            return .alreadyHEVC
        }

        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).compressing.mp4")
        try? FileManager.default.removeItem(at: temp)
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
            return .notWorthIt(fromBytes: before, toBytes: after)
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        return .compressed(fromBytes: before, toBytes: after)
    }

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
