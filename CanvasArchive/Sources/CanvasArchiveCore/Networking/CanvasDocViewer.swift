import Foundation

// =============================================================================
// CanvasDocViewer.swift
//
// Fetches the marked-up copy of a submitted file: the student's document with
// the marker's DocViewer annotations drawn on it, as a PDF. It usually exists
// nowhere else.
//
// Route (verified at Griffith 2026-10-28; same as the MIT-licensed
// Canvas_Downloader in ../Ref):
//   1. Canvas  GET <attachment.preview_url>  (`/api/v1/canvadoc_session?blob=…`,
//              which accepts an API token) → redirects to a viewing session
//              `https://canvadocs-*.instructure.com/1/sessions/<session>/view`
//   2. DocViewer POST <session>/annotated.pdf            (asks for the PDF)
//   3. DocViewer GET  <session>/annotated.pdf/is_ready   → {"ready": true}
//   4. DocViewer GET  <session>/annotated.pdf            → the PDF
// Steps 2–4 need no Canvas credential: the session id authorises them.
// =============================================================================

public enum DocViewerError: Error, Sendable, Equatable {
    case noSession
    case notReady
    case unexpectedResponse(String)
}

public struct CanvasDocViewer: Sendable {

    private let api: any CanvasAPIProviding
    private let http: CanvasStudioClient.HTTP
    private let pollInterval: Duration
    private let maxPolls: Int

    public init(api: any CanvasAPIProviding,
                http: @escaping CanvasStudioClient.HTTP = CanvasStudioClient.plainHTTP,
                pollInterval: Duration = .seconds(1),
                maxPolls: Int = 30) {
        self.api = api
        self.http = http
        self.pollInterval = pollInterval
        self.maxPolls = maxPolls
    }

    /// Whether the marker drew anything on the file behind `previewURL` (an
    /// attachment's `preview_url`). `GET <session>/annotations` answers
    /// `{"data": [...]}`; an unmarked file has an empty list, and its
    /// "annotated" PDF would only duplicate the student's own file.
    public func hasAnnotations(previewURL: String) async throws -> Bool {
        let session = try await openSession(previewURL: previewURL)
        let (data, resp) = try await http(URLRequest(url: session.appendingPathComponent("annotations")))
        guard (200..<300).contains(resp.statusCode),
              let list = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["data"] as? [Any] else {
            throw DocViewerError.unexpectedResponse("annotations: HTTP \(resp.statusCode)")
        }
        return !list.isEmpty
    }

    /// The annotated PDF for the file behind `previewURL`.
    public func annotatedPDF(previewURL: String) async throws -> Data {
        let session = try await openSession(previewURL: previewURL)
        let pdf = session.appendingPathComponent("annotated.pdf")
        var request = URLRequest(url: pdf)
        request.httpMethod = "POST"
        let (_, started) = try await http(request)
        guard (200..<300).contains(started.statusCode) else {
            throw DocViewerError.unexpectedResponse("annotated.pdf request: HTTP \(started.statusCode)")
        }

        for _ in 0..<maxPolls {
            let (data, resp) = try await http(URLRequest(url: pdf.appendingPathComponent("is_ready")))
            if (200..<300).contains(resp.statusCode),
               ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["ready"] as? Bool == true {
                let (bytes, done) = try await http(URLRequest(url: pdf))
                guard (200..<300).contains(done.statusCode), bytes.starts(with: Data("%PDF".utf8)) else {
                    throw DocViewerError.unexpectedResponse("annotated.pdf: HTTP \(done.statusCode)")
                }
                return bytes
            }
            try await Task.sleep(for: pollInterval)
        }
        throw DocViewerError.notReady
    }

    /// Step 1: the DocViewer session Canvas redirects `previewURL` to.
    private func openSession(previewURL: String) async throws -> URL {
        guard let url = Self.absolute(previewURL, base: api.environment.baseURL) else {
            throw DocViewerError.unexpectedResponse("preview URL")
        }
        let (_, landed) = try await api.data(for: CanvasRequest(absoluteURL: url))
        guard let session = landed.url.flatMap(Self.sessionURL(from:)) else { throw DocViewerError.noSession }
        return session
    }

    /// `preview_url` comes Canvas-relative (`/api/v1/canvadoc_session?blob=…`).
    public static func absolute(_ previewURL: String, base: URL) -> URL? {
        URL(string: previewURL, relativeTo: base)?.absoluteURL
    }

    /// `https://<docviewer>/1/sessions/<id>` from wherever the preview landed
    /// (`…/sessions/<id>/view?…`).
    static func sessionURL(from landed: URL) -> URL? {
        let parts = landed.pathComponents
        guard let i = parts.firstIndex(of: "sessions"), i + 1 < parts.count,
              var c = URLComponents(url: landed, resolvingAgainstBaseURL: false) else { return nil }
        c.path = parts[...(i + 1)].joined(separator: "/").replacingOccurrences(of: "//", with: "/")
        c.query = nil
        c.fragment = nil
        return c.url
    }
}
