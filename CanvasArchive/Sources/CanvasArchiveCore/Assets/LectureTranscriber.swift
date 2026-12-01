import Foundation
#if canImport(Speech)
import AVFoundation
import CoreMedia
import Speech
#endif

// =============================================================================
// LectureTranscriber.swift
//
// Captions for a saved lecture that has none, made on this Mac by Apple's
// speech model (SpeechAnalyzer, macOS 26 and later). Nothing leaves the Mac;
// the first use may download the language model through macOS. Written beside
// the video as `<video stem>.<language>.vtt`, like captions Canvas provides,
// so the page plays it as a track and its words become searchable.
// =============================================================================

public enum LectureTranscriber {

    /// WebVTT for the speech in `media`, or nil when this Mac can't
    /// transcribe it (older macOS, no model for the language, no speech).
    public static func webVTT(of media: URL, locale: Locale = .current) async throws -> (language: String, vtt: String)? {
        #if canImport(Speech)
        if #available(macOS 26, iOS 26, *) {
            return try await transcribe(media, locale: locale)
        }
        #endif
        return nil
    }

    /// Hidden marker saying a transcript was tried for this video.
    static func triedMarker(forVideo video: String) -> String {
        let name = (video as NSString).lastPathComponent
        return ((video as NSString).deletingLastPathComponent as NSString).appendingPathComponent(".\(name).transcribed")
    }

    /// Cues as a WebVTT file.
    public static func webVTT(cues: [Captions.Cue]) -> String {
        func stamp(_ t: Double) -> String {
            let ms = Int((max(0, t) * 1000).rounded())
            return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        var out = "WEBVTT\n"
        for (i, cue) in cues.enumerated() {
            out += "\n\(i + 1)\n\(stamp(cue.start)) --> \(stamp(cue.end))\n\(cue.text)\n"
        }
        return out
    }

    #if canImport(Speech)
    @available(macOS 26, iOS 26, *)
    private static func transcribe(_ media: URL, locale: Locale) async throws -> (language: String, vtt: String)? {
        guard SpeechTranscriber.isAvailable,
              let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await install.downloadAndInstall()
        }
        let file = try AVAudioFile(forReading: media)
        let collect = Task {
            var cues: [Captions.Cue] = []
            for try await result in transcriber.results where result.isFinal {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                cues.append(Captions.Cue(start: result.range.start.seconds,
                                         end: CMTimeRangeGetEnd(result.range).seconds, text: text))
            }
            return cues
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if let end = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: end)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        let cues = try await collect.value
        guard !cues.isEmpty else { return nil }
        return (supported.language.languageCode?.identifier ?? "en", webVTT(cues: cues))
    }
    #endif
}
