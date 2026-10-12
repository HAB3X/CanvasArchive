// =============================================================================
// Export/StaticSiteExporter.swift
//
// Renders the archive into a self-contained static website that opens straight
// from `file://` — no server, no build step, no external fonts or CDNs.
//
// WHAT IT WRITES (paths are ArchiveLayout's scheme)
// ------------------------------------------------
//   <root>/index.html                     course grid, links into each course
//   <root>/assets/style.css               zero-dependency stylesheet, dark-mode
//   <root>/assets/nav.js                  progressive-enhancement only
//   <root>/courses/<dir>/course.html      sidebar nav + module list
//   <root>/courses/<dir>/syllabus.html    section landing pages (one per section
//   <root>/courses/<dir>/announcements.html   that has content; they link on to
//   <root>/courses/<dir>/discussions.html     the already-localized per-item HTML
//   <root>/courses/<dir>/assignments.html     under <dir>/<section>/…)
//   <root>/courses/<dir>/pages.html
//   <root>/courses/<dir>/files.html        hierarchical file tree
//
// INPUT: an ``ArchiveSnapshot`` — plain `Sendable` structs, no SwiftData types
// cross the boundary. The caller builds it on the model actor and hands it over.
//
// LINKS: every in-page link is written as `<n × "../"> + <archive-relative
// path>`, so it resolves identically whether the folder is opened locally, from
// a share, or served. Every interpolated string is HTML-escaped.
//
// Templating is plain Swift string interpolation. No engine.
// =============================================================================

import Foundation

// MARK: - Snapshot DTOs

/// Immutable, `Sendable` snapshot of everything the exporter needs. Built from
/// the SwiftData graph by the caller; no `@Model` type appears here.
public struct ArchiveSnapshot: Sendable {
    public var title: String
    public var canvasBaseURL: String
    public var generatedAt: Date
    public var courses: [CourseSummary]

    public init(title: String, canvasBaseURL: String, generatedAt: Date = .now, courses: [CourseSummary]) {
        self.title = title
        self.canvasBaseURL = canvasBaseURL
        self.generatedAt = generatedAt
        self.courses = courses
    }
}

public struct CourseSummary: Sendable, Identifiable {
    public var id: Int { canvasID }
    public var canvasID: Int
    public var name: String
    public var courseCode: String
    public var term: String?
    /// Archive-relative path of the course directory, e.g. `courses/ABC101-42`.
    public var directoryRelativePath: String
    /// Archive-relative path to the localized syllabus HTML, if any.
    public var syllabusRelativePath: String?
    public var modules: [ModuleSummary]
    public var pages: [PageSummary]
    public var assignments: [AssignmentSummary]
    public var announcements: [AnnouncementSummary]
    public var discussions: [DiscussionSummary]
    /// Root nodes of the course's file tree (folders contain `children`).
    public var fileTree: [FileNodeSummary]

    public init(
        canvasID: Int, name: String, courseCode: String, term: String? = nil,
        directoryRelativePath: String, syllabusRelativePath: String? = nil,
        modules: [ModuleSummary] = [], pages: [PageSummary] = [],
        assignments: [AssignmentSummary] = [], announcements: [AnnouncementSummary] = [],
        discussions: [DiscussionSummary] = [], fileTree: [FileNodeSummary] = []
    ) {
        self.canvasID = canvasID
        self.name = name
        self.courseCode = courseCode
        self.term = term
        self.directoryRelativePath = directoryRelativePath
        self.syllabusRelativePath = syllabusRelativePath
        self.modules = modules
        self.pages = pages
        self.assignments = assignments
        self.announcements = announcements
        self.discussions = discussions
        self.fileTree = fileTree
    }
}

public struct ModuleSummary: Sendable, Identifiable {
    public var id: Int
    public var name: String
    public var position: Int
    public var published: Bool
    public var locked: Bool
    public var unlockAt: Date?
    /// Canvas `completed` state: `"locked" | "unlocked" | "started" | "completed"`.
    public var completionState: String?
    public var items: [ModuleItemSummary]

