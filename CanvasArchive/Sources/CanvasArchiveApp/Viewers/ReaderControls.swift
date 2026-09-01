//
//  ReaderControls.swift
//  CanvasArchiveApp
//
//  Reader preferences for the localized-HTML viewer: text size, content width
//  and a reading theme. Choices persist in `UserDefaults` (via `@AppStorage`)
//  under the keys in `ReaderPrefs`, and `LocalHTMLView` reads the same keys to
//  build the `ReaderStyle` it injects into the `WKWebView`. Keeping the keys in
//  one place is what keeps the popover and the rendered page in sync.
//

import SwiftUI

enum ReaderPrefs {
    static let fontKey = "reader.fontSize"
    static let widthKey = "reader.width"
    static let themeKey = "reader.theme"
}

// MARK: - Option enums

protocol ReaderOption: RawRepresentable, CaseIterable, Identifiable, Hashable where RawValue == String {
    var label: String { get }
}
extension ReaderOption {
    var id: String { rawValue }
}

enum ReaderFontSize: String, ReaderOption {
    case small, medium, large, xlarge

    var label: String {
        switch self {
        case .small: "S"
        case .medium: "M"
        case .large: "L"
        case .xlarge: "XL"
        }
    }

    /// Body `font-size` in CSS pixels. `medium` matches the readability sheet's
    /// baseline (16px) so "M" is a no-op.
    var px: Int {
        switch self {
        case .small: 14
        case .medium: 16
        case .large: 19
        case .xlarge: 22
        }
    }
}

enum ReaderWidth: String, ReaderOption {
    case narrow, medium, wide

    var label: String {
        switch self {
        case .narrow: "Narrow"
        case .medium: "Medium"
        case .wide: "Wide"
        }
    }

    /// Body `max-width` in `rem`. `medium` matches the readability baseline
    /// (44rem).
    var rem: Double {
        switch self {
        case .narrow: 32
        case .medium: 44
        case .wide: 64
        }
    }
}

enum ReaderTheme: String, ReaderOption {
    case system, sepia

    var label: String {
        switch self {
        case .system: "System"
        case .sepia: "Sepia"
        }
    }
}

// MARK: - Resolved style

/// The concrete values `LocalHTMLView` turns into injected CSS. Plain value
/// type so the representable can cheaply diff it between updates.
struct ReaderStyle: Equatable {
    var fontPx: Int
    var maxWidthRem: Double
    var theme: ReaderTheme
}

// MARK: - Toolbar control

/// A single toolbar button that opens a popover with the three reader settings.
/// Holds no state of its own beyond the persisted `@AppStorage` values, so it
/// can be dropped into any viewer toolbar.
struct ReaderControlsButton: View {
    @AppStorage(ReaderPrefs.fontKey) private var fontRaw = ReaderFontSize.medium.rawValue
    @AppStorage(ReaderPrefs.widthKey) private var widthRaw = ReaderWidth.medium.rawValue
    @AppStorage(ReaderPrefs.themeKey) private var themeRaw = ReaderTheme.system.rawValue

    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            Label("Reader Settings", systemImage: "textformat.size")
        }
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: Spacing.l) {
                row("Text Size", selection: $fontRaw, options: Array(ReaderFontSize.allCases))
                row("Width", selection: $widthRaw, options: Array(ReaderWidth.allCases))
                row("Theme", selection: $themeRaw, options: Array(ReaderTheme.allCases))
            }
            .padding(Spacing.l)
            .frame(minWidth: 260)
        }
    }

    @ViewBuilder
    private func row<O: ReaderOption>(_ title: String,
                                     selection: Binding<String>,
                                     options: [O]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker(title, selection: selection) {
                ForEach(options) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
}
