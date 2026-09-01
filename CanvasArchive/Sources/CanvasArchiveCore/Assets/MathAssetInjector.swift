import Foundation

// =============================================================================
// MathAssetInjector.swift
//
// Makes LaTeX math in a Canvas body render with zero network access.
//
// Canvas produces math three ways, and a course can mix all three:
//
//   1. Raw delimiters typed into the RCE — `\( … \)`, `\[ … \]`, `$$ … $$`.
//   2. `<span class="math_equation">\( … \)</span>` — what the RCE's MathJax
//      plugin wraps around delimited math.
//   3. `<img class="equation_image" src="/equation_images/…"
//           data-equation-content="\int_0^1 x^2 dx" alt="LaTeX: …">` — a
//      server-rendered PNG. The `src` is a Canvas endpoint that will 404 in an
//      offline archive, so the PNG is useless; the LaTeX we need is sitting in
//      `data-equation-content`.
//
// This injector:
//   * rewrites every `equation_image` `<img>` into
//     `<span class="math-tex">\( … \)</span>` so case 3 collapses into case 1;
//   * if any math is present, injects the vendored KaTeX stylesheet, script and
//     auto-render extension into `<head>` (creating `<head>` when the body
//     fragment has none), configured for exactly those three delimiter pairs;
//   * emits `DiscoveredAssetRef`s for the three vendored files so the copy step
//     places them under `<archive-root>/vendor/katex/`.
//
// The `<link>`/`<script>` hrefs are relative to the HTML file, so their `../`
// prefix depends on how deep the file sits under the archive root — hence
// `depthFromArchiveRoot`. A syllabus at `<root>/BIOL101/syllabus.html` has
// depth 1 → `../vendor/…`; a page at `<root>/BIOL101/pages/x.html` has depth 2
// → `../../vendor/…`.
//
// Idempotent: a body that already carries `katex.min.css` is left alone.
// =============================================================================

// MARK: - MathAssetInjector

public struct MathAssetInjector: Sendable {

    /// Archive-root-relative directory holding the vendored KaTeX payload.
    /// Matches `Resources/vendor/VENDOR.md`.
    public static let vendorDir = "vendor/katex"

    public struct Result: Sendable {
        public var html: String
        public var assetRefs: [DiscoveredAssetRef]
        public var didInject: Bool
    }

    public init() {}

    // MARK: Inject

    public func inject(into html: String, depthFromArchiveRoot: Int) -> Result {
        // 1. Fold server-rendered equation images into delimited spans first —
        //    this both fixes the dead PNG links and guarantees detection.
        let (withoutImages, rewroteAnImage) = Self.rewriteEquationImages(in: html)

        // 2. Already wired?
        if withoutImages.range(of: "vendor/katex/katex.min.css") != nil
            || withoutImages.range(of: "katex.min.css") != nil {
            return Result(html: withoutImages, assetRefs: [], didInject: false)
        }

        // 3. Any math at all?
        guard rewroteAnImage || Self.containsDelimitedMath(withoutImages) || Self.containsMathMarkup(withoutImages) else {
            return Result(html: withoutImages, assetRefs: [], didInject: false)
        }

        let prefix = depthFromArchiveRoot > 0
            ? String(repeating: "../", count: depthFromArchiveRoot)
            : ""
        let head = Self.headBlock(vendorPrefix: prefix)
        let injected = Self.insertIntoHead(withoutImages, block: head)

        let dir = Self.vendorDir
        let refs = [
            DiscoveredAssetRef(kind: .stylesheet,
                               originalURL: "\(dir)/katex.min.css",
                               canvasFileID: nil,
                               plannedRelativePath: "\(dir)/katex.min.css"),
            DiscoveredAssetRef(kind: .script,
                               originalURL: "\(dir)/katex.min.js",
                               canvasFileID: nil,
                               plannedRelativePath: "\(dir)/katex.min.js"),
            DiscoveredAssetRef(kind: .script,
                               originalURL: "\(dir)/contrib/auto-render.min.js",
                               canvasFileID: nil,
                               plannedRelativePath: "\(dir)/contrib/auto-render.min.js")
        ]
        return Result(html: injected, assetRefs: refs, didInject: true)
    }

    // MARK: - Detection

    static func containsMathMarkup(_ html: String) -> Bool {
        let needles = ["class=\"math_equation\"", "class='math_equation'",
                       "equation_image", "data-equation-content", "MathJax", "math-tex"]
        return needles.contains { html.range(of: $0) != nil }
    }