    public init(
        id: Int, name: String, position: Int, published: Bool = true,
        locked: Bool = false, unlockAt: Date? = nil, completionState: String? = nil,
        items: [ModuleItemSummary] = []
    ) {
        self.id = id; self.name = name; self.position = position
        self.published = published; self.locked = locked; self.unlockAt = unlockAt
        self.completionState = completionState; self.items = items
    }
}

public struct ModuleItemSummary: Sendable, Identifiable {
    public var id: Int
    public var title: String
    /// `ModuleItem.Kind` raw value: `"Page" | "Assignment" | "File" | ...`.
    public var kind: String
    public var indent: Int
    public var completed: Bool
    public var locked: Bool
    /// Archive-relative path to the localized HTML/asset, if it was captured.
    public var relativePath: String?
    /// Absolute external URL for `ExternalUrl` / `ExternalTool` items.
    public var externalURL: String?

    public init(
        id: Int, title: String, kind: String, indent: Int = 0,
        completed: Bool = false, locked: Bool = false,
        relativePath: String? = nil, externalURL: String? = nil
    ) {
        self.id = id; self.title = title; self.kind = kind; self.indent = indent
        self.completed = completed; self.locked = locked
        self.relativePath = relativePath; self.externalURL = externalURL
    }
}

public struct PageSummary: Sendable, Identifiable {
    public var id: String { slug }
    public var slug: String
    public var title: String
    public var isFrontPage: Bool
    public var relativePath: String?

    public init(slug: String, title: String, isFrontPage: Bool = false, relativePath: String? = nil) {
        self.slug = slug; self.title = title
        self.isFrontPage = isFrontPage; self.relativePath = relativePath
    }
}

public struct AssignmentSummary: Sendable, Identifiable {
    public var id: Int
    public var name: String
    public var dueAt: Date?
    public var pointsPossible: Double?
    public var relativePath: String?

    public init(id: Int, name: String, dueAt: Date? = nil, pointsPossible: Double? = nil, relativePath: String? = nil) {
        self.id = id; self.name = name; self.dueAt = dueAt
        self.pointsPossible = pointsPossible; self.relativePath = relativePath
    }
}

public struct AnnouncementSummary: Sendable, Identifiable {
    public var id: Int
    public var title: String
    public var postedAt: Date?
    public var relativePath: String?

    public init(id: Int, title: String, postedAt: Date? = nil, relativePath: String? = nil) {
        self.id = id; self.title = title; self.postedAt = postedAt; self.relativePath = relativePath
    }
}

public struct DiscussionSummary: Sendable, Identifiable {
    public var id: Int
    public var title: String
    public var postedAt: Date?
    public var locked: Bool
    public var relativePath: String?

    public init(id: Int, title: String, postedAt: Date? = nil, locked: Bool = false, relativePath: String? = nil) {
        self.id = id; self.title = title; self.postedAt = postedAt
        self.locked = locked; self.relativePath = relativePath
    }
}

public struct FileNodeSummary: Sendable, Identifiable {
    public var id: Int
    public var isFolder: Bool
    public var name: String
    /// Archive-relative path to the bytes on disk (files only; nil if not downloaded).
    public var relativePath: String?
    public var sizeBytes: Int64
    public var locked: Bool
    public var children: [FileNodeSummary]

    public init(
        id: Int, isFolder: Bool, name: String, relativePath: String? = nil,
        sizeBytes: Int64 = 0, locked: Bool = false, children: [FileNodeSummary] = []
    ) {
        self.id = id; self.isFolder = isFolder; self.name = name
        self.relativePath = relativePath; self.sizeBytes = sizeBytes
        self.locked = locked; self.children = children
    }
}

// MARK: - Exporter

/// Writes an ``ArchiveSnapshot`` out as a static website. `Sendable`, stateless.
public struct StaticSiteExporter: Sendable {

    /// Guards against a cyclic file-tree snapshot.
    private let maxFileTreeDepth = 64

    public init() {}

    // MARK: Entry point

