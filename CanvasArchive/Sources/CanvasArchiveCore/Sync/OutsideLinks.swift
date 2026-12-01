//
//  OutsideLinks.swift
//  CanvasArchiveCore
//
//  A course's links to other websites, gathered into one page.
//

import Foundation

/// Every link in a course that leaves Canvas: module items pointing at other
/// sites, and links inside pages, assignments, announcements, discussions and
/// the syllabus, each with where it appears. Same page as the Windows/Linux
/// port's `links.html`.
public enum OutsideLinks {

    public struct Link: Equatable, Sendable {
        public var url: String
        public var label: String
        public var whereFound: [String]
    }

    /// `sources`: (where it appears, raw Canvas HTML). `moduleLinks`: (title, URL).
    public static func collect(sources: [(whereFound: String, html: String)],
                               moduleLinks: [(title: String, url: String)],
                               canvasHost: String) -> [Link] {
        var found: [String: Link] = [:]
        var order: [String] = []
        func add(_ url: String, label: String, whereFound: String) {
            guard url.hasPrefix("http://") || url.hasPrefix("https://"),
                  let host = URL(string: url)?.host()?.lowercased(), host != canvasHost.lowercased() else { return }
            if found[url] == nil { found[url] = Link(url: url, label: label, whereFound: []); order.append(url) }
            if !found[url]!.whereFound.contains(whereFound) { found[url]!.whereFound.append(whereFound) }
        }
        for m in moduleLinks { add(m.url, label: m.title, whereFound: "Modules") }
        for source in sources {
            for tag in HTMLParsing.scanTags(in: source.html) where tag.name == "a" {
                if let href = tag.attr("href") {
                    add(HTMLParsing.decodeEntities(href), label: "", whereFound: source.whereFound)
                }
            }
        }
        return order.compactMap { found[$0] }
            .sorted { ($0.label.isEmpty ? $0.url : $0.label).localizedCaseInsensitiveCompare($1.label.isEmpty ? $1.url : $1.label) == .orderedAscending }
    }

    public static func html(courseName: String, links: [Link]) -> String {
        guard !links.isEmpty else {
            return "<h1>Outside links</h1><p>This course links to no outside websites.</p>"
        }
        let items = links.map { link -> String in
            let label = HTMLParsing.encodeText(link.label.isEmpty ? link.url : link.label)
            let detail = (link.label.isEmpty ? "" : HTMLParsing.encodeText(link.url) + " · ")
                + "on " + HTMLParsing.encodeText(link.whereFound.prefix(5).joined(separator: ", "))
            return "<li><a href=\"\(HTMLParsing.encodeAttribute(link.url))\" rel=\"noopener noreferrer\">\(label)</a>"
                + "<br><small>\(detail)</small></li>"
        }
        return "<h1>Outside links</h1><p>\(links.count) link(s) from \(HTMLParsing.encodeText(courseName)) to other websites. "
            + "They need the internet and may have changed since.</p><ul>\(items.joined())</ul>"
    }
}
