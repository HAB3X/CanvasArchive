import Foundation

// =============================================================================
// HTMLText.swift
//
// A small, dependency-free HTML → text / AttributedString converter for the
// places the app shows Canvas HTML in a native `Text` (discussion replies,
// assignment previews). It is deliberately not a full HTML engine: full-page
// reading goes through `LocalHTMLView` (WKWebView). This keeps deep reply
// trees cheap while still decoding entities, keeping paragraph/list structure,
// and preserving links and bold/italic.
// =============================================================================

enum HTMLText {

    // MARK: - Entities

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "lsquo": "‘", "rsquo": "’",
        "ldquo": "“", "rdquo": "”", "bull": "•", "middot": "·", "copy": "©",
        "reg": "®", "trade": "™", "deg": "°", "times": "×", "divide": "÷",
        "euro": "€", "pound": "£", "laquo": "«", "raquo": "»"
    ]

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") {
                let body = s[s.index(after: i)..<semi]
                if let decoded = decodeEntityBody(body) {
                    out += decoded
                    i = s.index(after: semi)
                    continue
                }
            }
            out.append(c)
            i = s.index(after: i)
        }
        return out
    }

    private static func decodeEntityBody(_ body: Substring) -> String? {
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let scalar: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                scalar = UInt32(digits.dropFirst(), radix: 16)
            } else {
                scalar = UInt32(digits, radix: 10)
            }
            guard let v = scalar, let u = Unicode.Scalar(v) else { return nil }
            return String(Character(u))
        }
        return named[String(body)]
    }

    // MARK: - Plain text

    /// Plain text with paragraph breaks, list bullets and decoded entities.
    static func plainText(from html: String) -> String {
        var out = ""
        walk(html) { event in
            switch event {
            case .text(let t): out += t
            case .open(let tag, _):
                switch tag {
                case "br": out += "\n"
                case "li": out += "\n• "
                case "p", "div", "tr", "h1", "h2", "h3", "h4", "h5", "h6",
                     "ul", "ol", "blockquote", "table": out += "\n"
                default: break
                }
            case .close(let tag):
                switch tag {
                case "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
                     "blockquote", "table", "ul", "ol": out += "\n"
                default: break
                }
            }
        }
        // Collapse runs of spaces/tabs and 3+ newlines.
        return out
            .replacingOccurrences(of: "[ \\t\\u{00A0}]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " ?\\n ?", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Attributed text

    /// Rich (links, bold, italic, code) rendering as an `AttributedString`.
    static func attributed(from html: String) -> AttributedString {
        var result = AttributedString()
        var bold = 0, italic = 0, code = 0
        var linkStack: [URL?] = []
        var pendingNewlines = 0

        func append(_ text: String) {
            guard !text.isEmpty else { return }
            var run = AttributedString(text)
            var intent: InlinePresentationIntent = []
            if bold > 0 { intent.insert(.stronglyEmphasized) }
            if italic > 0 { intent.insert(.emphasized) }
            if code > 0 { intent.insert(.code) }
            if !intent.isEmpty { run.inlinePresentationIntent = intent }
            if let url = linkStack.last ?? nil { run.link = url }
            result.append(run)
        }
        func breakLine(_ n: Int = 1) { pendingNewlines = max(pendingNewlines, n) }
        func flushBreaks() {
            guard pendingNewlines > 0, !result.characters.isEmpty else {
                pendingNewlines = 0; return
            }
            result.append(AttributedString(String(repeating: "\n", count: pendingNewlines)))
            pendingNewlines = 0
        }

        walk(html) { event in
            switch event {
            case .text(let t):
                let collapsed = t.replacingOccurrences(of: "[ \\t\\n\\u{00A0}]+", with: " ",
                                                       options: .regularExpression)
                if collapsed.trimmingCharacters(in: .whitespaces).isEmpty {
                    if pendingNewlines == 0, !result.characters.isEmpty { append(" ") }
                } else {
                    flushBreaks()
                    append(collapsed)
                }
            case .open(let tag, let attrs):
                switch tag {
                case "b", "strong": bold += 1
                case "i", "em": italic += 1
                case "code", "pre", "tt": code += 1
                case "a":
                    linkStack.append(attrs["href"].flatMap { URL(string: $0) })
                case "br": breakLine()
                case "li": breakLine(); flushBreaks(); append("• ")
                case "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
                     "ul", "ol", "blockquote", "table", "tr": breakLine()
                case "img":
                    flushBreaks()
                    let alt = attrs["alt"].flatMap { $0.isEmpty ? nil : $0 }
                    append("[image\(alt.map { ": \($0)" } ?? "")]")
                default: break
                }
            case .close(let tag):
                switch tag {
                case "b", "strong": bold = max(0, bold - 1)
                case "i", "em": italic = max(0, italic - 1)
                case "code", "pre", "tt": code = max(0, code - 1)
                case "a": if !linkStack.isEmpty { linkStack.removeLast() }
                case "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
                     "blockquote", "table": breakLine(2)
                case "li", "tr": breakLine()
                default: break
                }
            }
        }
        return result
    }

    // MARK: - Images

    struct ImageRef: Equatable {
        var src: String
        var alt: String?
    }

    /// Every `<img src>` in document order (data: URIs excluded).
    static func images(in html: String) -> [ImageRef] {
        var out: [ImageRef] = []
        walk(html) { event in
            if case .open("img", let attrs) = event, let src = attrs["src"],
               !src.isEmpty, !src.hasPrefix("data:") {
                out.append(ImageRef(src: src, alt: attrs["alt"]))
            }
        }
        return out
    }

    /// For the localized discussion document the sync engine writes
    /// (`<article data-entry-id="N">…</article>` per reply), the images that
    /// belong to each reply, keyed by entry id.
    static func entryImages(inDiscussionDocument html: String) -> [Int: [ImageRef]] {
        var out: [Int: [ImageRef]] = [:]
        var current: Int?
        walk(html) { event in
            switch event {
            case .open("article", let attrs):
                current = attrs["data-entry-id"].flatMap(Int.init)
            case .close("article"):
                current = nil
            case .open("img", let attrs):
                if let id = current, let src = attrs["src"], !src.isEmpty, !src.hasPrefix("data:") {
                    out[id, default: []].append(ImageRef(src: src, alt: attrs["alt"]))
                }
            default: break
            }
        }
        return out
    }

    // MARK: - Tokenizer

    private enum Event {
        case text(String)
        case open(tag: String, attrs: [String: String])
        case close(tag: String)
    }

    /// Tags whose entire content is dropped.
    private static let skipped: Set<String> = ["script", "style", "head", "noscript"]

    private static func walk(_ html: String, _ emit: (Event) -> Void) {
        var i = html.startIndex
        var skipUntil: String?
        var textStart = i

        func flushText(upTo end: String.Index) {
            guard textStart < end, skipUntil == nil else { return }
            emit(.text(decodeEntities(String(html[textStart..<end]))))
        }

        while i < html.endIndex {
            guard html[i] == "<" else { i = html.index(after: i); continue }

            // Comments.
            if html[i...].hasPrefix("<!--") {
                flushText(upTo: i)
                if let end = html.range(of: "-->", range: i..<html.endIndex) {
                    i = end.upperBound
                } else { i = html.endIndex }
                textStart = i
                continue
            }
            // Tag end, quote-aware.
            var j = html.index(after: i)
            var quote: Character?
            var closed = false
            while j < html.endIndex {
                let ch = html[j]
                if let q = quote { if ch == q { quote = nil } }
                else if ch == "\"" || ch == "'" { quote = ch }
                else if ch == ">" { closed = true; break }
                j = html.index(after: j)
            }
            guard closed else {   // lone "<" in text: leave it in the text run
                i = html.index(after: i); continue
            }
            flushText(upTo: i)
            let inner = String(html[html.index(after: i)..<j])
            i = html.index(after: j)
            textStart = i
            guard !inner.isEmpty, inner.first != "!", inner.first != "?" else { continue }

            let isClose = inner.hasPrefix("/")
            let body = isClose ? String(inner.dropFirst()) : inner
            let name = String(body.prefix { !$0.isWhitespace && $0 != "/" }).lowercased()
            guard !name.isEmpty else { continue }

            if let skip = skipUntil {
                if isClose, name == skip { skipUntil = nil }
                continue
            }
            if isClose {
                emit(.close(tag: name))
            } else {
                if skipped.contains(name), !inner.hasSuffix("/") { skipUntil = name; continue }
                emit(.open(tag: name, attrs: parseAttributes(String(body.dropFirst(name.count)))))
            }
        }
        flushText(upTo: html.endIndex)
    }

    private static func parseAttributes(_ s: String) -> [String: String] {
        var attrs: [String: String] = [:]
        var i = s.startIndex
        while i < s.endIndex {
            while i < s.endIndex, s[i].isWhitespace || s[i] == "/" { i = s.index(after: i) }
            let nameStart = i
            while i < s.endIndex, !s[i].isWhitespace, s[i] != "=", s[i] != "/" { i = s.index(after: i) }
            let name = s[nameStart..<i].lowercased()
            guard !name.isEmpty else { break }
            while i < s.endIndex, s[i].isWhitespace { i = s.index(after: i) }
            guard i < s.endIndex, s[i] == "=" else { attrs[name] = ""; continue }
            i = s.index(after: i)
            while i < s.endIndex, s[i].isWhitespace { i = s.index(after: i) }
            guard i < s.endIndex else { break }
            var value = ""
            if s[i] == "\"" || s[i] == "'" {
                let q = s[i]
                i = s.index(after: i)
                let vs = i
                while i < s.endIndex, s[i] != q { i = s.index(after: i) }
                value = String(s[vs..<i])
                if i < s.endIndex { i = s.index(after: i) }
            } else {
                let vs = i
                while i < s.endIndex, !s[i].isWhitespace { i = s.index(after: i) }
                value = String(s[vs..<i])
            }
            attrs[name] = decodeEntities(value)
        }
        return attrs
    }
}

extension String {
    /// Tag-stripped, entity-decoded plain text with paragraph/list structure.
    var plainTextFromHTML: String { HTMLText.plainText(from: self) }

    /// Rich text (links, bold, italic) for a native `Text`.
    var attributedFromHTML: AttributedString { HTMLText.attributed(from: self) }
}
