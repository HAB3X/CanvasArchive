import Foundation

// =============================================================================
// Captions.swift
//
// Caption files saved beside a video, as WebVTT (the only format an HTML
// <track> plays). Studio serves SubRip (.srt), which differs from WebVTT only
// in the header and the decimal comma in cue times.
// =============================================================================

public enum Captions {

    /// WebVTT text for a caption file in `format` ("srt" or "vtt").
    public static func webVTT(from text: String, format: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        if format == "vtt" || normalized.hasPrefix("WEBVTT") { return normalized }
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard line.contains("-->") else { return String(line) }
            return line.replacingOccurrences(of: #"(\d{2}:\d{2}:\d{2}),(\d{3})"#, with: "$1.$2",
                                             options: .regularExpression)
        }
        return "WEBVTT\n\n" + lines.joined(separator: "\n")
    }

    /// One timed line of captions.
    public struct Cue: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var text: String
    }

    /// The cues of a WebVTT file, tags removed, in file order. A cue whose
    /// times can't be read is skipped.
    public static func cues(fromWebVTT vtt: String) -> [Cue] {
        vtt.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n").map(String.init)
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let times = lines[timing].components(separatedBy: "-->")
            guard times.count == 2, let start = seconds(times[0]),
                  let end = seconds(times[1].split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) ?? "")
            else { return nil }
            let text = lines[(timing + 1)...]
                .map { $0.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression) }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : Cue(start: start, end: end, text: text)
        }
    }

    /// "01:02:03.500" or "02:03.500" → seconds.
    static func seconds(_ stamp: String) -> Double? {
        let parts = stamp.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let v = Double(part) else { return nil }
            total = total * 60 + v
        }
        return total
    }

    /// The spoken text of a WebVTT file, cue numbers, times and tags removed,
    /// with cues joined into running text.
    public static func transcript(fromWebVTT vtt: String) -> String {
        cues(fromWebVTT: vtt).map { $0.text.replacingOccurrences(of: "\n", with: " ") }.joined(separator: " ")
    }
}

// MARK: - Files beside a video

/// A caption track saved beside a video: `<video stem>.<language>.vtt`.
public struct SavedCaption: Sendable, Equatable {
    /// Course-relative path of the `.vtt` file.
    public var path: String
    public var language: String
    public var transcript: String

    /// "English" for "en"; the code itself when the system has no name for it.
    public var label: String {
        Locale(identifier: "en").localizedString(forLanguageCode: language) ?? language
    }
}

extension Captions {

    /// `media/video/Week 1-ab12.en.vtt` for `media/video/Week 1-ab12.mp4`.
    static func path(forVideo video: String, language: String) -> String {
        stem(of: video) + "." + PathSanitizer.component(language, maxLength: 16) + ".vtt"
    }

    /// Hidden marker saying this video's captions were fetched (even if there
    /// were none), so a re-sync doesn't ask Studio again.
    static func checkedMarker(forVideo video: String) -> String {
        let name = (video as NSString).lastPathComponent
        return ((video as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(".\(name).captions")
    }

    /// Media Tracks API entries as (language, WebVTT) pairs: the first track
    /// per language, empty or unlabelled ones skipped.
    static func tracksByLanguage(_ tracks: [(locale: String?, content: String?)]) -> [(String, String)] {
        var seen = Set<String>()
        var out: [(String, String)] = []
        for case let (locale?, content?) in tracks {
            let language = PathSanitizer.component(locale, maxLength: 16)
            guard !language.isEmpty, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(language).inserted else { continue }
            let body = content.replacingOccurrences(of: "\u{FEFF}", with: "")
            out.append((language, webVTT(from: body, format: body.hasPrefix("WEBVTT") ? "vtt" : "srt")))
        }
        return out
    }

    /// The caption tracks saved beside `video`, in language order.
    public static func saved(forVideo video: String, courseDir: URL) -> [SavedCaption] {
        let dir = (video as NSString).deletingLastPathComponent
        return files(besideVideo: courseDir.appendingPathComponent(video)).compactMap { language, url in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return SavedCaption(path: (dir as NSString).appendingPathComponent(url.lastPathComponent),
                                language: language, transcript: transcript(fromWebVTT: text))
        }
    }

    /// The `<video stem>.<language>.vtt` files beside a video file, in language order.
    public static func files(besideVideo video: URL) -> [(language: String, url: URL)] {
        let dir = video.deletingLastPathComponent()
        let prefix = video.deletingPathExtension().lastPathComponent + "."
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".vtt") }.sorted().map { name in
            (String(name.dropFirst(prefix.count).dropLast(".vtt".count)), dir.appendingPathComponent(name))
        }
    }

    /// A `<video>` for the course-relative `video`, with its caption tracks
    /// (the first shown by default) and each track's transcript beneath it,
    /// which also makes the lecture's words searchable. `prefix` leads from
    /// the page to the course root.
    public static func videoElement(video: String, captions: [SavedCaption], prefix: String,
                                    style: String? = nil, audio: String? = nil) -> String {
        func src(_ path: String) -> String {
            HTMLParsing.encodeAttribute(prefix + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path))
        }
        let styleAttr = style.map { " style=\"\(HTMLParsing.encodeAttribute($0))\"" } ?? ""
        var html = "<video controls preload=\"metadata\"\(styleAttr) src=\"\(src(video))\">"
        for (i, c) in captions.enumerated() {
            html += "<track kind=\"captions\" src=\"\(src(c.path))\" srclang=\"\(HTMLParsing.encodeAttribute(c.language))\" "
                + "label=\"\(HTMLParsing.encodeAttribute(c.label))\"\(i == 0 ? " default" : "")>"
        }
        html += "</video>"
        if let audio {
            html += "<p class=\"audio-copy\"><a href=\"\(src(audio))\">Listen to the audio only</a></p>"
        }
        for c in captions where !c.transcript.isEmpty {
            html += "<details class=\"ca-transcript\"><summary>Transcript (\(HTMLParsing.encodeText(c.label)))</summary>"
                + "<p>\(HTMLParsing.encodeText(c.transcript))</p></details>"
        }
        return html
    }

    /// The audio-only copy saved beside `video`, if there is one.
    public static func savedAudio(forVideo video: String, courseDir: URL) -> String? {
        let audio = stem(of: video) + ".m4a"
        return FileManager.default.fileExists(atPath: courseDir.appendingPathComponent(audio).path) ? audio : nil
    }

    private static func stem(of video: String) -> String {
        (video as NSString).deletingPathExtension
    }
}