    /// Generate the whole site under `layout.root`.
    ///
    /// - Parameters:
    ///   - snapshot: The model snapshot to render.
    ///   - layout: The archive layout, used only through ``ArchiveLayoutProviding``.
    /// - Throws: Any `FileManager` / write error.
    public func export(_ snapshot: ArchiveSnapshot, using layout: any ArchiveLayoutProviding) throws {
        let fileManager = FileManager.default

        // Shared assets.
        let assetsDir = layout.root.appendingPathComponent("assets", isDirectory: true)
        try fileManager.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try write(Self.styleCSS, to: assetsDir.appendingPathComponent("style.css"))
        try write(Self.navJS, to: assetsDir.appendingPathComponent("nav.js"))

        // Entry page.
        try write(renderIndex(snapshot), to: layout.root.appendingPathComponent("index.html"))

        // Per-course pages.
        for course in snapshot.courses {
            try exportCourse(course, snapshot: snapshot, layout: layout, fileManager: fileManager)
        }
    }

    // MARK: Index

    private func renderIndex(_ snapshot: ArchiveSnapshot) -> String {
        let cards = snapshot.courses
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { course -> String in
                let href = url("\(course.directoryRelativePath)/course.html")
                let term = course.term.map { "<p class=\"muted\">\(esc($0))</p>" } ?? ""
                let counts = "\(course.modules.count) modules · \(course.pages.count) pages · \(course.assignments.count) assignments"
                return """
                <a class="card" href="\(href)">
                  <h2>\(esc(course.name))</h2>
                  <p class="code">\(esc(course.courseCode))</p>
                  \(term)
                  <p class="muted small">\(esc(counts))</p>
                </a>
                """
            }
            .joined(separator: "\n")

        let body = """
        <main class="content home">
          <header class="page-head">
            <h1>\(esc(snapshot.title))</h1>
            <p class="muted">\(esc(snapshot.canvasBaseURL))</p>
          </header>
          <section class="grid">
            \(cards.isEmpty ? "<p class=\"muted\">No courses in this archive.</p>" : cards)
          </section>
        </main>
        """
        return document(title: snapshot.title, depth: 0, body: body, generatedAt: snapshot.generatedAt)
    }

    // MARK: Course

