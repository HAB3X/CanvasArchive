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

    /// The spoken text of a WebVTT file, cue numbers, times and tags removed,
    /// with cues joined into running text.
    public static func transcript(fromWebVTT vtt: String) -> String {
        var words: [String] = []
        for block in vtt.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n").map(String.init)
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let text = lines[(timing + 1)...]
                .map { $0.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression) }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { words.append(text) }
        }
        return words.joined(separator: " ")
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

    /// The caption tracks saved beside `video`, in language order.
    public static func saved(forVideo video: String, courseDir: URL) -> [SavedCaption] {
        let dir = (video as NSString).deletingLastPathComponent
        let prefix = (stem(of: video) as NSString).lastPathComponent + "."
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: courseDir.appendingPathComponent(dir).path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".vtt") }.sorted().compactMap { name in
            let path = (dir as NSString).appendingPathComponent(name)
            guard let text = try? String(contentsOf: courseDir.appendingPathComponent(path), encoding: .utf8)
            else { return nil }
            let language = String(name.dropFirst(prefix.count).dropLast(".vtt".count))
            return SavedCaption(path: path, language: language, transcript: transcript(fromWebVTT: text))
        }
    }

    /// A `<video>` for the course-relative `video`, with its caption tracks
    /// (the first shown by default) and each track's transcript beneath it,
    /// which also makes the lecture's words searchable. `prefix` leads from
    /// the page to the course root.
    public static func videoElement(video: String, captions: [SavedCaption], prefix: String,
                                    style: String? = nil) -> String {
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
        for c in captions where !c.transcript.isEmpty {
            html += "<details class=\"ca-transcript\"><summary>Transcript (\(HTMLParsing.encodeText(c.label)))</summary>"
                + "<p>\(HTMLParsing.encodeText(c.transcript))</p></details>"
        }
        return html
    }

    private static func stem(of video: String) -> String {
        (video as NSString).deletingPathExtension
    }
}
