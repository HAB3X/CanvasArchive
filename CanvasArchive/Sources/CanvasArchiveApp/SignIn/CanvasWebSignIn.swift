//
//  CanvasWebSignIn.swift
//  CanvasArchiveApp
//
//  Signing in to Canvas the way you do in a browser: the school's own Canvas
//  login (single sign-on included) in a web view. Once it lands on a signed-in
//  Canvas page, the session cookies are checked with one API call and handed
//  over to be kept in the Keychain. Nobody copies a cookie by hand.
//

import SwiftUI
import WebKit

@MainActor
@Observable
final class CanvasWebSignIn: NSObject, WKNavigationDelegate {

    enum Status: Equatable {
        case loading
        case waitingForYou
        case checking
        case cantReachCanvas(String)
        case signedIn

        var text: String {
            switch self {
            case .loading: "Opening your school's Canvas sign-in…"
            case .waitingForYou: "Sign in the way you always do. This closes by itself once Canvas opens."
            case .checking: "Checking with Canvas…"
            case .cantReachCanvas(let why): "Couldn't reach Canvas: \(why)"
            case .signedIn: "You're signed in."
            }
        }
    }

    private(set) var status: Status = .loading
    let webView: WKWebView
    /// Called once, with the `Cookie` header Canvas accepted.
    var onSignedIn: ((String) -> Void)?

    private let baseURL: URL
    private var refusedHeader: String?   // don't re-ask Canvas about the same cookies
    private var isChecking = false

    init(baseURL: URL) {
        let configuration = WKWebViewConfiguration()
        // A fresh, throwaway browser: nothing from Safari, nothing left behind.
        configuration.websiteDataStore = .nonPersistent()
        // Some single sign-on pages refuse browsers they don't recognise; this
        // makes the view identify as the Safari it is built on.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        webView = WKWebView(frame: .zero, configuration: configuration)
        self.baseURL = baseURL
        super.init()
        webView.navigationDelegate = self
        webView.load(URLRequest(url: baseURL.appending(path: "login")))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { await checkForSession() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        status = .cantReachCanvas(error.localizedDescription)
    }

    private func checkForSession() async {
        guard !isChecking, status != .signedIn, let host = baseURL.host() else { return }
        guard CanvasSignInCookies.isSignedInPage(webView.url, canvasHost: host) else {
            status = .waitingForYou
            return
        }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard let header = CanvasSignInCookies.cookieHeader(from: cookies, canvasHost: host),
              header != refusedHeader else {
            status = .waitingForYou
            return
        }
        isChecking = true
        status = .checking
        defer { isChecking = false }
        do {
            if try await Self.canvasAccepts(cookieHeader: header, baseURL: baseURL) {
                status = .signedIn
                onSignedIn?(header)
            } else {
                refusedHeader = header
                status = .waitingForYou
            }
        } catch {
            status = .cantReachCanvas(error.localizedDescription)
        }
    }

    /// True when Canvas accepts the session, false when it refuses it; throws
    /// when Canvas can't be reached, which says nothing about the session.
    nonisolated static func canvasAccepts(cookieHeader: String, baseURL: URL) async throws -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "api/v1/users/self"))
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: return true
        case 401, 403: return false
        default: throw URLError(.badServerResponse)
        }
    }
}

// MARK: - Views

#if os(macOS)
private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#else
private struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif

/// The sign-in page with a status line. `keep` stores the session (and
/// anything else that has to happen first); an error it throws is shown.
struct CanvasSignInPanel: View {
    let keep: (String) async throws -> Void
    var otherWays: (() -> Void)?

    @State private var model: CanvasWebSignIn
    @State private var keepError: String?

    init(baseURL: URL, keep: @escaping (String) async throws -> Void, otherWays: (() -> Void)? = nil) {
        self.keep = keep
        self.otherWays = otherWays
        _model = State(initialValue: CanvasWebSignIn(baseURL: baseURL))
    }

    var body: some View {
        VStack(spacing: 0) {
            WebViewHost(webView: model.webView)
                .frame(minHeight: 460)
            Divider()
            HStack(spacing: Spacing.m) {
                if model.status == .checking || model.status == .loading {
                    ProgressView().controlSize(.small)
                }
                Text(keepError ?? model.status.text)
                    .font(.callout)
                    .foregroundStyle(keepError == nil ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if let otherWays {
                    Button("Sign in another way…", action: otherWays)
                }
            }
            .padding(Spacing.m)
        }
        .onAppear {
            model.onSignedIn = { header in
                Task {
                    do { try await keep(header) }
                    catch { keepError = error.localizedDescription }
                }
            }
        }
    }
}

/// "Sign in again" for an archive that already exists.
struct CanvasSignInSheet: View {
    let baseURL: URL
    var otherWays: (() -> Void)?

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            CanvasSignInPanel(baseURL: baseURL, keep: { header in
                try env.signIn(rawCookieHeader: header, csrfToken: nil, baseURL: baseURL, requireBiometrics: false)
                dismiss()
            }, otherWays: otherWays.map { action in { dismiss(); action() } })
            .navigationTitle("Sign in to Canvas")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .frame(minWidth: 760, minHeight: 640)
    }
}
