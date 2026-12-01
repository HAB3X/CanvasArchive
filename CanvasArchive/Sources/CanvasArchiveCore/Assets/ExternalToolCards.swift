import Foundation

// =============================================================================
// ExternalToolCards.swift
//
// Some things a Canvas course embeds cannot be archived: an LTI tool launch
// (Gradescope, Perusall, Ed, a proctoring vendor), a DRM-protected video, a
// Zoom cloud recording behind SSO. Downloading them is either technically
// impossible or a terms violation. The honest archive behavior is to say so,
// in place, and still leave the student a one-click route back to the live
// thing.
//
// This builder produces, for one such match:
//
//   * an HTML **card fragment** — title, a vendor badge, an "Open in browser"
//     link, and a short note that the content lives on the vendor's servers and
//     is not part of the offline archive. Fully self-contained: every style is
//     an inline `style="…"` attribute, so it needs no external CSS and cannot
//     be broken by a missing stylesheet.
//   * a **`.webloc`** payload (an XML plist `{ "URL": … }`, what Finder opens)
//     and a **`.url`** payload (`[InternetShortcut]` INI, what the Windows
//     shell opens) — both, because an archive folder is portable across
//     platforms.
//   * the planned relative path for that shortcut, under
//     `media/shortcuts/<sanitized title>.<ext>`.
//   * the `MediaRewriteOutcome` the pipeline records.
//
// The shortcut payloads match BrkBuilds/Canvas-Downloader's `shared/shortcuts.py`
// (`write_shortcut`): CRLF line endings for `.url`, `URL` key for `.webloc`,
// CR/LF stripped from the link itself.
// =============================================================================

// MARK: - ExternalVendor

/// Vendors we recognize by host or launch URL. `generic` covers "an external
/// tool we could not attribute" — still a valid, useful card.
public enum ExternalVendor: String, Sendable, CaseIterable, Equatable {
    case gradescope
    case edx            // also Ed / edstem.org
    case panopto
    case perusall
    case zoom
    case vimeo
    case echo360
    case youtube
    case generic

    /// Human-facing name for the card title/badge.
    public var displayName: String {
        switch self {
        case .gradescope: return "Gradescope"
        case .edx:        return "Ed"
        case .panopto:    return "Panopto"
        case .perusall:   return "Perusall"
        case .zoom:       return "Zoom"
        case .vimeo:      return "Vimeo"
        case .echo360:    return "Echo360"
        case .youtube:    return "YouTube"
        case .generic:    return "External Tool"
        }
    }

    /// Short badge label.
    public var badge: String {
        switch self {
        case .generic: return "LTI"
        default:       return displayName.uppercased()
        }
    }

    /// Maps to the persisted `ExternalPlaceholder.Vendor` raw value where one
    /// exists; `generic` → `genericLTI`, `edx` → `edstem`.
    public var placeholderVendorRaw: String {
        switch self {
        case .gradescope: return "gradescope"
        case .edx:        return "edstem"
        case .panopto:    return "panopto"
        case .perusall:   return "perusall"
        case .zoom:       return "zoom"
        case .vimeo:      return "genericLTI"
        case .echo360:    return "genericLTI"
        case .youtube:    return "youtube"
        case .generic:    return "genericLTI"
        }
    }

    /// Classify by host / URL substring. `isDRM` biases an unknown video host
    /// toward a "protected content" note rather than a plain external card.
    public static func classify(host: String?, launchURL: String) -> ExternalVendor {
        let hay = ((host ?? "") + " " + launchURL).lowercased()
        if hay.contains("gradescope") { return .gradescope }
        if hay.contains("perusall") { return .perusall }
        if hay.contains("panopto") { return .panopto }
        if hay.contains("zoom.us") || hay.contains("zoom.com") { return .zoom }
        if hay.contains("vimeo.com") { return .vimeo }
        if hay.contains("echo360") { return .echo360 }
        if hay.contains("youtube.com") || hay.contains("youtu.be") { return .youtube }
        if hay.contains("edstem.org") || hay.contains("edstem.com")
            || hay.contains("edx.org") || hay.contains(".edx.") { return .edx }
        return .generic
    }
}

// MARK: - ExternalToolCard

public struct ExternalToolCard: Sendable {
    /// HTML to splice in place of the original embed/link.
    public var htmlFragment: String
    /// `.webloc` file contents (XML plist).
    public var weblocContents: String
    /// `.url` file contents (INI).
    public var urlContents: String
    /// `media/shortcuts/<name>.<ext>`, or `nil` when no shortcut is written.
    public var plannedShortcutRelativePath: String?
    /// What the pipeline reports for this match.
    public var outcome: MediaRewriteOutcome
}

