import Foundation

// =============================================================================
// CanvasReferenceResolver.swift
//
// Turns a link/asset reference *as written in a Canvas body* into a planned
// archive path plus, when it names a file, its numeric Canvas file id.
//
// Canvas emits references in a dozen shapes, and an instructor pastes a few
// more by hand:
//
//   /files/123/download?verifier=abc          bare course-file link
//   /courses/9/files/123/preview?wrap=1        course-scoped file link
//   /courses/9/pages/week-1-notes              wiki page
//   /courses/9/assignments/456                 assignment
//   /courses/9/modules/items/789               module item (kind unknown here)
//   /courses/9/discussion_topics/33            discussion
//   /courses/9/announcements/34                announcement (a discussion topic
//                                              with is_announcement = true)
//   https://school.instructure.com/files/123   absolute, on the Canvas host
//   $CANVAS_OBJECT_REFERENCE$/media_attachments_iframe/5
//   $WIKI_REFERENCE$/pages/week-1-notes
//   $CANVAS_COURSE_REFERENCE$/modules/items/789
//   $IMS-CC-FILEBASE$/Unit%201/reading.pdf     Common-Cartridge export token
//
// The `$…$` tokens are Canvas "portable" placeholders: they survive course
// copy/export because they carry no course id. `$CANVAS_OBJECT_REFERENCE$` is
// the generic one and can wrap almost anything; the others are typed.
//
// ------------------------------------------------------------------------------
// PATH SCHEME  (course-directory-relative, POSIX, deterministic)
// ------------------------------------------------------------------------------
// Every path this resolver plans is relative to the *course* archive directory
// (`ArchiveLayoutProviding.courseDirectory(...)`). Other subsystems can predict
// these without consulting the resolver:
//
//   files/<sanitized folder path>/<sanitized name>   when the file's name and
//                                                    Canvas folder are known
//   files/by-id/<fileID>                             when only the id is known
//                                                    (link discovered in a body
//                                                    before the file listing)
//   files/<sanitized CC path>                        $IMS-CC-FILEBASE$ payload
//   pages/<slug>.html
//   assignments/<id>[-<slug>].html
//   announcements/<id>[-<slug>].html
//   discussions/<id>[-<slug>].html
//   modules/items/<id>.html                          redirect stub
//
// `by-id` entries are deliberately extension-less: the download step writes the
// bytes there and the rewritten link points there, so the archive is internally
// consistent even before a later reconciliation pass renames the file to its
// real display name. Determinism holds either way.
//
// The math vendor assets (`vendor/katex/…`) are the one exception — they are
// archive-root relative and shared across courses. See `MathAssetInjector`.
// ------------------------------------------------------------------------------
//
// This type is pure and `Sendable`: give it a host, a base course id and a
// `PathPlanning`, and it answers questions.
// =============================================================================

// MARK: - PathPlanning

/// Produces course-relative archive paths for the resolvable Canvas object
/// kinds. Injected so the path scheme is testable and swappable.
public protocol PathPlanning: Sendable {
    func file(id: Int, displayName: String?, folderPath: String?) -> String
    func file(commonCartridgePath: String) -> String
    func page(slug: String) -> String
    func assignment(id: Int, slug: String?) -> String
    func announcement(id: Int, slug: String?) -> String
    func discussion(id: Int, slug: String?) -> String
    func moduleItem(id: Int) -> String
    func module(id: Int) -> String
    func quiz(id: Int) -> String
    /// Course-relative path for an asset fetched from a non-Canvas host
    /// (S3 / CloudFront / inst-fs). Deterministic per URL so repeated bodies
    /// dedupe to the same file.
    func remoteAsset(url: String) -> String
}

public extension PathPlanning {
    /// `assets/<url-hash>[.ext]` — hash keeps it collision-free and stable;
    /// the extension (when the URL path carries a usable one) lets the viewer
    /// route the file. A missing extension is filled in post-download from the
    /// response `Content-Type`.
    func remoteAsset(url: String) -> String {
        let hash = ContentHasher.signature(url).prefix(20)
        let ext = URL(string: url)?.pathExtension.lowercased() ?? ""
        let safe = (!ext.isEmpty && ext.count <= 5 && ext.allSatisfy { $0.isLetter || $0.isNumber })
            ? ".\(ext)" : ""
        return "assets/\(hash)\(safe)"
    }
}

// MARK: - DefaultPathPlanner

/// The scheme documented in the file header. Stateless.
public struct DefaultPathPlanner: PathPlanning {
    public init() {}

