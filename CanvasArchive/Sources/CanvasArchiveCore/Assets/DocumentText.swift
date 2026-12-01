//
//  DocumentText.swift
//  CanvasArchiveCore
//
//  The words inside downloaded documents, for search.
//

import Foundation
import PDFKit
import Vision

/// Lecture slides and readings hold most of a course, so search covers PDF,
/// Word (.docx) and PowerPoint (.pptx) files, not just Canvas pages. Same
/// reading as the Windows/Linux port's `doctext.py`, plus text recognition
/// (Vision) for scanned PDF pages, which have no text layer.
public enum DocumentText {

    /// Enough for search to find a phrase anywhere in a long reading without
    /// one file swamping the index.
    public static let maxCharacters = 200_000
    /// Scanned pages read by text recognition, at most, per document.
    static let maxRecognizedPages = 60

    public static func canRead(_ url: URL) -> Bool {
        ["pdf", "docx", "pptx"].contains(url.pathExtension.lowercased())
    }

    /// The document's words, or "" when there are none to find (a damaged file,
    /// a format this can't read). Never throws: search is a bonus.
    public static func extract(_ url: URL) -> String {
        let text: String
        switch url.pathExtension.lowercased() {
        case "pdf": text = pdf(url)
        case "docx": text = zippedXML(url, entries: ["word/document.xml"], textTag: "w:t", breakTag: "</w:p>")
        case "pptx": text = slides(url)
        default: return ""
        }
        return String(tidy(text).prefix(maxCharacters))
    }

    // MARK: PDF

    private static func pdf(_ url: URL) -> String {
        guard let document = PDFDocument(url: url) else { return "" }
        var parts: [String] = []
        var size = 0, recognized = 0
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            var text = page.string ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, recognized < maxRecognizedPages {
                recognized += 1
                text = recognizeText(on: page)
            }
            parts.append(text)
            size += text.count
            if size >= maxCharacters { break }
        }
        return parts.joined(separator: "\n")
    }

    /// Text recognition for a scanned page (a picture with no text layer).
    private static func recognizeText(on page: PDFPage) -> String {
        let bounds = page.bounds(for: .mediaBox)
        let scale = 2000 / max(bounds.width, bounds.height, 1)
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        #if os(macOS)
        guard let image = page.thumbnail(of: size, for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return "" }
        #else
        guard let image = page.thumbnail(of: size, for: .mediaBox).cgImage else { return "" }
        #endif
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            return ""
        }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    // MARK: Word and PowerPoint (zip archives of XML)

    private static func slides(_ url: URL) -> String {
        let names = zipEntries(url).filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { slideNumber($0) < slideNumber($1) }
        return zippedXML(url, entries: names, textTag: "a:t", breakTag: nil, separator: "\n\n")
    }

    private static func slideNumber(_ name: String) -> Int {
        Int(name.dropFirst("ppt/slides/slide".count).dropLast(".xml".count)) ?? .max
    }

    /// The text runs (`<w:t>`, `<a:t>`) of the given entries; a paragraph
    /// break where `breakTag` closes one.
    private static func zippedXML(_ url: URL, entries: [String], textTag: String, breakTag: String?,
                                  separator: String = "\n") -> String {
        let run = try? NSRegularExpression(pattern: "<\(textTag)(?:\\s[^>]*)?>([^<]*)</\(textTag)>")
        return entries.compactMap { entry -> String? in
            guard let data = unzip(url, entry: entry), let run else { return nil }
            let xml = String(decoding: data, as: UTF8.self)
            let blocks = breakTag.map { xml.components(separatedBy: $0) } ?? [xml]
            let lines = blocks.map { block -> String in
                let range = NSRange(block.startIndex..., in: block)
                return run.matches(in: block, range: range)
                    .compactMap { Range($0.range(at: 1), in: block).map { String(block[$0]) } }
                    .joined(separator: breakTag == nil ? " " : "")
            }.filter { !$0.isEmpty }
            return unescape(lines.joined(separator: "\n"))
        }.joined(separator: separator)
    }

    private static func zipEntries(_ url: URL) -> [String] {
        guard let listing = run("/usr/bin/zipinfo", ["-1", url.path]) else { return [] }
        return String(decoding: listing, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    private static func unzip(_ url: URL, entry: String) -> Data? {
        run("/usr/bin/unzip", ["-p", url.path, entry])
    }

    /// The system's zip tools (always present on macOS); none on iOS.
    private static func run(_ tool: String, _ arguments: [String]) -> Data? {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
        #else
        return nil
        #endif
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func tidy(_ text: String) -> String {
        text.replacingOccurrences(of: "[ \\t\\u{00a0}]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\n\\s*\\n+", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
