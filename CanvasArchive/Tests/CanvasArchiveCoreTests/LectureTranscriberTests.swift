import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("On-device lecture transcripts")
struct LectureTranscriberTests {

    @Test("Cues become a WebVTT file the caption reader reads back")
    func vtt() {
        let cues = [Captions.Cue(start: 1.5, end: 4, text: "Welcome to week one."),
                    Captions.Cue(start: 3725.25, end: 3727, text: "That's all.")]
        let vtt = LectureTranscriber.webVTT(cues: cues)
        #expect(vtt.hasPrefix("WEBVTT\n"))
        #expect(vtt.contains("01:02:05.250 --> 01:02:07.000"))
        #expect(Captions.cues(fromWebVTT: vtt) == cues)
    }

    /// Needs macOS 26 and Apple's speech model, so it runs only when asked:
    /// CANVASARCHIVE_SPEECH_TEST=1 swift test --filter LectureTranscriber
    /// (CANVASARCHIVE_SPEECH_FILE=<a lecture .mp4> tries a real recording instead).
    @Test("Speech in a saved lecture becomes captions",
          .enabled(if: ProcessInfo.processInfo.environment["CANVASARCHIVE_SPEECH_TEST"] == "1"))
    func realSpeech() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = ProcessInfo.processInfo.environment["CANVASARCHIVE_SPEECH_FILE"].map { URL(fileURLWithPath: $0) } ?? dir.appendingPathComponent("lecture.m4a")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", audio.path, "--data-format=aac",
                         "Welcome to the first lecture. Today we cover supply and demand."]
        if !FileManager.default.fileExists(atPath: audio.path) { try say.run(); say.waitUntilExit() }
        let made = try #require(try await LectureTranscriber.webVTT(of: audio, locale: Locale(identifier: "en_US")))
        #expect(made.language == "en")
        #expect(Captions.transcript(fromWebVTT: made.vtt).lowercased().contains("supply and demand"))
    }
}