    public func file(id: Int, displayName: String?, folderPath: String?) -> String {
        guard let name = displayName, !name.isEmpty else { return "files/by-id/\(id)" }
        let folder = Self.sanitizedFolder(folderPath)
        let leaf = PathSanitizer.component(name)
        return folder.isEmpty ? "files/\(leaf)" : "files/\(folder)/\(leaf)"
    }

    public func file(commonCartridgePath: String) -> String {
        let decoded = commonCartridgePath.removingPercentEncoding ?? commonCartridgePath
        let parts = decoded.split(separator: "/").map { PathSanitizer.component(String($0)) }
        return "files/" + parts.joined(separator: "/")
    }

    public func page(slug: String) -> String {
        let decoded = slug.removingPercentEncoding ?? slug
        return "pages/\(PathSanitizer.component(decoded)).html"
    }

    public func assignment(id: Int, slug: String?) -> String { doc("assignments", id, slug) }
    public func announcement(id: Int, slug: String?) -> String { doc("announcements", id, slug) }
    public func discussion(id: Int, slug: String?) -> String { doc("discussions", id, slug) }
    public func quiz(id: Int) -> String { doc("quizzes", id, nil) }

    public func moduleItem(id: Int) -> String { "modules/items/\(id).html" }
    public func module(id: Int) -> String { "modules/\(id).html" }

    private func doc(_ dir: String, _ id: Int, _ slug: String?) -> String {
        if let s = slug, !s.isEmpty {
            let decoded = s.removingPercentEncoding ?? s
            return "\(dir)/\(id)-\(PathSanitizer.component(decoded)).html"
        }
        return "\(dir)/\(id).html"
    }

    /// Canvas folder `full_name` is `"course files/Unit 1/Readings"`; drop the
    /// leading `course files` segment and sanitize each remaining component.
    static func sanitizedFolder(_ full: String?) -> String {
        guard var f = full else { return "" }
        f = f.replacingOccurrences(of: "\\", with: "/")
        var comps = f.split(separator: "/").map(String.init)
        if let first = comps.first, first.lowercased() == "course files" { comps.removeFirst() }
        return comps.map { PathSanitizer.component($0) }.joined(separator: "/")
    }
}

// MARK: - PathSanitizer

/// Filesystem-safe path *component* sanitizer.
///
/// Mirrors the Python reference (`_sanitize_filename`): NFC-normalize, strip
/// Unicode direction/zero-width trickery, percent-decode, remove the Windows
/// reserved punctuation and control range, trim leading `_ ` and trailing
/// `. _`, dodge the DOS device names, and cap length while keeping the
/// extension. Cross-platform on purpose — an archive is a portable folder that
/// may be opened on Windows.
public enum PathSanitizer: Sendable {

    private static let dangerousScalars: Set<Unicode.Scalar> = [
        "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",   // bidi
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{200E}", "\u{200F}",   // zero-width
        "\u{FEFF}"                                                     // BOM
    ]

    private static let reservedBaseNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
    ]

    public static func component(_ raw: String, maxLength: Int = 120) -> String {
        guard !raw.isEmpty else { return "untitled" }

        var s = raw.precomposedStringWithCanonicalMapping   // NFC
        s.unicodeScalars.removeAll { dangerousScalars.contains($0) }
        s = s.removingPercentEncoding ?? s

        // Drop path separators and the Windows-illegal set + C0 controls.
        var scalars = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if u.value < 0x20 { continue }
            if "<>:\"/\\|?*".unicodeScalars.contains(u) { continue }
            scalars.append(u)
        }
        s = String(scalars)

        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " _"))
        while let last = s.last, last == "." || last == " " || last == "_" { s.removeLast() }
        if s.isEmpty { return "untitled" }

        let base = (s.split(separator: ".").first.map(String.init) ?? s).uppercased()
        if reservedBaseNames.contains(base) { s = "_" + s }

        if s.count > maxLength {
            let ext = (s as NSString).pathExtension
            if ext.isEmpty || ext.count > 10 {
                s = String(s.prefix(maxLength))
            } else {
                let stem = (s as NSString).deletingPathExtension
                s = String(stem.prefix(maxLength - ext.count - 1)) + "." + ext
            }
        }
        return s.isEmpty ? "untitled" : s
    }
}

// MARK: - FileNameHint

/// Display name (with extension) + Canvas folder `full_name` for a file id,
/// so a `/files/:id` link discovered in a body can be pointed at the same
/// `files/<folder>/<name.ext>` path the file listing produces — instead of a
/// blind, extension-less `files/by-id/<id>` the viewer can't route.
public struct FileNameHint: Sendable, Equatable {
    public var displayName: String
    public var folderPath: String?
    public init(displayName: String, folderPath: String? = nil) {
        self.displayName = displayName
        self.folderPath = folderPath
    }
}