    /// Cheap scan for `\( … \)`, `\[ … \]`, `$$ … $$` outside `<script>` /
    /// `<style>` / `<code>` / `<pre>`.
    static func containsDelimitedMath(_ html: String) -> Bool {
        let stripped = stripOpaqueRegions(html)
        if let r = stripped.range(of: #"\\\((?:.|\n)*?\\\)"#, options: .regularExpression) { _ = r; return true }
        if stripped.range(of: #"\\\[(?:.|\n)*?\\\]"#, options: .regularExpression) != nil { return true }
        if stripped.range(of: #"\$\$(?:.|\n)+?\$\$"#, options: .regularExpression) != nil { return true }
        return false
    }

    private static func stripOpaqueRegions(_ html: String) -> String {
        var s = html
        for tag in ["script", "style", "code", "pre"] {
            s = s.replacingOccurrences(
                of: "<\(tag)\\b[^>]*>(?:.|\\n)*?</\(tag)\\s*>",
                with: " ",
                options: [.regularExpression, .caseInsensitive])
        }
        return s
    }

    // MARK: - equation_image rewrite

    /// Replace `<img … class="…equation_image…" …>` with
    /// `<span class="math-tex">\( LATEX \)</span>`.
    static func rewriteEquationImages(in html: String) -> (String, Bool) {
        guard html.range(of: "equation_image") != nil else { return (html, false) }

        let pattern = "<img\\b[^>]*\\bclass\\s*=\\s*(\"[^\"]*equation_image[^\"]*\"|'[^']*equation_image[^']*')[^>]*>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return (html, false)
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (html, false) }

        var result = ""
        var last = 0
        var changed = false
        for m in matches {
            let tagStr = ns.substring(with: m.range)
            result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            last = m.range.location + m.range.length

            let latex = latexFromEquationImage(tagStr)
            if let latex, !latex.isEmpty {
                result += "<span class=\"math-tex\">\\(" + HTMLParsing.encodeText(latex) + "\\)</span>"
                changed = true
            } else {
                result += tagStr   // nothing usable — leave the original img
            }
        }
        result += ns.substring(with: NSRange(location: last, length: ns.length - last))
        return (result, changed)
    }

    /// Pull the LaTeX out of an `equation_image` tag: prefer
    /// `data-equation-content`, then `title`, then `alt` with a leading
    /// `LaTeX:` stripped.
    static func latexFromEquationImage(_ tag: String) -> String? {
        if let v = attributeValue("data-equation-content", in: tag) { return HTMLParsing.decodeEntities(v) }
        if let v = attributeValue("title", in: tag) { return HTMLParsing.decodeEntities(v) }
        if let v = attributeValue("alt", in: tag) {
            var d = HTMLParsing.decodeEntities(v)
            for p in ["LaTeX:", "latex:"] where d.hasPrefix(p) { d = String(d.dropFirst(p.count)) }
            return d.trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func attributeValue(_ name: String, in tag: String) -> String? {
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*(\"([^\"]*)\"|'([^']*)')"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = tag as NSString
        guard let m = re.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) else { return nil }
        for g in [2, 3] where m.range(at: g).location != NSNotFound {
            return ns.substring(with: m.range(at: g))
        }
        return nil
    }

    // MARK: - <head> assembly

    static func headBlock(vendorPrefix: String) -> String {
        let base = "\(vendorPrefix)\(vendorDir)"
        return """
        <link rel="stylesheet" href="\(base)/katex.min.css">
        <script defer src="\(base)/katex.min.js"></script>
        <script defer src="\(base)/contrib/auto-render.min.js"></script>
        <script>
        document.addEventListener("DOMContentLoaded", function () {
          if (typeof renderMathInElement !== "function") { return; }
          renderMathInElement(document.body, {
            delimiters: [
              { left: "$$", right: "$$", display: true },
              { left: "\\\\[", right: "\\\\]", display: true },
              { left: "\\\\(", right: "\\\\)", display: false }
            ],
            ignoredTags: ["script", "noscript", "style", "textarea", "pre", "code"],
            throwOnError: false
          });
        });
        </script>
        """
    }

    /// Splice `block` into `<head>`, creating one if the fragment has none.
    static func insertIntoHead(_ html: String, block: String) -> String {
        if let r = html.range(of: "</head>", options: .caseInsensitive) {
            return html.replacingCharacters(in: r.lowerBound..<r.lowerBound, with: block + "\n")
        }
        if let openHead = html.range(of: "<head", options: .caseInsensitive),
           let gt = html[openHead.lowerBound...].firstIndex(of: ">") {
            let after = html.index(after: gt)
            return html.replacingCharacters(in: after..<after, with: "\n" + block + "\n")
        }
        if let html5 = html.range(of: "<html", options: .caseInsensitive),
           let gt = html[html5.lowerBound...].firstIndex(of: ">") {
            let after = html.index(after: gt)
            return html.replacingCharacters(in: after..<after, with: "\n<head>\n" + block + "\n</head>\n")
        }
        if let body = html.range(of: "<body", options: .caseInsensitive) {
            return html.replacingCharacters(in: body.lowerBound..<body.lowerBound,
                                            with: "<head>\n" + block + "\n</head>\n")
        }
        return "<head>\n" + block + "\n</head>\n" + html
    }
}