// MARK: - ExternalToolCardBuilder

public struct ExternalToolCardBuilder: Sendable {

    /// Extension used for `plannedShortcutRelativePath`. macOS archives get
    /// `webloc`; pass `"url"` for a Windows-first archive. Both payloads are
    /// always produced regardless — this only picks the file that is written.
    public var shortcutExtension: String

    public init(shortcutExtension: String = "webloc") {
        self.shortcutExtension = shortcutExtension.hasPrefix(".")
            ? String(shortcutExtension.dropFirst())
            : shortcutExtension
    }

    /// Build a card for one external match.
    ///
    /// - Parameters:
    ///   - includeShortcut: `false` for `ExternalToolStrategy.placeholderOnly` —
    ///     card only, no file, `plannedShortcutRelativePath == nil`.
    ///   - protectedContent: `true` for DRM/unknown streams — the note says the
    ///     content is protected rather than merely external.
    public func card(title rawTitle: String,
                     vendor: ExternalVendor,
                     launchURL: String,
                     includeShortcut: Bool = true,
                     protectedContent: Bool = false) -> ExternalToolCard {

        let cleanURL = launchURL
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(vendor.displayName) content"
            : rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        let fragment = Self.fragment(title: title, vendor: vendor,
                                     launchURL: cleanURL, protectedContent: protectedContent)

        let webloc = Self.weblocPlist(url: cleanURL)
        let urlIni = "[InternetShortcut]\r\nURL=\(cleanURL)\r\n"

        var plannedPath: String? = nil
        if includeShortcut {
            let stem = PathSanitizer.component(title.isEmpty ? vendor.rawValue : title, maxLength: 80)
            plannedPath = "media/shortcuts/\(stem).\(shortcutExtension)"
        }

        let outcome = MediaRewriteOutcome.placeholderCard(
            vendor: vendor.placeholderVendorRaw,
            relativePath: plannedPath)

        return ExternalToolCard(htmlFragment: fragment,
                                weblocContents: webloc,
                                urlContents: urlIni,
                                plannedShortcutRelativePath: plannedPath,
                                outcome: outcome)
    }

    // MARK: HTML

    private static func fragment(title: String, vendor: ExternalVendor,
                                 launchURL: String, protectedContent: Bool) -> String {
        let t = HTMLParsing.encodeText(title)
        let badge = HTMLParsing.encodeText(vendor.badge)
        let href = HTMLParsing.encodeAttribute(launchURL)
        let note = protectedContent
            ? "\(HTMLParsing.encodeText(vendor.displayName)) streams this from the vendor with its own access control, so the archive keeps a link to it rather than a saved copy. Open it in a browser while you still have access."
            : "This \(HTMLParsing.encodeText(vendor.displayName)) activity runs on the vendor's servers and is not part of the offline archive."

        // Inline styles only — no dependency on viewer.css being present.
        let card = """
        <div class="canvas-archive-card" data-vendor="\(vendor.rawValue)" \
        style="border:1px solid #c8ccd4;border-radius:8px;padding:16px 18px;margin:16px 0;\
        background:#f7f8fa;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;">
          <div style="display:flex;align-items:center;gap:8px;margin-bottom:6px;">
            <span style="font-size:11px;font-weight:700;letter-spacing:.05em;padding:2px 6px;\
        border-radius:4px;background:#2b3a55;color:#fff;">\(badge)</span>
            <strong style="font-size:15px;color:#1b1f27;">\(t)</strong>
          </div>
          <p style="margin:6px 0 12px;font-size:13px;line-height:1.45;color:#4a5160;">\(note)</p>
          <a href="\(href)" target="_blank" rel="noopener noreferrer" \
        style="display:inline-block;font-size:13px;font-weight:600;text-decoration:none;\
        padding:7px 14px;border-radius:6px;background:#2b3a55;color:#fff;">Open in browser \u{2197}</a>
        </div>
        """
        return card
    }

    // MARK: .webloc plist

    static func weblocPlist(url: String) -> String {
        // Build via PropertyListSerialization for correct XML escaping, then
        // normalize to the canonical Finder layout.
        let dict: [String: String] = ["URL": url]
        if let data = try? PropertyListSerialization.data(
            fromPropertyList: dict, format: .xml, options: 0),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        // Deterministic hand-built fallback.
        let escaped = HTMLParsing.encodeText(url)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>URL</key>
        \t<string>\(escaped)</string>
        </dict>
        </plist>

        """
    }
}
