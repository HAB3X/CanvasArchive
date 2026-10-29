import Foundation

// Pages the sync writes for Canvas content that has no store entity of its
// own: a course's calendar events, the student's groups in a course, and the
// archive-wide Inbox. Each is ordinary localized HTML the app shows in its
// page viewer, so the database schema doesn't change.

/// A group with what the student can see inside it.
struct GroupRaw: Sendable {
    var group: CanvasGroupDTO
    var files: [CanvasFileDTO]
    var pages: [(title: String, body: String)]
    var topics: [(title: String, message: String)]

    /// Course-relative folder (under `files/`) for this group's files.
    var filesFolder: String {
        "groups/" + PathSanitizer.component(group.name ?? "group-\(group.id.int)", maxLength: 60)
    }
}

enum CalendarPage {
    static func html(courseName: String, events: [CanvasCalendarEventDTO]) -> String {
        let sorted = events.sorted { ($0.startAt ?? .distantPast) < ($1.startAt ?? .distantPast) }
        var out = "<h1>Calendar — \(HTMLParsing.encodeText(courseName))</h1>\n"
        guard !sorted.isEmpty else { return out + "<p>This course has no calendar events.</p>\n" }
        for e in sorted {
            out += "<section class=\"canvas-archive-event\"><h2>\(HTMLParsing.encodeText(e.title ?? "Event"))</h2>\n"
            out += "<p><strong>\(HTMLParsing.encodeText(when(e)))</strong>"
            let place = [e.locationName, e.locationAddress].compactMap { $0?.isEmpty == false ? $0 : nil }
            if !place.isEmpty { out += "<br>\(HTMLParsing.encodeText(place.joined(separator: ", ")))" }
            out += "</p>\n"
            if let d = e.description, !d.isEmpty { out += d + "\n" }
            out += "</section>\n"
        }
        return out
    }

    static func when(_ e: CanvasCalendarEventDTO) -> String {
        guard let start = e.startAt else { return "Date not set" }
        if e.allDay == true { return start.formatted(date: .complete, time: .omitted) }
        let from = start.formatted(date: .complete, time: .shortened)
        guard let end = e.endAt, end > start else { return from }
        return "\(from) – \(end.formatted(date: Calendar.current.isDate(start, inSameDayAs: end) ? .omitted : .complete, time: .shortened))"
    }
}

enum GroupPage {
    /// Files are linked as `/files/:id/download`; the sync's file index gives
    /// each a real name under `files/groups/<group>/`, so the link resolver
    /// downloads them and points the links at the saved copies.
    static func html(_ g: GroupRaw) -> String {
        var out = "<h1>\(HTMLParsing.encodeText(g.group.name ?? "Group"))</h1>\n"
        out += "<h2>Files</h2>\n"
        if g.files.isEmpty {
            out += "<p>No files.</p>\n"
        } else {
            out += "<ul>" + g.files.map { f in
                "<li><a href=\"/files/\(f.id.int)/download\">\(HTMLParsing.encodeText(f.displayName ?? f.filename ?? "file"))</a></li>"
            }.joined() + "</ul>\n"
        }
        for p in g.pages {
            out += "<h2>\(HTMLParsing.encodeText(p.title))</h2>\n\(p.body)\n"
        }
        if !g.topics.isEmpty {
            out += "<h2>Discussions</h2>\n"
            for t in g.topics { out += "<h3>\(HTMLParsing.encodeText(t.title))</h3>\n\(t.message)\n" }
        }
        return out
    }
}

extension GroupPage {
    /// `groups/index.html`: the course's groups, each linking to its page.
    static func indexHTML(_ groups: [GroupRaw]) -> String {
        "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Groups</title></head><body><h1>Your groups</h1><ul>"
            + groups.map { g in
                "<li><a href=\"\(g.group.id.int).html\">\(HTMLParsing.encodeText(g.group.name ?? "Group"))</a>"
                    + " — \(g.files.count) file\(g.files.count == 1 ? "" : "s")</li>"
            }.joined() + "</ul></body></html>"
    }
}

enum InboxPage {
    /// - Parameter attachmentPath: where a message attachment was saved
    ///   (relative to the Inbox page), or nil if it couldn't be.
    static func html(_ conversations: [CanvasConversationDTO],
                     attachmentPath: (CanvasFileDTO) -> String?) -> String {
        var out = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Inbox</title></head><body>\n<h1>Inbox</h1>\n"
        if conversations.isEmpty { out += "<p>No conversations.</p>\n" }
        let sorted = conversations.sorted { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) }
        for c in sorted {
            let names = Dictionary((c.participants ?? []).map { ($0.id.int, $0.name ?? "Someone") }, uniquingKeysWith: { a, _ in a })
            out += "<section class=\"canvas-archive-conversation\"><h2>\(HTMLParsing.encodeText(c.subject?.isEmpty == false ? c.subject! : "(no subject)"))</h2>\n"
            if let ctx = c.contextName { out += "<p><em>\(HTMLParsing.encodeText(ctx))</em></p>\n" }
            for m in (c.messages ?? []).sorted(by: { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }) {
                let author = m.authorID.flatMap { names[$0.int] } ?? "Someone"
                let date = m.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? ""
                out += "<article><p><strong>\(HTMLParsing.encodeText(author))</strong> · \(HTMLParsing.encodeText(date))</p>\n"
                // Conversation bodies are plain text: keep their line breaks.
                out += "<p>" + HTMLParsing.encodeText(m.body ?? "").replacingOccurrences(of: "\n", with: "<br>") + "</p>\n"
                let files = (m.attachments ?? []).map { a -> String in
                    let name = HTMLParsing.encodeText(a.displayName ?? a.filename ?? "attachment")
                    guard let path = attachmentPath(a) else { return "<li>\(name) (not saved)</li>" }
                    return "<li><a href=\"\(HTMLParsing.encodeAttribute(path))\">\(name)</a></li>"
                }
                if !files.isEmpty { out += "<ul>" + files.joined() + "</ul>\n" }
                out += "</article>\n"
            }
            out += "</section>\n"
        }
        return out + "</body></html>"
    }
}