    private func exportCourse(
        _ course: CourseSummary,
        snapshot: ArchiveSnapshot,
        layout: any ArchiveLayoutProviding,
        fileManager: FileManager
    ) throws {
        let courseDir = layout.root.appendingPathComponent(course.directoryRelativePath, isDirectory: true)
        try fileManager.createDirectory(at: courseDir, withIntermediateDirectories: true)

        // course.html and all section landing pages live directly in courseDir,
        // whose depth (segments in `directoryRelativePath`) sets the `../` prefix.
        let depth = max(0, course.directoryRelativePath.split(separator: "/").count)

        let hasSyllabus = course.syllabusRelativePath != nil
        let nav = sidebar(for: course, depth: depth, active: "modules", hasSyllabus: hasSyllabus)

        // course.html — module list.
        try write(
            document(
                title: course.name,
                depth: depth,
                body: """
                <div class="layout">
                  \(nav)
                  <main class="content">
                    \(courseHeader(course))
                    <h2 id="modules">Modules</h2>
                    \(renderModules(course.modules, depth: depth))
                  </main>
                </div>
                """,
                generatedAt: snapshot.generatedAt
            ),
            to: courseDir.appendingPathComponent("course.html")
        )

        // Syllabus landing page (only if there is localized syllabus HTML).
        if let syllabusPath = course.syllabusRelativePath {
            let link = rel(depth) + url(syllabusPath)
            try write(
                sectionPage(
                    course: course, snapshot: snapshot, depth: depth, active: "syllabus",
                    hasSyllabus: true, heading: "Syllabus",
                    listHTML: "<p><a class=\"open\" href=\"\(link)\">Open the syllabus</a></p>"
                ),
                to: courseDir.appendingPathComponent("syllabus.html")
            )
        }

        // Announcements.
        try write(
            sectionPage(
                course: course, snapshot: snapshot, depth: depth, active: "announcements",
                hasSyllabus: hasSyllabus, heading: "Announcements",
                listHTML: linkList(course.announcements.map {
                    ListRow(title: $0.title, subtitle: dateText($0.postedAt), relativePath: $0.relativePath)
                }, depth: depth, emptyLabel: "No announcements.")
            ),
            to: courseDir.appendingPathComponent("announcements.html")
        )

        // Discussions.
        try write(
            sectionPage(
                course: course, snapshot: snapshot, depth: depth, active: "discussions",
                hasSyllabus: hasSyllabus, heading: "Discussions",
                listHTML: linkList(course.discussions.map {
                    ListRow(
                        title: $0.title,
                        subtitle: [$0.locked ? "Locked" : nil, dateText($0.postedAt)].compactMap { $0 }.joined(separator: " · "),
                        relativePath: $0.relativePath
                    )
                }, depth: depth, emptyLabel: "No discussions.")
            ),
            to: courseDir.appendingPathComponent("discussions.html")
        )

        // Assignments.
        try write(
            sectionPage(
                course: course, snapshot: snapshot, depth: depth, active: "assignments",
                hasSyllabus: hasSyllabus, heading: "Assignments",
                listHTML: linkList(course.assignments.map {
                    ListRow(
                        title: $0.name,
                        subtitle: [
                            $0.dueAt.map { "Due \(dateText($0))" },
                            $0.pointsPossible.map { "\(trimNumber($0)) pts" },
                        ].compactMap { $0 }.joined(separator: " · "),
                        relativePath: $0.relativePath
                    )
                }, depth: depth, emptyLabel: "No assignments.")
            ),
            to: courseDir.appendingPathComponent("assignments.html")
        )

        // Pages.
        try write(
            sectionPage(
                course: course, snapshot: snapshot, depth: depth, active: "pages",
                hasSyllabus: hasSyllabus, heading: "Pages",
                listHTML: linkList(
                    course.pages
                        .sorted { ($0.isFrontPage ? 0 : 1, $0.title.lowercased()) < ($1.isFrontPage ? 0 : 1, $1.title.lowercased()) }
                        .map {
                            ListRow(
                                title: $0.title + ($0.isFrontPage ? "  (front page)" : ""),
                                subtitle: "",
                                relativePath: $0.relativePath
                            )
                        },
                    depth: depth, emptyLabel: "No pages."
                )
            ),
            to: courseDir.appendingPathComponent("pages.html")
        )

        // Files tree.
        try write(
            sectionPage(
                course: course, snapshot: snapshot, depth: depth, active: "files",
                hasSyllabus: hasSyllabus, heading: "Files",
                listHTML: renderFileTree(course.fileTree, depth: depth)
            ),
            to: courseDir.appendingPathComponent("files.html")
        )
    }

    // MARK: Course pieces

    private func courseHeader(_ course: CourseSummary) -> String {
        let term = course.term.map { " · \(esc($0))" } ?? ""
        return """
        <header class="page-head">
          <h1>\(esc(course.name))</h1>
          <p class="muted">\(esc(course.courseCode))\(term)</p>
        </header>
        """
    }

    private func sidebar(for course: CourseSummary, depth: Int, active: String, hasSyllabus: Bool) -> String {
        var links: [(key: String, label: String, file: String, enabled: Bool)] = [
            ("modules", "Modules", "course.html", true),
            ("syllabus", "Syllabus", "syllabus.html", hasSyllabus),
            ("announcements", "Announcements", "announcements.html", true),
            ("discussions", "Discussions", "discussions.html", true),
            ("assignments", "Assignments", "assignments.html", true),
            ("pages", "Pages", "pages.html", true),
            ("files", "Files", "files.html", true),
        ]
        if !hasSyllabus { links.removeAll { $0.key == "syllabus" } }

        let items = links.map { link -> String in
            let current = link.key == active ? " aria-current=\"page\"" : ""
            return "<li><a href=\"\(esc(link.file))\"\(current)>\(esc(link.label))</a></li>"
        }.joined(separator: "\n")

        let home = rel(depth) + "index.html"
        return """
        <nav class="sidebar" aria-label="Course sections">
          <a class="home-link" href="\(esc(home))">← All courses</a>
          <p class="sidebar-title">\(esc(course.courseCode))</p>
          <button class="menu-toggle" type="button" aria-expanded="false">Sections</button>
          <ul>
        \(items)
          </ul>
        </nav>
        """
    }

