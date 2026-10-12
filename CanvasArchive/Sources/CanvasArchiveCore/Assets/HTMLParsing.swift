import Foundation

// =============================================================================
// HTMLParsing.swift
//
// A small, dependency-free HTML *scanner* — deliberately NOT a DOM.
//
// The archive rewriter has exactly one job on a Canvas body: find every
// attribute that points at a resource (an image, a stylesheet, a file link, an
// embed) and repoint it at the localized copy, while changing *nothing else*.
// Canvas bodies are authored in the Rich Content Editor and round-tripped
// through TinyMCE; they contain hand-pasted fragments, conditional comments,
// `<script>` blocks from LTI snippets, MathJax spans, and attribute quoting of
// every style. A full parse-and-reserialize would silently "tidy" all of that
// and produce a diff on every sync (see `ContentHasher` for why that is
// expensive). So this scanner works on the raw `String` and splices only the
// attribute-value substrings it is told to change — every other byte, including
// whitespace, attribute order, quote characters and letter case, is preserved.
//
// What it understands:
//   * tag boundaries with quote-aware `>` detection
//   * `<!-- comments -->`, `<!doctype …>`, `<![CDATA[ … ]]>`
//   * raw-text elements (`<script>`, `<style>`) whose bodies must not be
//     scanned for tags
//   * double / single / unquoted attribute values, valueless attributes,
//     self-closing `/>`
//   * `style="… url(…) …"` — the one place a URL hides *inside* a value
//   * `srcset="a 1x, b 2x"` comma lists
//   * HTML entity decode/encode for the value handed to / returned from the
//     caller's transform
//
// Everything here is pure and `Sendable`.
// =============================================================================

// MARK: - HTMLParsing

public enum HTMLParsing: Sendable {

    // MARK: URL-bearing attributes

    /// Per-tag attributes whose value is a URL the rewriter may repoint.
    /// Lower-cased tag name → lower-cased attribute names.
    ///
    /// `form/@action` is intentionally excluded: rewriting a form target can
    /// change submission semantics, and Canvas bodies never legitimately post
    /// to an archived path.
    public static let urlAttributes: [String: Set<String>] = [
        "a":      ["href"],
        "area":   ["href"],
        "link":   ["href"],
        "img":    ["src", "data-src", "data-url", "longdesc"],
        "script": ["src"],
        "iframe": ["src"],
        "embed":  ["src"],
        "source": ["src", "srcset"],
        "video":  ["src", "poster"],
        "audio":  ["src"],
        "object": ["data"],
        "track":  ["src"],
        "input":  ["src"]
    ]

    /// Attributes that carry a URL regardless of the tag they sit on. Canvas'
    /// RCE sprays `data-api-endpoint` onto every file/page link and it is the
    /// most reliable pointer back to the canonical API object.
    public static let universalURLAttributes: Set<String> = [
        "data-api-endpoint", "data-download-url"
    ]

    /// Raw-text elements: everything between the start and end tag is opaque and
    /// must never be scanned for nested tags.
    static let rawTextElements: Set<String> = ["script", "style"]

    // MARK: - rewriteAttributes

