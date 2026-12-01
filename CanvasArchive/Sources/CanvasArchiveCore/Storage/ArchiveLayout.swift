// =============================================================================
// Storage/ArchiveLayout.swift
//
// The archive is ONE portable folder. Move it, copy it to a USB stick, drop it
// on a share — everything it needs travels with it: the relational store, the
// search index, the vendored math/JS renderer, and a static HTML site that
// opens with a double-click and no server.
//
// ON-DISK SCHEME
// --------------
//   <root>/
//     archive.sqlite            SwiftData store        (metadataStoreURL)
//     search.sqlite             FTS5 index             (searchIndexURL)
//     vendor/                   copied once from Bundle.module (vendorDirectory)
//       katex/  mathjax/  viewer.css  viewer.js
//       .vendor-version         install marker (see installVendorAssets)
//     index.html                static-export entry    (written by the exporter)
//     assets/                   shared export assets
//       style.css  nav.js
//     courses/
//       <COURSECODE>-<canvasID>/                       (courseDirectory)
//         course.html
//         syllabus/  pages/  assignments/  announcements/  discussions/
//                                   (htmlDirectory(forCourseDir:section:))
//         files/<canvas folder path…>/<file>           (filesDirectory)
//         media/                                       (mediaDirectory)
//           shortcuts/            .webloc / .url files for external tools
//
// The `<COURSECODE>` segment is `FilenameSanitizer.sanitizeComponent(courseCode)`;
// `-<canvasID>` is always appended so two courses that sanitise to the same code
// (or have an empty code) never collide.
// =============================================================================

import Foundation
import CryptoKit

/// `Bundle.module` (this package's own resource bundle, holding `vendor/`) is
/// package-internal by construction — this is the one public door to it, so
/// `CanvasArchiveApp` can pass it to `installVendorAssets(from:)` without
/// needing its own copy of the vendor payload.
public enum CanvasArchiveCoreResources {
    /// Inside the .app the bundle sits in Contents/Resources, the one place
    /// code signing allows it. SwiftPM's `Bundle.module` only looks beside the
    /// .app and in this Mac's build folder, so a copied app would crash
    /// (`fatalError`) on any other Mac; it is the fallback for `swift run`
    /// and tests.
    public static let bundle: Bundle = {
        if let url = Bundle.main.url(forResource: "CanvasArchive_CanvasArchiveCore", withExtension: "bundle"),
           let packaged = Bundle(url: url) {
            return packaged
        }
        return Bundle.module
    }()
}

// MARK: - Errors

public enum ArchiveLayoutError: Error, Sendable, CustomStringConvertible {
    /// `Bundle.module` (or the passed bundle) has no `vendor/` resource folder.
    case vendorPayloadMissing

    public var description: String {
        switch self {
        case .vendorPayloadMissing:
            return "Bundled vendor/ payload not found; check Package.swift resources."
        }
    }
}

// MARK: - ArchiveLayout

/// Concrete ``ArchiveLayoutProviding`` for the scheme documented in this file's
/// header. Value type, `Sendable`: it holds only the root URL and derives every
/// other path by pure string composition.
public struct ArchiveLayout: ArchiveLayoutProviding, Sendable {

    /// Absolute archive root. Everything else is relative to this.
    public let root: URL

    /// - Parameter root: The archive directory. Typically the URL vended by a
    ///   ``BookmarkedDirectory``; its security scope must be open for I/O to
    ///   succeed.
    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    // MARK: Top-level well-known locations

    public var metadataStoreURL: URL { root.appendingPathComponent("archive.sqlite", isDirectory: false) }
    public var searchIndexURL: URL   { root.appendingPathComponent("search.sqlite", isDirectory: false) }
    public var vendorDirectory: URL  { root.appendingPathComponent("vendor", isDirectory: true) }

    /// `<root>/courses` — parent of every per-course directory.
    public var coursesRoot: URL { root.appendingPathComponent("courses", isDirectory: true) }

    /// `<root>/assets` — shared static-export assets (`style.css`, `nav.js`).
    public var sharedAssetsDirectory: URL { root.appendingPathComponent("assets", isDirectory: true) }

