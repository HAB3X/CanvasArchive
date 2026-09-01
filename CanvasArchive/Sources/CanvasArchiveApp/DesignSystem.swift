//
//  DesignSystem.swift
//  CanvasArchiveApp
//
//  Shared visual language: spacing / colour / type tokens, model-state → symbol
//  mappings, and a handful of small reusable views (`Badge`, `SectionHeader`,
//  `EmptyStateView`). Everything here is platform-neutral SwiftUI.
//
//  NOTE: filed at the target root rather than under `Settings/` (where the brief
//  groups it) because it is consumed by every screen, not just settings.
//

import SwiftUI
import Foundation
import CanvasArchiveCore
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Spacing

enum Spacing {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

enum Radius {
    static let s: CGFloat = 6
    static let m: CGFloat = 10
    static let l: CGFloat = 16
}

// MARK: - Palette
//
// Kept deliberately thin: semantic roles resolve to system materials/colours so
// the app tracks Light/Dark and the platform accent automatically.

enum Palette {
    static let cardBackground = Color.secondary.opacity(0.08)
    static let cardStroke = Color.secondary.opacity(0.18)
    static let subtleText = Color.secondary

    static let ok = Color.green
    static let warn = Color.orange
    static let bad = Color.red
    static let info = Color.accentColor
    static let neutral = Color.secondary
}

// MARK: - Typography

extension Font {
    static let cardTitle = Font.headline
    static let cardCaption = Font.caption
    static let sectionHeader = Font.subheadline.weight(.semibold)
}

// MARK: - Sync state → colour / icon

extension SyncMeta.State {
    var label: String {
        switch self {
        case .pending: "Pending"
        case .fresh: "Up to date"
        case .updated: "Updated"
        case .failed: "Failed"
        case .orphaned: "Removed on Canvas"
        }
    }

    var symbolName: String {
        switch self {
        case .pending: "clock"
        case .fresh: "checkmark.circle"
        case .updated: "arrow.triangle.2.circlepath"
        case .failed: "exclamationmark.triangle"
        case .orphaned: "trash.slash"
        }
    }

    var tint: Color {
        switch self {
        case .pending: Palette.neutral
        case .fresh: Palette.ok
        case .updated: Palette.info
        case .failed: Palette.bad
        case .orphaned: Palette.warn
        }
    }
}

// MARK: - Sync phase → label

extension SyncProgress.Phase {
    var label: String {
        switch self {
        case .discovering: "Discovering courses"
        case .fetchingMetadata: "Fetching metadata"
        case .localizingHTML: "Localizing pages"
        case .downloadingAssets: "Downloading files"
        case .localizingVideos: "Processing video"
        case .indexing: "Building search index"
        case .exporting: "Exporting"
        case .done: "Done"
        }
    }

    var symbolName: String {
        switch self {
        case .discovering: "magnifyingglass"
        case .fetchingMetadata: "tray.and.arrow.down"
        case .localizingHTML: "doc.richtext"
        case .downloadingAssets: "arrow.down.circle"
        case .localizingVideos: "film"
        case .indexing: "text.magnifyingglass"
        case .exporting: "square.and.arrow.up"
        case .done: "checkmark.seal"
        }
    }
}

// MARK: - Reusable views

/// Small pill used for status / counts.
struct Badge: View {
    let text: String
    var systemImage: String? = nil
    var tint: Color = Palette.neutral

    var body: some View {
        HStack(spacing: Spacing.xs) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xxs)
        .foregroundStyle(tint)
        .background(tint.opacity(0.15), in: Capsule())
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A left-aligned section title with an optional trailing accessory.
struct SectionHeader<Accessory: View>: View {
    let title: String
    @ViewBuilder var accessory: Accessory

    init(_ title: String, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title
        self.accessory = accessory()
    }

