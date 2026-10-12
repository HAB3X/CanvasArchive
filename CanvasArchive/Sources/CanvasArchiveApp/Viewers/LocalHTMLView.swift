//
//  LocalHTMLView.swift
//  CanvasArchiveApp
//
//  `WKWebView` wrapper for localized Canvas HTML. Two concerns drive the design:
//
//  1. **Read-access scope.** `loadFileURL(_:allowingReadAccessTo:)` is given the
//     *archive root*, not the file's own directory, so relative references that
//     climb out of the section folder — `../../vendor/katex/…`, course-relative
//     image paths — resolve. The archive root is already inside an open
//     security-scoped resource (see `AppEnvironment`).
//
//  2. **No remote navigation.** JavaScript stays enabled (KaTeX / MathJax in
//     `vendor/` need it) but the navigation delegate allows only `file:` and
//     `about:blank`; any `http(s)` click is cancelled and handed to the system
//     browser.
//
//  A small stylesheet is injected at document end for readable measure + dark
//  mode, since we cannot edit the archived HTML to add a `<link>`. That same
//  path also carries the user's reader preferences (font size / width / theme —
//  see `ReaderControls.swift`).
//
//  On top of that the view offers in-page find (⌘F), driven straight through
//  `WKWebView.find(_:configuration:)`.
//

import SwiftUI
import WebKit
import CanvasArchiveCore

#if os(macOS)
import AppKit
typealias HTMLPlatformViewRepresentable = NSViewRepresentable
#else
import UIKit
typealias HTMLPlatformViewRepresentable = UIViewRepresentable
#endif

struct LocalHTMLView: View {
    enum Source: Equatable {
        case file(URL)
        case inline(html: String)
        case none
    }

    let source: Source
    var readAccessRoot: URL?

    // Reader preferences — shared keys with `ReaderControlsButton`, so a change
    // made in the popover re-flows this view immediately.
    @AppStorage(ReaderPrefs.fontKey) private var fontRaw = ReaderFontSize.medium.rawValue
    @AppStorage(ReaderPrefs.widthKey) private var widthRaw = ReaderWidth.medium.rawValue
    @AppStorage(ReaderPrefs.themeKey) private var themeRaw = ReaderTheme.system.rawValue

    // In-page find.
    @State private var findProxy = WebViewFindProxy()
    @State private var showFind = false
    @State private var findText = ""
    @FocusState private var findFocused: Bool

    private var readerStyle: ReaderStyle {
        ReaderStyle(
            fontPx: (ReaderFontSize(rawValue: fontRaw) ?? .medium).px,
            maxWidthRem: (ReaderWidth(rawValue: widthRaw) ?? .medium).rem,
            theme: ReaderTheme(rawValue: themeRaw) ?? .system
        )
    }

    var body: some View {
        switch source {
        case .none:
            EmptyStateView(title: "Not Downloaded",
                           message: "This content has not been localized yet. Run a sync to make it available offline.",
                           systemImage: "arrow.down.doc")
        default:
            WebView(source: source,
                    readAccessRoot: readAccessRoot,
                    readerStyle: readerStyle,
                    findProxy: findProxy)
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) {
                    if showFind { findBar.padding(Spacing.s) }
                }
                .background { shortcutSink }
                .toolbar {
                    #if os(macOS)
                    ToolbarItemGroup(placement: .automatic) { viewerControls }
                    #else
                    ToolbarItemGroup(placement: .topBarTrailing) { viewerControls }
                    #endif
                }
        }
    }

    // MARK: Toolbar

    @ViewBuilder private var viewerControls: some View {
        ReaderControlsButton()
        Button {
            toggleFind()
        } label: {
            Label("Find", systemImage: "magnifyingglass")
        }
    }

    /// Zero-size buttons that exist only to register keyboard shortcuts.
    private var shortcutSink: some View {
        Button("Find") { toggleFind() }
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    // MARK: Find bar

    private var findBar: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find on page", text: $findText)
                .textFieldStyle(.plain)
                .focused($findFocused)
                .onSubmit { findProxy.find(findText, forward: true) }
                .frame(minWidth: 140, idealWidth: 200)

            Button { findProxy.find(findText, forward: false) } label: {
                Image(systemName: "chevron.up")
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(findText.isEmpty)

            Button { findProxy.find(findText, forward: true) } label: {
                Image(systemName: "chevron.down")
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(findText.isEmpty)

            Button("Done") { closeFind() }
                .keyboardShortcut(.cancelAction)
        }
        .font(.callout)
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.m))
        .overlay(RoundedRectangle(cornerRadius: Radius.m).strokeBorder(Palette.cardStroke))
        .shadow(radius: 6, y: 2)
        .frame(maxWidth: 420)
    }

    private func toggleFind() {
        showFind.toggle()
        if showFind {
            findFocused = true
        } else {
            closeFind()
        }
    }

    private func closeFind() {
        showFind = false
        findFocused = false
        findText = ""
        findProxy.clearSelection()
    }
}