// MARK: - CanvasReferenceResolver

public struct CanvasReferenceResolver: Sendable {

    /// The Canvas host, e.g. `school.instructure.com`. Absolute URLs on this
    /// host (or a sibling `*.instructure.com` when the host itself is one) are
    /// treated as internal.
    public let canvasHost: String?
    public let baseCourseID: Int
    public let planner: any PathPlanning
    /// Policy for `<img>` / `<source>` assets on a non-Canvas host.
    public let remoteAssetPolicy: ImageStrategy
    /// Canvas file id → real name/folder, so body `/files/:id` links resolve
    /// to `files/<folder>/<name.ext>` instead of `files/by-id/<id>`.
    public let fileIndex: [Int: FileNameHint]

    public init(canvasHost: String?,
                baseCourseID: Int,
                planner: any PathPlanning = DefaultPathPlanner(),
                remoteAssetPolicy: ImageStrategy = .localizeAll,
                fileIndex: [Int: FileNameHint] = [:]) {
        self.canvasHost = canvasHost?.lowercased()
        self.baseCourseID = baseCourseID
        self.planner = planner
        self.remoteAssetPolicy = remoteAssetPolicy
        self.fileIndex = fileIndex
    }

    /// Planned archive path for a file id, using its name/folder when known.
    func plannedFile(id: Int) -> String {
        let hint = fileIndex[id]
        return planner.file(id: id, displayName: hint?.displayName, folderPath: hint?.folderPath)
    }

    /// The outcome of resolving one reference.
    public struct Resolution: Sendable, Equatable {
        /// `true` when the reference points inside this Canvas instance.
        public var isInternal: Bool
        /// The discovered asset, when the reference names something archivable.
        public var ref: DiscoveredAssetRef?
        /// The course-relative path the rewriter should point the tag at, or
        /// `nil` to leave the attribute unchanged.
        public var rewrittenTarget: String?
    }

    // MARK: Resolve

    /// Resolve one attribute value. Returns `nil` for references the rewriter
    /// must not touch (`#frag`, `mailto:`, `tel:`, `javascript:`, `data:`,
    /// empty).
    public func resolve(rawValue: String, tag: String, attr: String) -> Resolution? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        let lower = value.lowercased()
        for skip in ["#", "mailto:", "tel:", "javascript:", "data:", "blob:", "about:", "sms:"] {
            if lower.hasPrefix(skip) { return nil }
        }

        // Canvas portable tokens ------------------------------------------------
        if value.hasPrefix("$") {
            return resolveToken(value, tag: tag, attr: attr)
        }

        // Absolute / protocol-relative URLs ----------------------------------
        if let comps = URLComponents(string: value), let host = comps.host {
            guard isCanvasHost(host) else {
                return remoteAssetResolution(value, host: host, tag: tag, attr: attr)
            }
            let path = comps.percentEncodedPath
            let query = comps.percentEncodedQuery
            return resolvePath(path, query: query, original: value, tag: tag, attr: attr)
        }
        if value.hasPrefix("//") {
            // protocol-relative: `//host/path`
            let stripped = String(value.dropFirst(2))
            if let slash = stripped.firstIndex(of: "/") {
                let host = String(stripped[..<slash])
                guard isCanvasHost(host) else {
                    return remoteAssetResolution("https:" + value, host: host, tag: tag, attr: attr)
                }
                let remainder = String(stripped[slash...])
                let (p, q) = splitQuery(remainder)
                return resolvePath(p, query: q, original: value, tag: tag, attr: attr)
            }
            return Resolution(isInternal: false, ref: nil, rewrittenTarget: nil)
        }

        // Root-relative or document-relative path --------------------------
        if value.hasPrefix("/") {
            let (p, q) = splitQuery(value)
            return resolvePath(p, query: q, original: value, tag: tag, attr: attr)
        }