    var body: some View {
        HStack {
            Text(title)
                .font(.sectionHeader)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Spacing.s)
            accessory
        }
        .padding(.vertical, Spacing.xs)
    }
}

/// Consistent empty state. Wraps `ContentUnavailableView` so we get the platform
/// treatment for free while still allowing an action button.
struct EmptyStateView<Actions: View>: View {
    let title: String
    let message: String
    var systemImage: String = "tray"
    @ViewBuilder var actions: Actions

    init(title: String,
         message: String,
         systemImage: String = "tray",
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.actions = actions()
    }

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(message)
        } actions: {
            actions
        }
    }
}

// MARK: - Platform bridge
//
// Thin wrappers over the AppKit / UIKit affordances the viewers need. All are
// main-actor because the underlying APIs are.

@MainActor
enum PlatformBridge {
    /// Open an `http(s)` (or otherwise non-local) URL in the user's browser.
    static func openInBrowser(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #elseif canImport(UIKit)
        UIApplication.shared.open(url)
        #endif
    }

    /// Reveal a file on disk. macOS opens Finder; iOS has no equivalent, so the
    /// caller should fall back to a share sheet.
    /// - Returns: `true` if a reveal actually happened.
    @discardableResult
    static func revealInFileBrowser(_ url: URL) -> Bool {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return true
        #else
        return false
        #endif
    }

    /// Hand a local file to the OS default app (Preview for PDFs, Word/Pages for
    /// `.docx`, Numbers/Excel for `.xlsx`, …). macOS only — on iOS the caller
    /// presents `QuickLookPreview` / a share sheet instead.
    @discardableResult
    static func openInDefaultApp(_ url: URL) -> Bool {
        #if os(macOS)
        return NSWorkspace.shared.open(url)
        #else
        return false
        #endif
    }

    /// Copy a file into the user's Downloads folder, de-duplicating the name
    /// (`report.pdf`, `report 2.pdf`, …). Needs the
    /// `com.apple.security.files.downloads.read-write` entitlement on macOS.
    /// - Returns: the destination URL, or `nil` if it could not be written.
    @discardableResult
    static func saveToDownloads(_ url: URL) -> URL? {
        let fm = FileManager.default
        guard let downloads = try? fm.url(for: .downloadsDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true) else { return nil }
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        var candidate = downloads.appendingPathComponent(url.lastPathComponent)
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            candidate = downloads.appendingPathComponent(name)
            n += 1
        }
        do { try fm.copyItem(at: url, to: candidate); return candidate }
        catch { return nil }
    }
}

// MARK: - Formatting helpers

enum Format {
    static func bytes(_ count: Int64) -> String {
        // `ByteCountFormatter` is not `Sendable`; build one per call rather than
        // hold a shared static under strict concurrency.
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: count)
    }

    static func relativeDate(_ date: Date?) -> String {
        guard let date else { return "Never" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: .now)
    }

    static func mediumDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: - HTML helpers

extension String {
    /// Extremely naive tag-stripper for list previews / search fallbacks.
    /// TODO: replace with the same HTML→text normalizer the search indexer uses
    /// (`IndexDocument.body` is already plain text server-side).
    var plainTextFromHTML: String {
        let withoutTags = replacingOccurrences(
            of: "<[^>]+>", with: " ", options: .regularExpression)
        return withoutTags
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension AttributedString {
    /// Render an FTS5 `snippet()` string — plain text with `<b>…</b>` around the
    /// matched terms — into a styled `AttributedString`.
    init(fts5Snippet snippet: String) {
        var result = AttributedString()
        var remainder = Substring(snippet)
        while let open = remainder.range(of: "<b>") {
            result.append(AttributedString(String(remainder[remainder.startIndex..<open.lowerBound])))
            let afterOpen = remainder[open.upperBound...]
            if let close = afterOpen.range(of: "</b>") {
                var bold = AttributedString(String(afterOpen[afterOpen.startIndex..<close.lowerBound]))
                bold.inlinePresentationIntent = .stronglyEmphasized
                result.append(bold)
                remainder = afterOpen[close.upperBound...]
            } else {
                remainder = afterOpen
                break
            }
        }
        result.append(AttributedString(String(remainder)))
        self = result
    }
}