// MARK: - Find bridge
//
// SwiftUI has no first-class find affordance for `WKWebView`, so a tiny
// reference box carries the live web view out of the representable and lets the
// SwiftUI-side search field call straight into `WKWebView.find(_:configuration:)`.

final class WebViewFindProxy {
    weak var webView: WKWebView?

    @MainActor
    func find(_ query: String, forward: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let webView, !trimmed.isEmpty else { return }
        let config = WKFindConfiguration()
        config.backwards = !forward
        config.caseSensitive = false
        config.wraps = true
        webView.find(trimmed, configuration: config) { _ in }
    }

    @MainActor
    func clearSelection() {
        webView?.evaluateJavaScript("window.getSelection && window.getSelection().removeAllRanges();",
                                    completionHandler: nil)
    }
}

// MARK: - Representable

private struct WebView: HTMLPlatformViewRepresentable {
    let source: LocalHTMLView.Source
    let readAccessRoot: URL?
    let readerStyle: ReaderStyle
    let findProxy: WebViewFindProxy

    #if os(macOS)
    @AppStorage("app.appearance") private var appearanceRaw = AppAppearance.system.rawValue
    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .system }
    #endif

    func makeCoordinator() -> Coordinator { Coordinator() }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeWebView(context) }
    func updateNSView(_ webView: WKWebView, context: Context) {
        reload(webView, context)
        applyReaderStyle(webView, context)
        // SwiftUI's `.preferredColorScheme` sets an environment value the
        // WKWebView (an AppKit view underneath a representable) never sees —
        // its `prefers-color-scheme` media query follows its own
        // `NSView.effectiveAppearance`, which has to be set explicitly to
        // honor an explicit Light/Dark override rather than just the OS.
        switch appearance {
        case .system: webView.appearance = nil
        case .light: webView.appearance = NSAppearance(named: .aqua)
        case .dark: webView.appearance = NSAppearance(named: .darkAqua)
        }
    }
    #else
    func makeUIView(context: Context) -> WKWebView { makeWebView(context) }
    func updateUIView(_ webView: WKWebView, context: Context) {
        reload(webView, context)
        applyReaderStyle(webView, context)
    }
    #endif

    // MARK: Build

    private func makeWebView(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.addUserScript(Self.readabilityStyleScript)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        findProxy.webView = webView
        #if os(iOS)
        webView.scrollView.keyboardDismissMode = .interactive
        webView.isOpaque = false
        #endif
        return webView
    }

    private func reload(_ webView: WKWebView, _ context: Context) {
        findProxy.webView = webView
        let key = cacheKey
        guard context.coordinator.loadedKey != key else { return }
        context.coordinator.loadedKey = key

        switch source {
        case .file(let url):
            let root = readAccessRoot ?? url.deletingLastPathComponent()
            webView.loadFileURL(url, allowingReadAccessTo: root)
        case .inline(let html):
            webView.loadHTMLString(Self.wrap(html), baseURL: readAccessRoot)
        case .none:
            webView.load(URLRequest(url: URL(string: "about:blank")!))
        }
    }

    /// Push the current reader preferences into the page. Runs on every
    /// `update…` so a preference change re-flows live; the coordinator also
    /// re-runs it after each navigation (the DOM — and our `<style>` — is
    /// replaced on load).
    private func applyReaderStyle(_ webView: WKWebView, _ context: Context) {
        let js = Self.readerStyleJS(readerStyle)
        context.coordinator.readerStyleJS = js
        guard context.coordinator.appliedReaderStyleJS != js else { return }
        context.coordinator.appliedReaderStyleJS = js
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private var cacheKey: String {
        switch source {
        case .file(let url): "file:\(url.path)"
        case .inline(let html): "inline:\(html.hashValue)"
        case .none: "none"
        }
    }

    // MARK: Injected chrome

    private static func wrap(_ body: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        </head><body>\(body)</body></html>
        """
    }

    /// Injected at `.atDocumentEnd` so it also styles archived documents we did
    /// not author. Computed (not a stored static) because `WKUserScript` is not
    /// `Sendable`.
    static var readabilityStyleScript: WKUserScript {
        let css = """
        :root { color-scheme: light dark; }
        html { -webkit-text-size-adjust: 100%; }
        body {
            max-width: 44rem; margin: 2rem auto; padding: 0 1.1rem;
            font: 16px/1.62 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
        }
        img, video, iframe, table { max-width: 100%; height: auto; }
        pre, code { white-space: pre-wrap; word-wrap: break-word; }
        @media (prefers-color-scheme: dark) {
            body { background: transparent; color: #e8e8e8; }
            a { color: #6cb6ff; }
            table, th, td { border-color: #444 !important; }
        }
        """
        let js = """
        (function () {
            var s = document.createElement('style');
            s.textContent = `\(css)`;
            document.head.appendChild(s);
        })();
        """
        return WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
    }

    /// Builds the JS that (re)writes a single `<style id="canvasarchive-reader">`
    /// element carrying the user's font-size / width / theme choices. Layered
    /// after the readability sheet with `!important`, so ordering does not
    /// matter.
    static func readerStyleJS(_ style: ReaderStyle) -> String {
        let base = """
        body { font-size: \(style.fontPx)px !important; max-width: \(fmt(style.maxWidthRem))rem !important; }
        """
        let themed: String
        switch style.theme {
        case .system:
            themed = ""
        case .sepia:
            themed = """
            :root { color-scheme: light !important; }
            html, body { background: #f4ecd8 !important; color: #5b4636 !important; }
            a { color: #1c5d5d !important; }
            table, th, td { border-color: #cbb994 !important; }
            pre, code { background: #ece1c8 !important; }
            """
        }
        let css = base + "\n" + themed
        return """
        (function () {
            var id = 'canvasarchive-reader';
            var el = document.getElementById(id);
            if (!el) { el = document.createElement('style'); el.id = id;
                       (document.head || document.documentElement).appendChild(el); }
            el.textContent = `\(css)`;
        })();
        """
    }

    private static func fmt(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedKey: String?
        var readerStyleJS: String = ""
        var appliedReaderStyleJS: String?

        /// WebKit invokes navigation-delegate callbacks on the main thread, so
        /// `MainActor.assumeIsolated` is sound here (the method itself cannot be
        /// `@MainActor` — it satisfies a `nonisolated` protocol requirement).
        /// Extensions WKWebView can actually render in place, continuing the
        /// archive-browsing experience. Everything else — `.docx`, `.xlsx`,
        /// `.pptx`, `.zip`, … — WKWebView would just fail to display (no
        /// visible error, the click simply appears to do nothing), so those
        /// get handed to the OS's default app instead.
        private static let inlineRenderableExtensions: Set<String> = [
            "html", "htm", "pdf", "png", "jpg", "jpeg", "gif", "svg", "webp", "bmp", "tif", "tiff",
            "mp4", "mov", "m4v", "txt", "md"
        ]

        /// A real, non-directory file on disk — an extension-less link target is
        /// almost always a downloaded `files/by-id/<id>` document.
        static func looksLikeDownloadedFile(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !readerStyleJS.isEmpty else { return }
            appliedReaderStyleJS = readerStyleJS
            webView.evaluateJavaScript(readerStyleJS, completionHandler: nil)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel); return
            }
            switch url.scheme?.lowercased() {
            case "file":
                let ext = url.pathExtension.lowercased()
                let isLink = navigationAction.navigationType == .linkActivated
                // Hand off to the OS when a clicked link points at a file
                // WKWebView can't render in place: a known non-renderable
                // extension (.docx/.xlsx/.pptx/.zip …) OR no extension at all
                // (a `files/by-id/<id>` document whose real type we only learn
                // from its bytes). Letting those `.allow` just shows a blank.
                let unrenderable = !ext.isEmpty && !Self.inlineRenderableExtensions.contains(ext)
                let extensionlessFile = ext.isEmpty && Self.looksLikeDownloadedFile(url)
                if isLink, (unrenderable || extensionlessFile) {
                    decisionHandler(.cancel)
                    MainActor.assumeIsolated { PlatformBridge.openInBrowser(url) }
                    return
                }
                decisionHandler(.allow)
            case "about", nil:
                decisionHandler(.allow)
            default:
                decisionHandler(.cancel)
                MainActor.assumeIsolated { PlatformBridge.openInBrowser(url) }
            }
        }
    }
}