    /// `<root>/index.html` — static-export entry page.
    public var indexHTMLURL: URL { root.appendingPathComponent("index.html", isDirectory: false) }

    // MARK: Per-course directories

    /// `<root>/courses/<sanitized courseCode>-<canvasID>`.
    ///
    /// The `-<canvasID>` suffix is unconditional: it is the uniqueness guarantee
    /// when `courseCode` is empty, duplicated across terms, or sanitises to the
    /// same string as another course.
    public func courseDirectory(courseCode: String, canvasID: Int) -> URL {
        let code = FilenameSanitizer.sanitizeComponent(courseCode)
        // Re-sanitise the joined name so an over-long code plus suffix still
        // fits the 255-byte component ceiling.
        let name = FilenameSanitizer.sanitizeComponent("\(code)-\(canvasID)")
        return coursesRoot.appendingPathComponent(name, isDirectory: true)
    }

    public func filesDirectory(forCourseDir dir: URL) -> URL {
        dir.appendingPathComponent("files", isDirectory: true)
    }

    public func pagesDirectory(forCourseDir dir: URL) -> URL {
        dir.appendingPathComponent("pages", isDirectory: true)
    }

    public func mediaDirectory(forCourseDir dir: URL) -> URL {
        dir.appendingPathComponent("media", isDirectory: true)
    }

    /// `media/shortcuts` — `.webloc` / `.url` files standing in for external
    /// tools (Panopto, Gradescope, …).
    public func mediaShortcutsDirectory(forCourseDir dir: URL) -> URL {
        mediaDirectory(forCourseDir: dir).appendingPathComponent("shortcuts", isDirectory: true)
    }

    public func htmlDirectory(forCourseDir dir: URL, section: ArchiveHTMLSection) -> URL {
        dir.appendingPathComponent(section.rawValue, isDirectory: true)
    }

    /// `course.html` for a course directory.
    public func courseHTMLURL(forCourseDir dir: URL) -> URL {
        dir.appendingPathComponent("course.html", isDirectory: false)
    }

    /// A localized section HTML file: `<courseDir>/<section>/<slugOrID>.html`.
    ///
    /// - Parameters:
    ///   - dir: The course directory (from ``courseDirectory(courseCode:canvasID:)``).
    ///   - section: Which section folder the file lives in.
    ///   - slugOrID: The page slug or the numeric Canvas id as a string;
    ///     sanitised into a single component.
    ///
    /// - Note: The stated contract in `CoreContracts` sketches this as
    ///   `htmlFileURL(section:slugOrID:)`. A course directory argument is
    ///   required in practice (sections are nested per course), so it is added
    ///   here; see the delivery report's "deviations" note.
    public func htmlFileURL(forCourseDir dir: URL, section: ArchiveHTMLSection, slugOrID: String) -> URL {
        let component = FilenameSanitizer.sanitizeComponent(slugOrID)
        let named = component.lowercased().hasSuffix(".html") ? component : component + ".html"
        return htmlDirectory(forCourseDir: dir, section: section)
            .appendingPathComponent(named, isDirectory: false)
    }

    // MARK: Relative paths

    /// Archive-root-relative POSIX path for a URL known to live inside `root`.
    ///
    /// - Precondition: `url` is `root` itself or a descendant of it. A URL
    ///   outside the archive is a programmer error and traps.
    /// - Returns: A `/`-joined path with no leading slash (empty string for
    ///   `root` itself).
    public func relativePath(for url: URL) -> String {
        let rootComps = Self.comparableComponents(root)
        let urlComps = Self.comparableComponents(url)
        precondition(
            urlComps.count >= rootComps.count &&
            Array(urlComps.prefix(rootComps.count)) == rootComps,
            "URL \(url.path) is not contained in archive root \(root.path)"
        )
        return urlComps.dropFirst(rootComps.count).joined(separator: "/")
    }

