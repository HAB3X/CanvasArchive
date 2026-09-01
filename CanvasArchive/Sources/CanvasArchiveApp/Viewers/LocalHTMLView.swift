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
//  mode, since we cannot edit the archived HTML to add a `<link>`.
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

    var body: some View {
        switch source {
        case .none:
            EmptyStateView(title: "Not Downloaded",
                           message: "This content has not been localized yet. Run a sync to make it available offline.",
                           systemImage: "arrow.down.doc")
        default:
            WebView(source: source, readAccessRoot: readAccessRoot)
                .ignoresSafeArea(edges: .bottom)
        }
    }
}

// MARK: - Representable

private struct WebView: HTMLPlatformViewRepresentable {
    let source: LocalHTMLView.Source
    let readAccessRoot: URL?

    func makeCoordinator() -> Coordinator { Coordinator() }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeWebView(context) }
    func updateNSView(_ webView: WKWebView, context: Context) { reload(webView, context) }
    #else
    func makeUIView(context: Context) -> WKWebView { makeWebView(context) }
    func updateUIView(_ webView: WKWebView, context: Context) { reload(webView, context) }
    #endif

    // MARK: Build

    private func makeWebView(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.addUserScript(Self.readabilityStyleScript)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        #if os(iOS)
        webView.scrollView.keyboardDismissMode = .interactive
        webView.isOpaque = false
        #endif
        return webView
    }

    private func reload(_ webView: WKWebView, _ context: Context) {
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

    // MARK: Coordinator

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedKey: String?

        /// WebKit invokes navigation-delegate callbacks on the main thread, so
        /// `MainActor.assumeIsolated` is sound here (the method itself cannot be
        /// `@MainActor` — it satisfies a `nonisolated` protocol requirement).
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel); return
            }
            switch url.scheme?.lowercased() {
            case "file", "about", nil:
                decisionHandler(.allow)
            default:
                decisionHandler(.cancel)
                MainActor.assumeIsolated { PlatformBridge.openInBrowser(url) }
            }
        }
    }
}
