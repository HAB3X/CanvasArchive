//
//  MarkdownCopy.swift
//  CanvasArchiveCore
//
//  Canvas pages as plain Markdown text, for reading in any editor or notes app.
//

import Foundation

/// The same small converter as the Windows/Linux port's `markdown.py`:
/// headings, paragraphs, line breaks, bold and italics, links, images, lists,
/// quotes, code and simple tables. Anything else keeps its text; scripts,
/// styles and navigation are dropped.
public enum MarkdownCopy {

    static let skipped: Set<String> = ["script", "style", "head", "title", "noscript", "nav"]
    static let blocks: Set<String> = ["p", "div", "section", "article", "header", "footer",
                                      "figure", "figcaption", "details", "summary"]

    public static func fromHTML(_ html: String) -> String {
        var out = ""
        var skip = 0, pre = 0
        var lists: [(ordered: Bool, count: Int)] = []
        var links: [String] = []
        var row: [String]? = nil
        var cell: String? = nil
        var tableRows = 0

        func write(_ s: String) { if cell != nil { cell! += s } else { out += s } }
        func text(_ raw: Substring) {
            guard skip == 0 else { return }
            let decoded = HTMLParsing.decodeEntities(String(raw))
            write(pre > 0 ? decoded : decoded.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression))
        }

        var cursor = html.startIndex
        for tag in HTMLParsing.scanTags(in: html) {
            text(html[cursor..<tag.range.lowerBound])
            cursor = tag.range.upperBound
            let name = tag.name
            if skipped.contains(name) {
                if tag.isEndTag { skip = max(0, skip - 1) } else if !tag.isSelfClosing { skip += 1 }
                continue
            }
            guard skip == 0 else { continue }
            if !tag.isEndTag {
                switch name {
                case "h1", "h2", "h3", "h4", "h5", "h6":
                    write("\n\n" + String(repeating: "#", count: Int(name.dropFirst()) ?? 1) + " ")
                case _ where blocks.contains(name): write("\n\n")
                case "br": write("  \n")
                case "strong", "b": write("**")
                case "em", "i": write("*")
                case "a": links.append(tag.attr("href") ?? ""); write("[")
                case "img": write("![\(tag.attr("alt") ?? "")](\(tag.attr("src") ?? ""))")
                case "ul", "ol": lists.append((name == "ol", 0)); write("\n")
                case "li":
                    let depth = max(0, lists.count - 1)
                    if lists.isEmpty { lists.append((false, 0)) }
                    lists[lists.count - 1].count += 1
                    let item = lists[lists.count - 1]
                    write("\n" + String(repeating: "  ", count: depth) + (item.ordered ? "\(item.count). " : "- "))
                case "blockquote": write("\n\n> ")
                case "pre": pre += 1; write("\n\n```\n")
                case "code" where pre == 0: write("`")
                case "hr": write("\n\n---\n\n")
                case "table": write("\n\n"); tableRows = 0
                case "tr": row = []
                case "td", "th": cell = ""
                default: break
                }
            } else {
                switch name {
                case "h1", "h2", "h3", "h4", "h5", "h6", "blockquote": write("\n\n")
                case _ where blocks.contains(name): write("\n\n")
                case "strong", "b": write("**")
                case "em", "i": write("*")
                case "a":
                    let href = links.popLast() ?? ""
                    write(href.isEmpty ? "]" : "](\(href))")
                case "ul", "ol": _ = lists.popLast(); write("\n")
                case "pre": pre = max(0, pre - 1); write("\n```\n\n")
                case "code" where pre == 0: write("`")
                case "td", "th":
                    if let c = cell, row != nil {
                        row!.append(c.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                            .replacingOccurrences(of: "|", with: "\\|"))
                    }
                    cell = nil
                case "tr":
                    if let r = row {
                        out += "| " + r.joined(separator: " | ") + " |\n"
                        if tableRows == 0 { out += "|" + String(repeating: "---|", count: r.count) + "\n" }
                        tableRows += 1
                    }
                    row = nil
                case "table": write("\n\n")
                default: break
                }
            }
        }
        text(html[cursor...])
        let tidied = out.replacingOccurrences(of: "[ \\t]+\\n", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return tidied + "\n"
    }

    /// Every saved page in `courseDir`'s HTML sections, as
    /// `markdown/<section>/<name>.md`. Returns how many were written.
    @discardableResult
    public static func writeCopies(courseDir: URL, layout: any ArchiveLayoutProviding) -> Int {
        let fm = FileManager.default
        var written = 0
        let sections: [ArchiveHTMLSection] = [.syllabus, .pages, .assignments, .announcements, .discussions]
        for section in sections {
            let dir = layout.htmlDirectory(forCourseDir: courseDir, section: section)
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            let target = courseDir.appendingPathComponent("markdown/\(section.rawValue)", isDirectory: true)
            for html in files where html.pathExtension.lowercased() == "html" {
                guard let source = try? String(contentsOf: html, encoding: .utf8) else { continue }
                try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                let md = target.appendingPathComponent(html.deletingPathExtension().lastPathComponent + ".md")
                if (try? Data(fromHTML(source).utf8).write(to: md, options: .atomic)) != nil { written += 1 }
            }
        }
        return written
    }
}