    /// Rewrite resource-bearing attributes in `html`, preserving every other
    /// byte exactly.
    ///
    /// `transform` is called with the **lower-cased** tag name, the
    /// **lower-cased** attribute name, and the **entity-decoded** attribute
    /// value. Return a replacement string to substitute that value, or `nil` to
    /// leave it untouched. The returned string is re-encoded for the value's
    /// original quoting context (an unquoted value that gains a space/quote is
    /// promoted to a double-quoted value).
    ///
    /// For `style` the transform is invoked once per `url(...)` token with
    /// `attr == "style"` and `value` set to the URL inside the parentheses.
    /// For `srcset` it is invoked once per candidate with `attr == "srcset"`.
    ///
    /// The closure is synchronous and non-escaping; capture a reference type to
    /// accumulate discoveries.
    public static func rewriteAttributes(
        in html: String,
        using transform: (_ tag: String, _ attr: String, _ value: String) -> String?
    ) -> String {
        var out = ""
        out.reserveCapacity(html.count + 64)

        var i = html.startIndex
        let end = html.endIndex

        while i < end {
            let c = html[i]
            guard c == "<" else {
                out.append(c)
                i = html.index(after: i)
                continue
            }

            let rest = html[i...]

            // Comments / CDATA / doctype / processing-ish — copy verbatim.
            if rest.hasPrefix("<!--") {
                let close = rest.range(of: "-->")?.upperBound ?? end
                out += html[i..<close]
                i = close
                continue
            }
            if rest.hasPrefix("<![CDATA[") {
                let close = rest.range(of: "]]>")?.upperBound ?? end
                out += html[i..<close]
                i = close
                continue
            }
            if rest.hasPrefix("<!") || rest.hasPrefix("<?") {
                let close = html[i...].firstIndex(of: ">").map { html.index(after: $0) } ?? end
                out += html[i..<close]
                i = close
                continue
            }

            // Is this actually a tag? `<` followed by a letter or `/`.
            let afterLT = html.index(after: i)
            guard afterLT < end, html[afterLT].isLetter || html[afterLT] == "/" else {
                out.append(c)
                i = html.index(after: i)
                continue
            }

            // Find the tag's closing `>`, honoring quoted attribute values.
            guard let gt = quoteAwareTagEnd(in: html, from: afterLT) else {
                // Unterminated tag: copy the remainder as text.
                out += html[i...]
                i = end
                continue
            }

            let tagSlice = html[i...gt]                 // "<...>"
            let parsed = ParsedStartTag(tagSlice)
            out += parsed.rebuilt(using: transform)
            i = html.index(after: gt)

            // Raw-text element bodies: copy through the matching close tag.
            if !parsed.isEndTag, !parsed.isSelfClosing,
               HTMLParsing.rawTextElements.contains(parsed.name) {
                let closer = "</\(parsed.name)"
                if let r = html.range(of: closer, options: .caseInsensitive, range: i..<end) {
                    out += html[i..<r.lowerBound]
                    i = r.lowerBound
                } else {
                    out += html[i..<end]
                    i = end
                }
            }
        }

        return out
    }

    /// Index just past the `>` that ends the tag whose name starts at `from`,
    /// skipping any `>` that appears inside a single- or double-quoted value.
    static func quoteAwareTagEnd(in s: String, from: String.Index) -> String.Index? {
        var j = from
        var quote: Character? = nil
        while j < s.endIndex {
            let ch = s[j]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ">" {
                return j
            }
            j = s.index(after: j)
        }
        return nil
    }

    // MARK: - Tag tokenization (used by the media / math detectors)

    /// A start or end tag located in a source string, with the byte range it
    /// occupies so a caller can splice a replacement for the whole element.
    public struct Tag: Sendable {
        public var name: String                       // lower-cased
        public var isEndTag: Bool
        public var isSelfClosing: Bool
        public var attributes: [String: String]       // lower-cased keys, entity-decoded values
        public var range: Range<String.Index>         // the `<…>` span in the source

        public func attr(_ key: String) -> String? { attributes[key.lowercased()] }
    }

