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
//  2. **Offline and isolated.** A content rule list blocks every load that is
//     not `file:`/`about:`/`data:`/`blob:`, so an archived page can never reach
//     the network, and the web view keeps no cookies or cache between pages.
//     JavaScript stays enabled (KaTeX / MathJax in `vendor/` need it). A web
//     link opens the system browser only when the user clicks it; any other
//     remote navigation (an iframe, a redirect) is silently cancelled.
//
//  3. **Files open in the app.** Clicking a link to an archived file that is
//     not a page (PDF, Word, PowerPoint, image, video …) opens it in
//     `LocalFileViewer`, where it can also be saved elsewhere.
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
    @State private var openedFile: OpenedFile?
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
                    findProxy: findProxy,
                    onOpenFile: { openedFile = OpenedFile(url: $0) })
                // Respects the bottom safe area: the module pager's Previous/Next
                // bar is a bottom inset, and a page laid out under it could
                // never scroll its last part into view.
                .sheet(item: $openedFile) { LocalFileViewer(url: $0.url) }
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
    let onOpenFile: @MainActor (URL) -> Void

    #if os(macOS)
    @AppStorage("app.appearance") private var appearanceRaw = AppAppearance.system.rawValue
    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .system }
    #endif

    func makeCoordinator() -> Coordinator { Coordinator(onOpenFile: onOpenFile) }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeWebView(context) }
    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onOpenFile = onOpenFile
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
        context.coordinator.onOpenFile = onOpenFile
        reload(webView, context)
        applyReaderStyle(webView, context)
    }
    #endif

    // MARK: Build

    private func makeWebView(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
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

        // Nothing loads until the network block is in place.
        guard context.coordinator.offlineRulesInstalled else {
            let source = source, root = readAccessRoot
            Task { @MainActor in
                do {
                    let rules = try await OfflineContentRules.compiled()
                    webView.configuration.userContentController.add(rules)
                    context.coordinator.offlineRulesInstalled = true
                    Self.load(source, readAccessRoot: root, into: webView)
                } catch {
                    webView.loadHTMLString(Self.wrap("<p>This page can't be shown: the offline "
                        + "network block could not be set up (\(HTMLParsing.encodeText("\(error)"))).</p>"),
                        baseURL: nil)
                }
            }
            return
        }
        Self.load(source, readAccessRoot: readAccessRoot, into: webView)
    }

    private static func load(_ source: LocalHTMLView.Source, readAccessRoot: URL?, into webView: WKWebView) {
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
        var offlineRulesInstalled = false
        var onOpenFile: @MainActor (URL) -> Void

        init(onOpenFile: @escaping @MainActor (URL) -> Void) {
            self.onOpenFile = onOpenFile
        }

        /// Pages keep browsing in place; any other archived file opens in the
        /// in-app file viewer.
        private static let pageExtensions: Set<String> = ["html", "htm", "xhtml"]

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !readerStyleJS.isEmpty else { return }
            appliedReaderStyleJS = readerStyleJS
            webView.evaluateJavaScript(readerStyleJS, completionHandler: nil)
        }

        /// WebKit invokes navigation-delegate callbacks on the main thread, so
        /// `MainActor.assumeIsolated` is sound here (the method itself cannot be
        /// `@MainActor` — it satisfies a `nonisolated` protocol requirement).
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel); return
            }
            let clicked = navigationAction.navigationType == .linkActivated
                && navigationAction.targetFrame?.isMainFrame != false
            switch url.scheme?.lowercased() {
            case "file":
                var isDir: ObjCBool = false
                let isFile = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
                if clicked, isFile, !Self.pageExtensions.contains(url.pathExtension.lowercased()) {
                    decisionHandler(.cancel)
                    MainActor.assumeIsolated { onOpenFile(url) }
                    return
                }
                decisionHandler(.allow)
            case "about", "data", "blob", nil:
                decisionHandler(.allow)
            default:
                // Remote: only a link the user clicked leaves the app, in their browser.
                decisionHandler(.cancel)
                if clicked { MainActor.assumeIsolated { PlatformBridge.openInBrowser(url) } }
            }
        }
    }
}

/// The content rule list that keeps archived pages offline: block every load,
/// then allow only local schemes.
@MainActor
enum OfflineContentRules {
    private static var cached: WKContentRuleList?

    /// One allow rule per scheme: WebKit's `url-filter` has no `|` alternation.
    static let json = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^file:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}}]
    """

    static func compiled() async throws -> WKContentRuleList {
        if let cached { return cached }
        guard let store = WKContentRuleListStore.default() else {
            throw CocoaError(.featureUnsupported)
        }
        let list = try await store.compileContentRuleList(forIdentifier: "canvasarchive.offline",
                                                          encodedContentRuleList: json)
        guard let list else { throw CocoaError(.featureUnsupported) }
        cached = list
        return list
    }
}