    private func sectionPage(
        course: CourseSummary, snapshot: ArchiveSnapshot, depth: Int,
        active: String, hasSyllabus: Bool, heading: String, listHTML: String
    ) -> String {
        document(
            title: "\(heading) · \(course.name)",
            depth: depth,
            body: """
            <div class="layout">
              \(sidebar(for: course, depth: depth, active: active, hasSyllabus: hasSyllabus))
              <main class="content">
                \(courseHeader(course))
                <h2>\(esc(heading))</h2>
                \(listHTML)
              </main>
            </div>
            """,
            generatedAt: snapshot.generatedAt
        )
    }

    // MARK: Modules

    private func renderModules(_ modules: [ModuleSummary], depth: Int) -> String {
        guard !modules.isEmpty else { return "<p class=\"muted\">No modules.</p>" }

        return modules
            .sorted { $0.position < $1.position }
            .map { module -> String in
                let badge = completionBadge(module.completionState)
                let lock = lockChip(locked: module.locked, unlockAt: module.unlockAt)
                let draft = module.published ? "" : "<span class=\"chip draft\">Unpublished</span>"
                let items = module.items
                    .sorted { $0.indent == $1.indent ? $0.id < $1.id : $0.indent < $1.indent }
                    .map { renderModuleItem($0, depth: depth) }
                    .joined(separator: "\n")
                return """
                <details class="module" open>
                  <summary>
                    <span class="module-name">\(esc(module.name))</span>
                    \(badge)\(lock)\(draft)
                  </summary>
                  <ul class="module-items">
                \(items.isEmpty ? "<li class=\"muted\">No items.</li>" : items)
                  </ul>
                </details>
                """
            }
            .joined(separator: "\n")
    }

    private func renderModuleItem(_ item: ModuleItemSummary, depth: Int) -> String {
        let indentStyle = item.indent > 0 ? " style=\"margin-left:\(min(item.indent, 6))rem\"" : ""

        if item.kind == "SubHeader" {
            return "<li class=\"item subheader\"\(indentStyle)>\(esc(item.title))</li>"
        }

        let mark = item.completed ? "<span class=\"check\" title=\"Completed\">✓</span> " : ""
        let lock = item.locked ? " <span class=\"chip locked\">Locked</span>" : ""
        let kindChip = "<span class=\"chip kind\">\(esc(kindLabel(item.kind)))</span>"

        let inner: String
        if let path = item.relativePath, !path.isEmpty {
            inner = "<a href=\"\(rel(depth))\(url(path))\">\(esc(item.title))</a>"
        } else if let ext = item.externalURL, let safe = Self.safeExternalURL(ext) {
            inner = "<a href=\"\(esc(safe))\" rel=\"noopener noreferrer\">\(esc(item.title))</a> <span class=\"chip ext\">external</span>"
        } else {
            inner = "<span class=\"unlinked\">\(esc(item.title))</span>"
        }

        return "<li class=\"item\"\(indentStyle)>\(mark)\(inner) \(kindChip)\(lock)</li>"
    }

    // MARK: Lists

    private struct ListRow {
        var title: String
        var subtitle: String
        var relativePath: String?
    }

    private func linkList(_ rows: [ListRow], depth: Int, emptyLabel: String) -> String {
        guard !rows.isEmpty else { return "<p class=\"muted\">\(esc(emptyLabel))</p>" }
        let items = rows.map { row -> String in
            let sub = row.subtitle.isEmpty ? "" : "<span class=\"row-sub muted\">\(esc(row.subtitle))</span>"
            if let path = row.relativePath, !path.isEmpty {
                return "<li><a href=\"\(rel(depth))\(url(path))\">\(esc(row.title))</a>\(sub)</li>"
            }
            return "<li><span class=\"unlinked\">\(esc(row.title))</span> <span class=\"chip\">not saved</span>\(sub)</li>"
        }.joined(separator: "\n")
        return "<ul class=\"rows\">\n\(items)\n</ul>"
    }

    // MARK: File tree

