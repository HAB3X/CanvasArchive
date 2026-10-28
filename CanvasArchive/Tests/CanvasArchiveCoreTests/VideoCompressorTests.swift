import Testing
import Foundation
import AVFoundation
@testable import CanvasArchiveCore

@Suite("Video compression")
struct VideoCompressorTests {

    /// A 2-second 320x240 H.264 clip with moving stripes, at a generous bit rate.
    private func makeH264Clip() async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_000_000]])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<60 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            let pb = try #require(buffer)
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<240 {
                for x in 0..<320 {
                    let v = UInt8(truncatingIfNeeded: (x * 7 + y * 3 + frame * 11) ^ (x * y))
                    let p = base + y * stride + x * 4
                    p[0] = v; p[1] = v &* 3; p[2] = v &+ 90; p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return url
    }

    @Test("An H.264 video is re-encoded to a smaller, playable HEVC file; a second run leaves it alone")
    func compressesOnce() async throws {
        let url = try await makeH264Clip()
        defer { try? FileManager.default.removeItem(at: url) }

        let first = try await VideoCompressor.compress(url, minimumSaving: 0)
        guard case let .compressed(from, to) = first else {
            Issue.record("expected .compressed, got \(first)"); return
        }
        #expect(to < from)

        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let codec = try await track.load(.formatDescriptions).map(CMFormatDescriptionGetMediaSubType)
        #expect(codec == [kCMVideoCodecType_HEVC])
        #expect(try await AVURLAsset(url: url).load(.duration).seconds > 1.9)

        #expect(try await VideoCompressor.compress(url) == .alreadyHEVC)
        // Only this clip's files: the other test compresses its own clip in parallel.
        let stem = url.deletingPathExtension().lastPathComponent
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            .filter { $0.contains(stem) && $0.contains("compressing") }
        #expect(leftovers.isEmpty)
    }

    @Test("The original is kept when the HEVC copy is not smaller enough")
    func keepsOriginalWhenNotWorthIt() async throws {
        let url = try await makeH264Clip()
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize

        let result = try await VideoCompressor.compress(url, bitRateFactor: 1.5, minimumSaving: 0.99)
        guard case .notWorthIt = result else { Issue.record("expected .notWorthIt, got \(result)"); return }
        #expect(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == before)
    }
}