    /// Path components with macOS's `/private` alias removed. `standardizedFileURL`
    /// rewrites `/private/tmp/x` to `/tmp/x` only when `x` already exists, so an
    /// existing root and a not-yet-written file under it would otherwise compare
    /// unequal.
    static func comparableComponents(_ url: URL) -> [String] {
        let comps = url.standardizedFileURL.pathComponents
        if comps.count > 2, comps[0] == "/", comps[1] == "private",
           ["tmp", "var", "etc"].contains(comps[2]) {
            return ["/"] + comps.dropFirst(2)
        }
        return comps
    }

    /// Number of `../` hops needed to get from `url`'s *containing directory*
    /// back to `root`.
    ///
    /// The asset pipeline uses this to build the `vendor/` and `assets/`
    /// prefixes for a localized HTML file. Pass the HTML file URL:
    ///
    ///   - `<root>/index.html`                       → `0`
    ///   - `<root>/courses/X/course.html`            → `2`  (`../../`)
    ///   - `<root>/courses/X/pages/intro.html`       → `3`  (`../../../`)
    public func depthFromRoot(of url: URL) -> Int {
        let rel = relativePath(for: url)
        if rel.isEmpty { return 0 }
        return max(0, rel.split(separator: "/").count - 1)
    }

    /// `String(repeating: "../", count: depthFromRoot(of: url))` — the literal
    /// prefix to prepend to an archive-relative path to reference it from `url`.
    public func rootPrefix(from url: URL) -> String {
        String(repeating: "../", count: depthFromRoot(of: url))
    }

    // MARK: Skeleton creation

    /// Create the top-level directory skeleton (`root`, `courses/`, `assets/`,
    /// `vendor/`). Per-course subdirectories are created on demand by their
    /// writers. Idempotent.
    public func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [root, coursesRoot, sharedAssetsDirectory, vendorDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// Create the standard subdirectories for one course. Idempotent.
    public func ensureCourseDirectories(courseCode: String, canvasID: Int) throws -> URL {
        let fm = FileManager.default
        let dir = courseDirectory(courseCode: courseCode, canvasID: canvasID)
        var dirs = [dir, filesDirectory(forCourseDir: dir), pagesDirectory(forCourseDir: dir),
                    mediaDirectory(forCourseDir: dir), mediaShortcutsDirectory(forCourseDir: dir)]
        for section in [ArchiveHTMLSection.syllabus, .pages, .assignments, .announcements, .discussions] {
            dirs.append(htmlDirectory(forCourseDir: dir, section: section))
        }
        for d in dirs {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        return dir
    }

    // MARK: Vendor payload

    /// Copy the bundled `vendor/` payload (KaTeX / MathJax / viewer chrome) into
    /// the archive once.
    ///
    /// A `.vendor-version` marker holding a SHA-256 digest of the payload's
    /// `VENDOR.md` is written on success; a subsequent call with an unchanged
    /// payload returns immediately. Pass a newer bundle to force a refresh.
    ///
    /// - Parameter bundle: Usually `Bundle.module`.
    /// - Throws: ``ArchiveLayoutError/vendorPayloadMissing`` if the bundle has
    ///   no `vendor/` resource; any `FileManager` error during the copy.
    public func installVendorAssets(from bundle: Bundle) throws {
        let fm = FileManager.default
        guard let source = bundle.url(forResource: "vendor", withExtension: nil) else {
            throw ArchiveLayoutError.vendorPayloadMissing
        }

        let marker = vendorDirectory.appendingPathComponent(".vendor-version", isDirectory: false)
        let version: String = {
            let manifest = source.appendingPathComponent("VENDOR.md", isDirectory: false)
            if let text = try? String(contentsOf: manifest, encoding: .utf8) {
                return Self.digest(of: text)
            }
            return "unversioned"
        }()

        if let installed = try? String(contentsOf: marker, encoding: .utf8),
           installed == version {
            return
        }

        try fm.createDirectory(at: vendorDirectory, withIntermediateDirectories: true)
        let entries = try fm.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for entry in entries {
            let dest = vendorDirectory.appendingPathComponent(entry.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: entry, to: dest)
        }
        try Data(version.utf8).write(to: marker, options: .atomic)
    }

    // MARK: - Internal

    /// Hex SHA-256 of a string; used for the vendor version marker.
    static func digest(of string: String) -> String {
        SHA256.hash(data: Data(string.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