    private func renderFileTree(_ nodes: [FileNodeSummary], depth: Int) -> String {
        guard !nodes.isEmpty else { return "<p class=\"muted\">No files.</p>" }
        return "<ul class=\"tree\">\n\(renderFileNodes(nodes, depth: depth, level: 0))\n</ul>"
    }

    private func renderFileNodes(_ nodes: [FileNodeSummary], depth: Int, level: Int) -> String {
        guard level < maxFileTreeDepth else { return "<li class=\"muted\">…</li>" }
        return nodes
            .sorted { lhs, rhs in
                lhs.isFolder != rhs.isFolder
                    ? lhs.isFolder && !rhs.isFolder
                    : lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            .map { node -> String in
                if node.isFolder {
                    let children = renderFileNodes(node.children, depth: depth, level: level + 1)
                    return """
                    <li class="folder">
                      <details\(level == 0 ? " open" : "")>
                        <summary>\(esc(node.name))</summary>
                        <ul>
                    \(children.isEmpty ? "<li class=\"muted\">Empty</li>" : children)
                        </ul>
                      </details>
                    </li>
                    """
                }
                let size = node.sizeBytes > 0 ? " <span class=\"row-sub muted\">\(byteSize(node.sizeBytes))</span>" : ""
                let lock = node.locked ? " <span class=\"chip locked\">Locked</span>" : ""
                if let path = node.relativePath, !path.isEmpty {
                    return "<li class=\"file\"><a href=\"\(rel(depth))\(url(path))\">\(esc(node.name))</a>\(size)\(lock)</li>"
                }
                return "<li class=\"file\"><span class=\"unlinked\">\(esc(node.name))</span> <span class=\"chip\">not downloaded</span>\(size)\(lock)</li>"
            }
            .joined(separator: "\n")
    }

    // MARK: Chrome

    private func document(title: String, depth: Int, body: String, generatedAt: Date) -> String {
        let prefix = rel(depth)
        let stamp = generatedAt.formatted(date: .abbreviated, time: .shortened)
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="light dark">
        <title>\(esc(title))</title>
        <link rel="stylesheet" href="\(esc(prefix))assets/style.css">
        </head>
        <body>
        \(body)
        <footer class="site-foot">
          <span>Archived with CanvasArchive · generated \(esc(stamp))</span>
        </footer>
        <script src="\(esc(prefix))assets/nav.js" defer></script>
        </body>
        </html>
        """
    }

    // MARK: Small helpers

    /// `n × "../"` — prefix to turn an archive-relative path into a link from a
    /// page at `depth` directories below the root.
    private func rel(_ depth: Int) -> String { String(repeating: "../", count: max(0, depth)) }

    private func completionBadge(_ state: String?) -> String {
        switch state {
        case "completed": return "<span class=\"chip done\">Completed</span>"
        case "started":   return "<span class=\"chip progress\">In progress</span>"
        case "locked":    return "<span class=\"chip locked\">Locked</span>"
        default:          return ""
        }
    }

    private func lockChip(locked: Bool, unlockAt: Date?) -> String {
        let future = unlockAt.map { $0 > .now } ?? false
        guard locked || future else { return "" }
        if let unlockAt, future {
            return "<span class=\"chip locked\">Unlocks \(esc(dateText(unlockAt)))</span>"
        }
        return "<span class=\"chip locked\">Locked</span>"
    }

    private func kindLabel(_ raw: String) -> String {
        switch raw {
        case "Page": return "Page"
        case "Assignment": return "Assignment"
        case "Quiz": return "Quiz"
        case "File": return "File"
        case "Discussion": return "Discussion"
        case "ExternalUrl": return "Link"
        case "ExternalTool": return "Tool"
        default: return raw
        }
    }

    private func dateText(_ date: Date?) -> String {
        guard let date else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func trimNumber(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    private func byteSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// A filesystem path as an attribute-safe URL: '#', '%', '?' and spaces are
    /// percent-encoded so a name like "Lecture #3.pdf" links correctly.
    private func url(_ path: String) -> String {
        esc(path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
    }

    /// HTML-escape text for both element content and double-quoted attributes.
    private func esc(_ string: String) -> String {
        var out = ""
        out.reserveCapacity(string.count)
        for character in string {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(character)
            }
        }
        return out
    }

    private func write(_ contents: String, to url: URL) throws {
        try Data(contents.utf8).write(to: url, options: .atomic)
    }

    /// Allow only `http`, `https` and `mailto` external links through.
    static func safeExternalURL(_ raw: String) -> String? {
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
            return raw
        }
        return nil
    }

    // MARK: - Bundled assets

    /// Zero-dependency stylesheet. System font stack, dark mode via
    /// `prefers-color-scheme`, no external resources.
    static let styleCSS = #"""
    :root {
      color-scheme: light dark;
      --bg: #ffffff;
      --fg: #1c1c1e;
      --muted: #6b6b70;
      --border: #e2e2e6;
      --card: #f7f7f9;
      --accent: #0b62c4;
      --chip-bg: #eceef2;
      --chip-fg: #3a3a3e;
      --done-bg: #dcf3e4; --done-fg: #14683a;
      --progress-bg: #fdefcf; --progress-fg: #7a5200;
      --locked-bg: #eee; --locked-fg: #555;
      --draft-bg: #f3d9dc; --draft-fg: #8a2330;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #16161a;
        --fg: #ececf0;
        --muted: #9a9aa2;
        --border: #2e2e35;
        --card: #1e1e24;
        --accent: #6db0f5;
        --chip-bg: #2a2a31;
        --chip-fg: #d2d2da;
        --done-bg: #16351f; --done-fg: #7fdba0;
        --progress-bg: #3a2f12; --progress-fg: #f0cd82;
        --locked-bg: #2a2a31; --locked-fg: #b7b7bf;
        --draft-bg: #3a1c22; --draft-fg: #f0a5b0;
      }
    }
    * { box-sizing: border-box; }
    html { -webkit-text-size-adjust: 100%; }
    body {
      margin: 0;
      background: var(--bg);
      color: var(--fg);
      font: 16px/1.55 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
    }
    a { color: var(--accent); text-decoration: none; }
    a:hover { text-decoration: underline; }
    h1 { font-size: 1.6rem; margin: 0 0 .3rem; }
    h2 { font-size: 1.2rem; margin: 1.6rem 0 .6rem; }
    .muted { color: var(--muted); }
    .small { font-size: .85rem; }
    .page-head { margin-bottom: 1rem; border-bottom: 1px solid var(--border); padding-bottom: .8rem; }

    .content { max-width: 60rem; margin: 0 auto; padding: 1.5rem 1.25rem 3rem; }
    .home .grid {
      display: grid;
      grid-template-columns: repeat(auto-fill, minmax(15rem, 1fr));
      gap: 1rem;
    }
    .card {
      display: block;
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 1rem;
      color: inherit;
    }
    .card:hover { border-color: var(--accent); text-decoration: none; }
    .card h2 { margin: 0 0 .3rem; font-size: 1.05rem; }
    .card .code { color: var(--muted); font-size: .85rem; margin: 0 0 .5rem; }

    .layout { display: flex; align-items: flex-start; gap: 0; }
    .sidebar {
      flex: 0 0 15rem;
      position: sticky;
      top: 0;
      align-self: flex-start;
      max-height: 100vh;
      overflow-y: auto;
      padding: 1.5rem 1rem;
      border-right: 1px solid var(--border);
    }
    .sidebar .home-link { font-size: .85rem; }
    .sidebar-title { font-weight: 600; margin: .8rem 0 .4rem; }
    .sidebar ul { list-style: none; margin: 0; padding: 0; }
    .sidebar li { margin: .15rem 0; }
    .sidebar a {
      display: block;
      padding: .35rem .5rem;
      border-radius: 7px;
      color: var(--fg);
    }
    .sidebar a:hover { background: var(--chip-bg); text-decoration: none; }
    .sidebar a[aria-current="page"] { background: var(--accent); color: #fff; }
    .menu-toggle { display: none; }

    .module {
      border: 1px solid var(--border);
      border-radius: 10px;
      margin: .6rem 0;
      padding: .2rem .8rem;
      background: var(--card);
    }
    .module > summary {
      cursor: pointer;
      padding: .5rem 0;
      font-weight: 600;
      list-style: none;
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: .4rem;
    }
    .module > summary::-webkit-details-marker { display: none; }
    .module-name { margin-right: .3rem; }
    .module-items { list-style: none; margin: 0 0 .5rem; padding: 0; }
    .item { padding: .3rem 0; border-top: 1px solid var(--border); }
    .item.subheader {
      font-weight: 600;
      border-top: none;
      margin-top: .6rem;
      color: var(--muted);
      text-transform: uppercase;
      font-size: .8rem;
      letter-spacing: .03em;
    }
    .check { color: var(--done-fg); font-weight: 700; }
    .unlinked { color: var(--muted); }

    ul.rows, ul.tree { list-style: none; margin: 0; padding: 0; }
    ul.rows > li { padding: .45rem 0; border-bottom: 1px solid var(--border); }
    .row-sub { display: block; font-size: .82rem; }

    ul.tree ul { list-style: none; margin: 0; padding-left: 1.1rem; border-left: 1px solid var(--border); }
    ul.tree li { padding: .18rem 0; }
    ul.tree summary { cursor: pointer; font-weight: 600; }
    .file .unlinked { font-style: italic; }
    .open { font-weight: 600; }

    .chip {
      display: inline-block;
      font-size: .72rem;
      font-weight: 600;
      padding: .1rem .45rem;
      border-radius: 999px;
      background: var(--chip-bg);
      color: var(--chip-fg);
      vertical-align: middle;
    }
    .chip.done { background: var(--done-bg); color: var(--done-fg); }
    .chip.progress { background: var(--progress-bg); color: var(--progress-fg); }
    .chip.locked { background: var(--locked-bg); color: var(--locked-fg); }
    .chip.draft { background: var(--draft-bg); color: var(--draft-fg); }
    .chip.kind, .chip.ext { opacity: .85; }

    .site-foot {
      max-width: 60rem;
      margin: 0 auto;
      padding: 1rem 1.25rem 2rem;
      color: var(--muted);
      font-size: .8rem;
      border-top: 1px solid var(--border);
    }

    @media (max-width: 44rem) {
      .layout { display: block; }
      .sidebar {
        position: static;
        max-height: none;
        border-right: none;
        border-bottom: 1px solid var(--border);
        width: 100%;
      }
      .sidebar.collapsed ul { display: none; }
      .menu-toggle {
        display: inline-block;
        margin: .5rem 0 0;
        padding: .35rem .7rem;
        border: 1px solid var(--border);
        border-radius: 7px;
        background: var(--card);
        color: var(--fg);
        font: inherit;
      }
    }
    """#

    /// Progressive enhancement only: the site is fully usable with JS disabled.
    static let navJS = #"""
    (function () {
      "use strict";

      // Mobile section menu toggle.
      var toggle = document.querySelector(".sidebar .menu-toggle");
      var sidebar = document.querySelector(".sidebar");
      if (toggle && sidebar) {
        if (window.matchMedia("(max-width: 44rem)").matches) {
          sidebar.classList.add("collapsed");
        }
        toggle.addEventListener("click", function () {
          var collapsed = sidebar.classList.toggle("collapsed");
          toggle.setAttribute("aria-expanded", String(!collapsed));
        });
      }

      // "Expand / collapse all" for module and file-tree <details>.
      var groups = document.querySelectorAll(".module, ul.tree details");
      if (groups.length > 1) {
        var bar = document.querySelector(".content h2");
        if (bar) {
          var btn = document.createElement("button");
          btn.type = "button";
          btn.className = "menu-toggle";
          btn.style.display = "inline-block";
          btn.style.marginLeft = "0.75rem";
          btn.textContent = "Toggle all";
          bar.appendChild(btn);
          btn.addEventListener("click", function () {
            var anyOpen = Array.prototype.some.call(groups, function (d) { return d.open; });
            Array.prototype.forEach.call(groups, function (d) { d.open = !anyOpen; });
          });
        }
      }
    })();
    """#
}