    /// All start/end tags in document order. Comments, CDATA and raw-text
    /// bodies are skipped so a `<` inside inline JavaScript is never mistaken
    /// for a tag.
    public static func scanTags(in html: String) -> [Tag] {
        var tags: [Tag] = []
        var i = html.startIndex
        let end = html.endIndex

        while i < end {
            guard html[i] == "<" else { i = html.index(after: i); continue }
            let rest = html[i...]

            if rest.hasPrefix("<!--") {
                i = rest.range(of: "-->")?.upperBound ?? end
                continue
            }
            if rest.hasPrefix("<![CDATA[") {
                i = rest.range(of: "]]>")?.upperBound ?? end
                continue
            }
            if rest.hasPrefix("<!") || rest.hasPrefix("<?") {
                i = html[i...].firstIndex(of: ">").map { html.index(after: $0) } ?? end
                continue
            }

            let afterLT = html.index(after: i)
            guard afterLT < end, html[afterLT].isLetter || html[afterLT] == "/" else {
                i = html.index(after: i)
                continue
            }
            guard let gt = quoteAwareTagEnd(in: html, from: afterLT) else { break }

            let slice = html[i...gt]
            let parsed = ParsedStartTag(slice)
            let tag = Tag(name: parsed.name,
                          isEndTag: parsed.isEndTag,
                          isSelfClosing: parsed.isSelfClosing,
                          attributes: parsed.attributeMap(),
                          range: i..<html.index(after: gt))
            tags.append(tag)
            i = html.index(after: gt)

            if !parsed.isEndTag, !parsed.isSelfClosing,
               HTMLParsing.rawTextElements.contains(parsed.name) {
                let closer = "</\(parsed.name)"
                i = html.range(of: closer, options: .caseInsensitive, range: i..<end)?.lowerBound ?? end
            }
        }
        return tags
    }

    /// The byte range of the whole element that opens with `openTag`, from the
    /// start of `<open>` through the end of its matching `</close>` (nesting
    /// aware). Falls back to the start tag's own range when no close is found
    /// (void elements, malformed markup).
    public static func elementRange(in html: String, openTag: Tag) -> Range<String.Index> {
        guard !openTag.isEndTag, !openTag.isSelfClosing else { return openTag.range }
        let name = openTag.name
        var depth = 1
        var cursor = openTag.range.upperBound
        while cursor < html.endIndex {
            guard let lt = html.range(of: "<", range: cursor..<html.endIndex) else { break }
            let sub = html[lt.lowerBound...]
            if sub.hasPrefix("<!--") {
                cursor = sub.range(of: "-->")?.upperBound ?? html.endIndex
                continue
            }
            let openPrefix = "<\(name)"
            let closePrefix = "</\(name)"
            if sub.lowercased().hasPrefix(closePrefix),
               let gt = HTMLParsing.quoteAwareTagEnd(in: html, from: html.index(after: lt.lowerBound)) {
                depth -= 1
                cursor = html.index(after: gt)
                if depth == 0 { return openTag.range.lowerBound..<cursor }
                continue
            }
            if sub.lowercased().hasPrefix(openPrefix),
               let gt = HTMLParsing.quoteAwareTagEnd(in: html, from: html.index(after: lt.lowerBound)) {
                let afterName = html.index(lt.lowerBound, offsetBy: openPrefix.count)
                if afterName <= gt, afterName == html.endIndex || " />\t\n\r".contains(html[afterName]) || afterName == gt {
                    depth += 1
                }
                cursor = html.index(after: gt)
                continue
            }
            cursor = html.index(after: lt.lowerBound)
        }
        return openTag.range
    }

