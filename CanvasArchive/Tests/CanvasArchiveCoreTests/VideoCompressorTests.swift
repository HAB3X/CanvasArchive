import Testing
import Foundation
import AVFoundation
@testable import CanvasArchiveCore

@Suite("Video compression")
struct VideoCompressorTests {

    /// A 2-second 320x240 H.264 clip at a generous bit rate. `lean` content
    /// (a smooth gradient) encodes far below `minimumSourceBitRate`; the
    /// default (fine static texture, a moving block) encodes well above it and
    /// shrinks reliably in HEVC — pure noise made that a coin flip.
    private func makeH264Clip(lean: Bool = false) async throws -> URL {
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
                    let inBlock = abs(x - (40 + frame * 3)) < 30 && abs(y - 120) < 30
                    let background = lean ? (x + y) / 3 : ((x ^ y) & 15) * 15
                    let v = inBlock ? UInt8(230) : UInt8(truncatingIfNeeded: background)
                    let p = base + y * stride + x * 4
                    p[0] = v; p[1] = v &+ 20; p[2] = inBlock ? 40 : 200; p[3] = 255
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
        // Remembered, so the next pass does not encode it again.
        #expect(try await VideoCompressor.compress(url) == .previouslyKept)
    }

    @Test("The archive pass visits each saved lecture video once and clears interrupted temp files")
    func archivePass() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("arch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = ArchiveLayout(root: root)
        let videoDir = layout.mediaDirectory(forCourseDir: layout.courseDirectory(courseCode: "C", canvasID: 1))
            .appendingPathComponent("video")
        try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
        let clip = try await makeH264Clip()
        try FileManager.default.moveItem(at: clip, to: videoDir.appendingPathComponent("lecture.mp4"))
        let stale = videoDir.appendingPathComponent(".lecture.compressing.mp4")
        try Data(count: 10).write(to: stale)

        actor Seen { var updates: [VideoCompressionPass] = []; func add(_ p: VideoCompressionPass) { updates.append(p) } }
        let seen = Seen()
        let pass = await VideoCompressor.compressSavedVideos(in: layout) { await seen.add($0) }

        // Whether this noise-like clip shrinks 15% is the encoder's call (covered
        // above); the pass must visit it once and account for it either way.
        #expect(pass.total == 1 && pass.done == 1 && pass.failed == 0)
        #expect(pass.compressed + pass.kept == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(await seen.updates.map(\.done) == [0, 1])
    }

    @Test("Only one compression pass runs per archive; a second one steps aside")
    func onePassAtATime() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = ArchiveLayout(root: root)
        let videoDir = layout.mediaDirectory(forCourseDir: layout.courseDirectory(courseCode: "C", canvasID: 1))
            .appendingPathComponent("video")
        try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
        let video = videoDir.appendingPathComponent("lecture.mp4")
        try FileManager.default.moveItem(at: try await makeH264Clip(), to: video)
        let stale = videoDir.appendingPathComponent(".lecture.compressing-OTHER.mp4")
        try Data(count: 10).write(to: stale)

        // Another pass (here: another holder of the same lock) is running.
        let other = try #require(ArchiveLock(root: root, name: ".video-compression.lock"))
        let skipped = await VideoCompressor.compressSavedVideos(in: layout)
        #expect(skipped == VideoCompressionPass())
        #expect(FileManager.default.fileExists(atPath: stale.path))   // its temp file is left alone
        other.release()

        let ran = await VideoCompressor.compressSavedVideos(in: layout)
        #expect(ran.total == 1 && ran.done == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }

    @Test("A video already below the minimum bit rate is skipped without encoding, and remembered")
    func leanVideoSkipped() async throws {
        let url = try await makeH264Clip(lean: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        #expect(try await VideoCompressor.compress(url) == .alreadyLean)
        #expect(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == before)
        #expect(try await VideoCompressor.compress(url) == .previouslyKept)
    }
}