        // A bare relative path (`reading.pdf`, `../files/…`). Only meaningful
        // when it contains a Canvas segment we recognize; otherwise leave it.
        if value.contains("/files/") || value.hasPrefix("files/") {
            let (p, q) = splitQuery("/" + value.drop(while: { $0 == "." || $0 == "/" }))
            return resolvePath(p, query: q, original: value, tag: tag, attr: attr)
        }
        return nil
    }

    /// `true` when a rewritten reference in this position is an image
    /// (drives `.image` vs `.file` on the discovered ref).
    func isImageContext(tag: String, attr: String) -> Bool {
        tag == "img" || tag == "source" || attr == "poster" || attr == "srcset"
    }

    // MARK: - Non-Canvas asset hosts (S3 / CloudFront / inst-fs)

    /// Decide whether a fully-formed URL on a host we don't own should still be
    /// pulled into the archive, per `remoteAssetPolicy`. Canvas RCE bodies
    /// routinely embed `<img src>` straight at an upload bucket or CDN.
    private func remoteAssetResolution(_ value: String, host: String,
                                       tag: String, attr: String) -> Resolution {
        let image = isImageContext(tag: tag, attr: attr)
        let media = tag == "video" || tag == "audio"
        let wanted: Bool
        switch remoteAssetPolicy {
        case .keepRemote:
            wanted = false
        case .localizeAll:
            wanted = image || media
        case .localizeCanvasAndKnownCDNs:
            wanted = (image || media) && CanvasAssetHosts.isDownloadableAssetHost(host)
        }
        guard wanted else {
            return Resolution(isInternal: false, ref: nil, rewrittenTarget: nil)
        }
        let planned = planner.remoteAsset(url: value)
        return Resolution(
            isInternal: false,
            ref: DiscoveredAssetRef(kind: image ? .image : .media,
                                    originalURL: value, canvasFileID: nil,
                                    plannedRelativePath: planned),
            rewrittenTarget: planned)
    }

    // MARK: - $TOKEN$ forms

    private func resolveToken(_ value: String, tag: String, attr: String) -> Resolution? {
        // Split "$TOKEN$/rest…" into token and remainder.
        guard let secondDollar = value.dropFirst().firstIndex(of: "$") else {
            return Resolution(isInternal: true,
                              ref: DiscoveredAssetRef(kind: .canvasObjectReference,
                                                      originalURL: value,
                                                      canvasFileID: nil,
                                                      plannedRelativePath: ""),
                              rewrittenTarget: nil)
        }
        let token = String(value[value.startIndex...secondDollar]).uppercased()
        var rest = String(value[value.index(after: secondDollar)...])
        if rest.hasPrefix("/") { rest.removeFirst() }
        let (restPath, restQuery) = splitQuery(rest)

        switch token {
        case "$IMS-CC-FILEBASE$":
            let planned = planner.file(commonCartridgePath: restPath)
            return Resolution(
                isInternal: true,
                ref: DiscoveredAssetRef(kind: .file, originalURL: value,
                                        canvasFileID: nil, plannedRelativePath: planned),
                rewrittenTarget: planned)

        case "$WIKI_REFERENCE$":
            // "$WIKI_REFERENCE$/pages/<slug>"
            let segs = restPath.split(separator: "/").map(String.init)
            if segs.count >= 2, segs[0] == "pages" {
                let planned = planner.page(slug: segs[1])
                return Resolution(isInternal: true,
                                  ref: DiscoveredAssetRef(kind: .internalDocumentLink, originalURL: value,
                                                          canvasFileID: nil, plannedRelativePath: planned),
                                  rewrittenTarget: planned)
            }
            return canvasObjectReference(value)

        case "$CANVAS_COURSE_REFERENCE$":
            // Course-scoped: the token stands in for "/courses/<this course>",
            // so the remainder ("modules/items/789", "pages/x", "files/5") is
            // resolved under the base course. Without that prefix none of the
            // `/courses/:cid/<thing>` shapes can match.
            return resolvePath("/courses/\(baseCourseID)/" + restPath, query: restQuery,
                               original: value, tag: tag, attr: attr)

        case "$CANVAS_OBJECT_REFERENCE$":
            // Generic. Recognize the file-ish shapes; otherwise emit a marker.
            if let id = trailingID(afterAnyOf: ["files/", "attachments/", "media_attachments_iframe/"], in: restPath) {
                let planned = plannedFile(id: id)
                return Resolution(isInternal: true,
                                  ref: DiscoveredAssetRef(kind: .file, originalURL: value,
                                                          canvasFileID: id, plannedRelativePath: planned),
                                  rewrittenTarget: planned)
            }
            return canvasObjectReference(value)

        default:
            return canvasObjectReference(value)
        }
    }

    private func canvasObjectReference(_ value: String) -> Resolution {
        Resolution(isInternal: true,
                   ref: DiscoveredAssetRef(kind: .canvasObjectReference, originalURL: value,
                                           canvasFileID: nil, plannedRelativePath: ""),
                   rewrittenTarget: nil)
    }

    // MARK: - Canvas path forms

    private func resolvePath(_ path: String, query: String?, original: String,
                             tag: String, attr: String) -> Resolution {
        let segs = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        // /files/:id[/download|/preview], and /media_attachments_iframe/:id — a
        // video uploaded to Canvas, which is an ordinary file (canvas-lms routes).
        if let idx = segs.firstIndex(where: { $0 == "files" || $0 == "media_attachments_iframe" }),
           idx + 1 < segs.count, let id = Int(segs[idx + 1]) {
            let planned = plannedFile(id: id)
            let kind: DiscoveredAssetRef.Kind = isImageContext(tag: tag, attr: attr) ? .image : .file
            return Resolution(
                isInternal: true,
                ref: DiscoveredAssetRef(kind: kind, originalURL: original,
                                        canvasFileID: id, plannedRelativePath: planned),
                rewrittenTarget: planned)
        }

        // /courses/:cid/<thing>/…
        if let cIdx = segs.firstIndex(of: "courses"), cIdx + 2 < segs.count {
            let thing = segs[cIdx + 2]
            let tail = Array(segs[(cIdx + 3)...])

            switch thing {
            case "pages":
                guard let slug = tail.first else { break }
                let planned = planner.page(slug: slug)
                return internalDoc(kind: .internalDocumentLink, original: original, planned: planned)
            case "assignments":
                guard let id = tail.first.flatMap(Int.init) else { break }
                let planned = planner.assignment(id: id, slug: nil)
                return internalDoc(kind: .internalDocumentLink, original: original, planned: planned)
            case "discussion_topics":
                guard let id = tail.first.flatMap(Int.init) else { break }
                let planned = planner.discussion(id: id, slug: nil)
                return internalDoc(kind: .internalDocumentLink, original: original, planned: planned)
            case "announcements":
                guard let id = tail.first.flatMap(Int.init) else { break }
                let planned = planner.announcement(id: id, slug: nil)
                return internalDoc(kind: .internalDocumentLink, original: original, planned: planned)
            case "modules":
                if tail.first == "items", let id = tail.dropFirst().first.flatMap(Int.init) {
                    let planned = planner.moduleItem(id: id)
                    return internalDoc(kind: .internalDocumentLink, original: original, planned: planned)
                }
                if let id = tail.first.flatMap(Int.init) {
                    let planned = planner.module(id: id)
                    return internalDoc(kind: .internalDocumentLink, original: original, planned: planned)
                }
            case "files":
                if let id = tail.first.flatMap(Int.init) {
                    let planned = plannedFile(id: id)
                    let kind: DiscoveredAssetRef.Kind = isImageContext(tag: tag, attr: attr) ? .image : .file
                    return Resolution(
                        isInternal: true,
                        ref: DiscoveredAssetRef(kind: kind, originalURL: original,
                                                canvasFileID: id, plannedRelativePath: planned),
                        rewrittenTarget: planned)
                }
            default:
                break
            }
        }

        // Internal host, but not a shape we localize (course home, calendar,
        // grades, an SIS deep link). Keep it as an external navigation — the
        // viewer chrome intercepts remote-origin clicks.
        return Resolution(isInternal: true, ref: nil, rewrittenTarget: nil)
    }

    private func internalDoc(kind: DiscoveredAssetRef.Kind, original: String, planned: String) -> Resolution {
        Resolution(isInternal: true,
                   ref: DiscoveredAssetRef(kind: kind, originalURL: original,
                                           canvasFileID: nil, plannedRelativePath: planned),
                   rewrittenTarget: planned)
    }

    // MARK: - Helpers

    func isCanvasHost(_ host: String) -> Bool {
        let h = host.lowercased()
        guard let canvas = canvasHost else { return false }
        if h == canvas { return true }
        // Same registrable domain when the configured host is an instructure.com
        // one (file CDN and app host frequently differ by subdomain).
        if canvas.hasSuffix("instructure.com") && h.hasSuffix(".instructure.com") {
            return true
        }
        return false
    }

    private func splitQuery(_ s: String) -> (String, String?) {
        guard let q = s.firstIndex(of: "?") else { return (s, nil) }
        return (String(s[..<q]), String(s[s.index(after: q)...]))
    }

    /// First integer segment that immediately follows any of `markers` in the
    /// slash-separated `path`.
    private func trailingID(afterAnyOf markers: [String], in path: String) -> Int? {
        let segs = path.split(separator: "/").map(String.init)
        for marker in markers {
            let name = String(marker.dropLast())   // "files/" -> "files"
            if let idx = segs.firstIndex(of: name), idx + 1 < segs.count, let id = Int(segs[idx + 1]) {
                return id
            }
        }
        // Also accept a bare trailing integer.
        if let last = segs.last, let id = Int(last) { return id }
        return nil
    }
}