    // MARK: - Entity helpers

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": "\u{00A0}", "copy": "\u{00A9}", "reg": "\u{00AE}",
        "hellip": "\u{2026}", "mdash": "\u{2014}", "ndash": "\u{2013}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
        "times": "\u{00D7}", "divide": "\u{00F7}", "deg": "\u{00B0}"
    ]

    /// Decode the HTML entities an attribute value can realistically carry.
    /// Unknown entities are left verbatim (never a crash, never data loss).
    public static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            guard s[i] == "&" else { out.append(s[i]); i = s.index(after: i); continue }
            guard let semi = s[i...].firstIndex(of: ";"),
                  s.distance(from: i, to: semi) <= 12 else {
                out.append("&"); i = s.index(after: i); continue
            }
            let body = s[s.index(after: i)..<semi]
            if body.hasPrefix("#") {
                let numPart = body.dropFirst()
                let scalarValue: UInt32?
                if numPart.first == "x" || numPart.first == "X" {
                    scalarValue = UInt32(numPart.dropFirst(), radix: 16)
                } else {
                    scalarValue = UInt32(numPart, radix: 10)
                }
                if let v = scalarValue, let u = Unicode.Scalar(v) {
                    out.unicodeScalars.append(u)
                    i = s.index(after: semi)
                    continue
                }
            } else if let mapped = namedEntities[String(body)] {
                out += mapped
                i = s.index(after: semi)
                continue
            }
            out.append("&")
            i = s.index(after: i)
        }
        return out
    }

    /// Encode a value for re-insertion into a double-quoted attribute.
    public static func encodeAttribute(_ s: String, quote: Character = "\"") -> String {
        var out = s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        if quote == "\"" {
            out = out.replacingOccurrences(of: "\"", with: "&quot;")
        } else if quote == "'" {
            out = out.replacingOccurrences(of: "'", with: "&#39;")
        }
        return out
    }

    /// Encode a value for use as HTML *text* (element content).
    public static func encodeText(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

// MARK: - ParsedStartTag

/// One tag slice (`<img src="x">`, `</a>`, `<br/>`) decomposed into the pieces
/// the rewriter needs, with every value's byte range retained so unchanged
/// bytes can be copied through untouched.
struct ParsedStartTag {
    let source: Substring
    let name: String                       // lower-cased
    let isEndTag: Bool
    let isSelfClosing: Bool

    struct Attr {
        var nameLower: String
        var valueRange: Range<String.Index>?   // range within `source`, quotes excluded
        var quote: Character?                  // nil == unquoted / valueless
    }
    let attrs: [Attr]

    init(_ slice: Substring) {
        self.source = slice
        var idx = slice.index(after: slice.startIndex)   // skip '<'
        let endTag = idx < slice.endIndex && slice[idx] == "/"
        self.isEndTag = endTag
        if endTag { idx = slice.index(after: idx) }

        // Tag name.
        var nameEnd = idx
        while nameEnd < slice.endIndex {
            let ch = slice[nameEnd]
            if ch.isWhitespace || ch == ">" || ch == "/" { break }
            nameEnd = slice.index(after: nameEnd)
        }
        self.name = slice[idx..<nameEnd].lowercased()
        idx = nameEnd

        // Attributes.
        var collected: [Attr] = []
        var sawTrailingSlash = false
        while idx < slice.endIndex {
            while idx < slice.endIndex, slice[idx].isWhitespace { idx = slice.index(after: idx) }
            guard idx < slice.endIndex else { break }
            if slice[idx] == ">" { break }
            if slice[idx] == "/" {
                sawTrailingSlash = true
                idx = slice.index(after: idx)
                continue
            }

            // Attribute name.
            var anEnd = idx
            while anEnd < slice.endIndex {
                let ch = slice[anEnd]
                if ch.isWhitespace || ch == "=" || ch == ">" || ch == "/" { break }
                anEnd = slice.index(after: anEnd)
            }
            let attrName = slice[idx..<anEnd].lowercased()
            idx = anEnd
            while idx < slice.endIndex, slice[idx].isWhitespace { idx = slice.index(after: idx) }

            guard idx < slice.endIndex, slice[idx] == "=" else {
                if !attrName.isEmpty {
                    collected.append(Attr(nameLower: attrName, valueRange: nil, quote: nil))
                }
                continue
            }
            idx = slice.index(after: idx)                 // skip '='
            while idx < slice.endIndex, slice[idx].isWhitespace { idx = slice.index(after: idx) }
            guard idx < slice.endIndex else {
                collected.append(Attr(nameLower: attrName, valueRange: nil, quote: nil))
                break
            }

            let q = slice[idx]
            if q == "\"" || q == "'" {
                let vStart = slice.index(after: idx)
                var vEnd = vStart
                while vEnd < slice.endIndex, slice[vEnd] != q { vEnd = slice.index(after: vEnd) }
                collected.append(Attr(nameLower: attrName, valueRange: vStart..<vEnd, quote: q))
                idx = vEnd < slice.endIndex ? slice.index(after: vEnd) : vEnd
            } else {
                let vStart = idx
                var vEnd = vStart
                while vEnd < slice.endIndex {
                    let ch = slice[vEnd]
                    if ch.isWhitespace || ch == ">" { break }
                    vEnd = slice.index(after: vEnd)
                }
                collected.append(Attr(nameLower: attrName, valueRange: vStart..<vEnd, quote: nil))
                idx = vEnd
            }
        }
        self.attrs = collected
        self.isSelfClosing = sawTrailingSlash
    }

    func attributeMap() -> [String: String] {
        var m: [String: String] = [:]
        for a in attrs {
            guard let r = a.valueRange else { m[a.nameLower] = m[a.nameLower] ?? ""; continue }
            m[a.nameLower] = HTMLParsing.decodeEntities(String(source[r]))
        }
        return m
    }

    /// Whether `attr` on this tag is eligible for URL rewriting.
    private func isRewritable(_ attr: String) -> Bool {
        if attr == "style" { return true }
        if HTMLParsing.universalURLAttributes.contains(attr) { return true }
        return HTMLParsing.urlAttributes[name]?.contains(attr) ?? false
    }

    /// Rebuild the tag, splicing only the attribute values the transform
    /// changed. Every other byte of `source` is copied through.
    func rebuilt(using transform: (String, String, String) -> String?) -> String {
        guard !isEndTag else { return String(source) }

        // (range-in-source, replacement-text) for each changed value.
        var edits: [(Range<String.Index>, String)] = []

        for a in attrs {
            guard let vr = a.valueRange, isRewritable(a.nameLower) else { continue }
            let raw = String(source[vr])
            let decoded = HTMLParsing.decodeEntities(raw)
            let quote = a.quote

            if a.nameLower == "style" {
                if let newValue = Self.rewriteStyleURLs(decoded, tag: name, transform: transform),
                   newValue != decoded {
                    edits.append((vr, Self.encode(newValue, forOriginalQuote: quote)))
                }
            } else if a.nameLower == "srcset" {
                if let newValue = Self.rewriteSrcset(decoded, tag: name, transform: transform),
                   newValue != decoded {
                    edits.append((vr, Self.encode(newValue, forOriginalQuote: quote)))
                }
            } else if let replacement = transform(name, a.nameLower, decoded) {
                edits.append((vr, Self.encode(replacement, forOriginalQuote: quote)))
            }
        }

        guard !edits.isEmpty else { return String(source) }
        edits.sort { $0.0.lowerBound < $1.0.lowerBound }

        var out = ""
        out.reserveCapacity(source.count + 32)
        var cursor = source.startIndex
        for (range, text) in edits {
            if cursor < range.lowerBound { out += source[cursor..<range.lowerBound] }
            // Promote an unquoted value to double-quoted if it now needs it.
            if let q = quoteForEmission(originalQuote: attrQuote(for: range), replacement: text) {
                out.append(q)
                out += text
                out.append(q)
            } else {
                out += text
            }
            cursor = range.upperBound
        }
        if cursor < source.endIndex { out += source[cursor..<source.endIndex] }
        return out
    }

    private func attrQuote(for range: Range<String.Index>) -> Character? {
        attrs.first { $0.valueRange == range }?.quote
    }

    /// Returns the quote character to WRAP the replacement in, or `nil` to emit
    /// bare. A value that was already quoted keeps its quotes as part of the
    /// surrounding (unedited) source, so this only fires for originally-unquoted
    /// values that gained a space or quote.
    private func quoteForEmission(originalQuote: Character?, replacement: String) -> Character? {
        guard originalQuote == nil else { return nil }
        let needsQuote = replacement.contains { " \t\n\r\"'`<>=".contains($0) }
        return needsQuote ? "\"" : nil
    }

    private static func encode(_ value: String, forOriginalQuote q: Character?) -> String {
        HTMLParsing.encodeAttribute(value, quote: q ?? "\"")
    }

    // MARK: style="… url(…) …"

    static func rewriteStyleURLs(
        _ style: String, tag: String,
        transform: (String, String, String) -> String?
    ) -> String? {
        guard style.range(of: "url(", options: .caseInsensitive) != nil else { return nil }
        var result = ""
        var changed = false
        var i = style.startIndex
        while i < style.endIndex {
            guard let open = style.range(of: "url(", options: .caseInsensitive, range: i..<style.endIndex) else {
                result += style[i...]
                break
            }
            result += style[i..<open.upperBound]
            guard let close = style[open.upperBound...].firstIndex(of: ")") else {
                result += style[open.upperBound...]
                break
            }
            var inner = String(style[open.upperBound..<close])
            var lead = ""
            var trail = ""
            let trimmed = inner.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count >= 2 {
                lead = "\""; trail = "\""
                inner = String(trimmed.dropFirst().dropLast())
            } else if trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && trimmed.count >= 2 {
                lead = "'"; trail = "'"
                inner = String(trimmed.dropFirst().dropLast())
            } else {
                inner = trimmed
            }
            if let replacement = transform(tag, "style", inner) {
                result += lead + replacement + trail
                changed = true
            } else {
                result += lead + inner + trail
            }
            i = close
        }
        return changed ? result : nil
    }

    // MARK: srcset="a 1x, b 2x"

    static func rewriteSrcset(
        _ srcset: String, tag: String,
        transform: (String, String, String) -> String?
    ) -> String? {
        let parts = srcset.split(separator: ",", omittingEmptySubsequences: false)
        var changed = false
        let rebuilt = parts.map { part -> String in
            let leadingWS = part.prefix { $0.isWhitespace }
            let core = part.drop { $0.isWhitespace }
            guard let firstWS = core.firstIndex(where: { $0.isWhitespace }) else {
                if core.isEmpty { return String(part) }
                if let r = transform(tag, "srcset", String(core)) { changed = true; return leadingWS + r }
                return String(part)
            }
            let url = String(core[..<firstWS])
            let descriptor = core[firstWS...]
            if let r = transform(tag, "srcset", url) {
                changed = true
                return leadingWS + r + descriptor
            }
            return String(part)
        }.joined(separator: ",")
        return changed ? rebuilt : nil
    }
}

// MARK: - Charset

extension HTMLParsing {
    /// Guarantee the document declares UTF-8. Canvas rich-text bodies are UTF-8
    /// on the wire and we write them back as UTF-8 bytes, but a `file://`
    /// document with no `<meta charset>` makes WebKit fall back to Windows-1252,
    /// which renders `“` / `—` / `’` as `â€œ` / `â€"` / `â€™` (mojibake).
    /// Inserts `<meta charset="utf-8">` as the first thing in `<head>` unless a
    /// charset is already declared. Idempotent.
    public static func ensuringUTF8Charset(_ html: String) -> String {
        // Already declared? (`<meta charset=…>` or `http-equiv content-type`).
        if let head = html.range(of: "<head", options: .caseInsensitive) {
            let headEnd = html.range(of: "</head", options: .caseInsensitive)?.lowerBound ?? html.endIndex
            let headSlice = html[head.lowerBound..<headEnd].lowercased()
            if headSlice.contains("charset") { return html }
        } else if html.prefix(2048).lowercased().contains("charset") {
            return html
        }

        let meta = "<meta charset=\"utf-8\">"

        // Prepend inside an existing <head …> so it lands in the first bytes.
        if let openHead = html.range(of: "<head", options: .caseInsensitive),
           let gt = html[openHead.lowerBound...].firstIndex(of: ">") {
            let after = html.index(after: gt)
            return html.replacingCharacters(in: after..<after, with: "\n" + meta)
        }
        // No <head>: create one after <html …>, else before <body>, else lead.
        if let htmlTag = html.range(of: "<html", options: .caseInsensitive),
           let gt = html[htmlTag.lowerBound...].firstIndex(of: ">") {
            let after = html.index(after: gt)
            return html.replacingCharacters(in: after..<after, with: "\n<head>" + meta + "</head>")
        }
        if let body = html.range(of: "<body", options: .caseInsensitive) {
            return html.replacingCharacters(in: body.lowerBound..<body.lowerBound,
                                            with: "<head>" + meta + "</head>\n")
        }
        return "<head>" + meta + "</head>\n" + html
    }
}

// MARK: - Mojibake repair

extension HTMLParsing {

    /// Signature substrings that appear when UTF-8 bytes were decoded once as
    /// Windows-1252 / Latin-1 and then re-stored. Real text almost never
    /// contains these; genuinely mojibaked text is dense with them.
    ///
    /// Two families:
    ///   * `Ã…`  — a UTF-8 lead byte 0xC3 (accented Latin letters) surfacing as
    ///     `Ã` followed by the trailing byte as a printable Latin-1 char.
    ///   * `â€…` / `â\u{80}…` — a UTF-8 lead byte 0xE2 (General Punctuation:
    ///     smart quotes, dashes, ellipsis) surfacing as `â` followed by the
    ///     continuation byte 0x80, which prints as U+0080 under Latin-1 or as
    ///     `€` under Windows-1252.
    private static let mojibakeTelltales: [String] = [
        "Ã©", "Ã¨", "Ã¢", "Ã«", "Ã¯", "Ã´", "Ã¶", "Ã¼", "Ã ", "Ã‰",
        "â€™", "â€œ", "â€\u{9d}", "â€“", "â€”", "â€¦",
        "â\u{80}", "Â\u{a0}", "Ã‚",
        "Ã", "â€"
    ]

    /// Count how many mojibake telltale sequences occur in `s`. Occurrences of
    /// each signature are counted non-overlapping; the per-signature counts are
    /// summed (so a single mangled char can legitimately trip both `Ã©` and the
    /// lone `Ã`).
    private static func mojibakeTelltaleCount(_ s: String) -> Int {
        guard !s.isEmpty else { return 0 }
        var total = 0
        for needle in mojibakeTelltales {
            var searchStart = s.startIndex
            while let r = s.range(of: needle, options: .literal, range: searchStart..<s.endIndex) {
                total += 1
                searchStart = r.upperBound
            }
        }
        return total
    }

    /// Repair text that was already double-encoded upstream: UTF-8 bytes that
    /// were once decoded as Windows-1252 / Latin-1 and re-stored, so a real
    /// “ (U+201C) shows up as the two chars â€œ. Canvas itself sometimes
    /// serves bodies like this and no charset tag can fix it — the bytes are
    /// wrong, not the declaration.
    ///
    /// Strategy: if the string contains several telltale sequences, re-encode
    /// it as Latin-1 bytes and decode those bytes as UTF-8. Only keep the
    /// result if it strictly REDUCES the telltale count (so clean text, and
    /// text that isn't actually mojibake, is returned untouched). Idempotent.
    /// Recover the bytes a mangled string was decoded from. Browsers (and
    /// Canvas's own pipeline) decode as Windows-1252, where a byte like 0x80
    /// becomes `€` — which Latin-1 cannot represent — while the five bytes
    /// cp1252 leaves undefined (0x81, 0x8D, 0x8F, 0x90, 0x9D) surface as the
    /// matching C1 control character. So: try cp1252 per character, fall back to
    /// the code point itself when it is below 256, give up otherwise.
    private static func originalBytes(of s: String) -> Data? {
        var bytes = Data()
        bytes.reserveCapacity(s.utf16.count)
        for ch in s {
            if let d = String(ch).data(using: .windowsCP1252), d.count == 1 {
                bytes.append(d[0])
            } else if ch.unicodeScalars.count == 1, let v = ch.unicodeScalars.first?.value, v < 256 {
                bytes.append(UInt8(v))
            } else {
                return nil
            }
        }
        return bytes
    }

    public static func repairDoubleEncodedUTF8(_ s: String) -> String {
        var current = s
        // Double-double-encoding happens; allow up to two corrective passes,
        // each of which must strictly reduce the telltale count or we stop.
        for _ in 0..<2 {
            let before = mojibakeTelltaleCount(current)
            guard before >= 2 else { break }
            guard let original = originalBytes(of: current) else { return current }
            guard let decoded = String(data: original, encoding: .utf8) else { return current }
            let after = mojibakeTelltaleCount(decoded)
            guard after < before else { break }
            current = decoded
        }
        return current
    }
}
