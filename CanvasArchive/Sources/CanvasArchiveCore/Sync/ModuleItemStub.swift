import Foundation

// =============================================================================
// ModuleItemStub.swift
//
// A link to a module item in a Canvas body (`/courses/9/modules/items/789`) is
// rewritten by `CanvasReferenceResolver` to `modules/items/789.html`. Nothing
// else writes that file, so without a stub every such link dangled. The stub is
// a tiny page that forwards to wherever the item was archived (page,
// assignment, discussion, file) or to its external URL.
// =============================================================================

enum ModuleItemStub {

    /// Course-relative path the resolver links to.
    static func relativePath(itemID: Int) -> String { "modules/items/\(itemID).html" }

    /// A module's own page (`modules/<id>.html`, where `/courses/:id/modules/:id`
    /// links resolve): its name and items, each linking to its item stub.
    static func moduleHTML(name: String, items: [(id: Int, title: String, indent: Int)]) -> String {
        let t = HTMLParsing.encodeText(name.isEmpty ? "Module" : name)
        let list = items.map { item in
            "<li style=\"margin-left:\(Double(item.indent) * 1.5)em\"><a href=\"items/\(item.id).html\">"
                + HTMLParsing.encodeText(item.title.isEmpty ? "Module item" : item.title) + "</a></li>"
        }.joined()
        return "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>\(t)</title></head>"
            + "<body><h1>\(t)</h1><ul>\(list)</ul></body></html>"
    }

    /// - Parameters:
    ///   - fileIndex: Canvas file id → real name/folder, so a File item points at
    ///     the same `files/<folder>/<name>` the file listing writes.
    ///   - localVideo: course-relative path of a saved Studio video this item
    ///     launches; the stub then plays it instead of linking out.
    ///   - captions: that video's saved caption tracks.
    static func html(kind: String, title: String, contentID: Int?, pageSlug: String?,
                     externalURL: String?, fileIndex: [Int: FileNameHint],
                     localVideo: String? = nil,
                     captions: [SavedCaption] = [],
                     audio: String? = nil,
                     planner: any PathPlanning = DefaultPathPlanner()) -> String {
        var target: String?
        switch kind {
        case "Page":
            if let slug = pageSlug, !slug.isEmpty { target = "../../" + planner.page(slug: slug) }
        case "Assignment":
            if let id = contentID { target = "../../" + planner.assignment(id: id, slug: nil) }
        case "Discussion":
            if let id = contentID { target = "../../" + planner.discussion(id: id, slug: nil) }
        case "Quiz":
            if let id = contentID { target = "../../" + planner.quiz(id: id) }
        case "File":
            if let id = contentID {
                let hint = fileIndex[id]
                target = "../../" + planner.file(id: id, displayName: hint?.displayName,
                                                 folderPath: hint?.folderPath)
            }
        default:
            break
        }

        let t = HTMLParsing.encodeText(title.isEmpty ? "Module item" : title)
        var head = ""
        let body: String
        if let localVideo {
            body = "<h1>\(t)</h1>" + Captions.videoElement(video: localVideo, captions: captions,
                                                          prefix: "../../", style: "max-width:100%", audio: audio)
        } else if let target {
            let encoded = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
            let href = HTMLParsing.encodeAttribute(encoded)
            head = "<meta http-equiv=\"refresh\" content=\"0; url=\(href)\">"
            body = "<p>Opening <a href=\"\(href)\">\(t)</a>…</p>"
        } else if let ext = externalURL?.trimmingCharacters(in: .whitespaces),
                  ext.lowercased().hasPrefix("http://") || ext.lowercased().hasPrefix("https://") {
            let href = HTMLParsing.encodeAttribute(ext)
            body = "<p><strong>\(t)</strong> is an external link and is not part of the offline "
                + "archive.</p><p><a href=\"\(href)\" rel=\"noopener noreferrer\">Open in browser "
                + "\u{2197}</a></p>"
        } else {
            body = "<p><strong>\(t)</strong> (\(HTMLParsing.encodeText(kind.isEmpty ? "item" : kind))) "
                + "was not saved in this archive.</p>"
        }
        return "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>\(t)</title>\(head)"
            + "</head><body>\(body)</body></html>"
    }
}
