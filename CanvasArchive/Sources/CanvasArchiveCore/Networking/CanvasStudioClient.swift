import Foundation

// =============================================================================
// CanvasStudioClient.swift
//
// Resolves a Canvas Studio embed to its downloadable renditions, with only the
// student's Canvas credential. Studio is a separate Instructure service; Canvas
// itself never exposes Studio media (`media_attachments/:id/info` and friends
// are session-only routes that refuse API tokens — canvas-lms
// `lib/authentication_methods.rb`). The route that works is the one a browser
// takes, verified live against griffith-prod.instructuremedia.com (2026-10-28):
//
//   1. Canvas  GET /api/v1/courses/:id/external_tools/sessionless_launch?url=<launch>
//              → { url } — a one-time page holding a signed LTI 1.1 form
//   2. Canvas  GET <that url>               → <form action=<studio>/lti/launch> + inputs
//   3. Studio  POST /lti/launch             → redirect to /lti-app/…?lti_params=<P>
//   4. Studio  GET /api/lti/launch_params?lti_params=P → { session: { user: {id}, token } }
//   5. Studio  GET /api/media_management/media/:mediaId/lti_perspective → { perspective_id }
//   6. Studio  GET /api/media_management/perspectives/:pid
//              → { perspective: { media: { id, title, sources: [{ definition, download_url,
//                  mime_type, metadata: { height } }] } } }
//   7. Studio  GET /api/media_management/media/:media.id/caption_files
//              → { caption_files: [{ url, srclang, label, subtitle_format, status }] }
//              (verified 2026-10-29: `url` is Studio-relative and needs no credential)
//
// Steps 4–6 send `Authorization: Bearer user_id="…", token="…"` and
// `X-Lti-Params: P`, exactly as Studio's own player does (its public JS bundle,
// `buildAuthHeader` / `buildHeaders`). `download_url` is a signed CDN URL that
// needs no credential.
// =============================================================================

public struct StudioVideo: Sendable, Equatable {
    public var title: String?
    public var sources: [StudioMediaSource]
    /// The video's caption tracks, or why Studio wouldn't list them.
    public var captions: Result<[StudioCaption], StudioError>
    /// Studio's audio-only rendition, when it has one.
    public var audioURL: URL?
}

/// One caption track of a Studio video.
public struct StudioCaption: Sendable, Equatable {
    /// BCP 47 language code ("en").
    public var language: String
    /// Studio's name for the track ("English").
    public var label: String
    /// "srt" or "vtt".
    public var format: String
    public var url: URL
}

public enum StudioError: Error, Sendable, Equatable {
    /// Canvas refused to launch the Studio tool for this course (status).
    case launchRefused(Int)
    /// A step's response was not the shape Studio's own player expects.
    case unexpectedResponse(step: String)
    /// Studio answered a step with a non-2xx status.
    case studioRefused(step: String, status: Int)
    /// The video exists but Studio offers no downloadable rendition.
    case noDownloadableSource
    /// Studio offered the video but fetching the file failed.
    case downloadFailed(String)
    /// Studio download is turned off in the archive's media settings.
    case disabled
    /// The embed names no Studio media or Canvas file, so there is nothing to fetch.
    case noMediaID

    public var message: String {
        switch self {
        case .launchRefused(let s):
            "Canvas wouldn't open Canvas Studio for this course (HTTP \(s)), so the video couldn't be saved."
        case .unexpectedResponse(let step):
            "Canvas Studio answered in an unexpected way (\(step)), so the video couldn't be saved."
        case .studioRefused(let step, let s):
            "Canvas Studio refused the request (\(step), HTTP \(s)), so the video couldn't be saved."
        case .noDownloadableSource:
            "Canvas Studio has no downloadable copy of this video (the owner may have disabled saving)."
        case .downloadFailed(let why):
            "Downloading this Canvas Studio video failed (\(why)); the next sync will retry it."
        case .disabled:
            "Canvas Studio download is turned off in Settings ▸ Media."
        case .noMediaID:
            "This embed doesn't name a Canvas Studio video or Canvas file, so it can't be saved offline."
        }
    }
}

public struct CanvasStudioClient: Sendable {

    public typealias HTTP = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let api: any CanvasAPIProviding
    private let http: HTTP

    /// `http` carries every request after step 1; none of them may carry the
    /// Canvas credential, so it must not be the Canvas client's session.
    public init(api: any CanvasAPIProviding, http: @escaping HTTP = CanvasStudioClient.plainHTTP) {
        self.api = api
        self.http = http
    }

    public static let plainHTTP: HTTP = { request in
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CanvasAPIError.transport(underlying: "non-HTTP response from \(request.url?.host ?? "?")")
        }
        return (data, http)
    }

    /// The renditions of the Studio video behind `launchURL` (the
    /// `*.instructuremedia.com/lti/launch?custom_arc_media_id=…` URL), opened
    /// in the context of `courseID`.
    public func video(courseID: Int, launchURL: URL) async throws -> StudioVideo {
        let session = try await openSession(courseID: courseID, launchURL: launchURL)
        let mediaID = session.landedPath.split(separator: "/").last.map(String.init) ?? ""
        let perspective = try await session.api.get("api/media_management/media/\(mediaID)/lti_perspective",
                                                    step: "perspective lookup",
                                                    query: [URLQueryItem(name: "lti_params", value: session.api.ltiParams)],
                                                    auth: session.auth)
        guard let perspectiveID = perspective["perspective_id"].map({ "\($0)" }) else {
            throw StudioError.unexpectedResponse(step: "perspective lookup")
        }
        return try await video(perspectiveID: perspectiveID, in: session)
    }

    /// The renditions of a Studio perspective, as named in a Studio player link
    /// (`…/lti-app/bare-embed/perspective/<id>`). The session comes from
    /// launching Studio itself in `courseID`.
    public func video(perspectiveID: String, courseID: Int, studioHost: String) async throws -> StudioVideo {
        guard let launch = URL(string: "https://\(studioHost)/lti/launch") else {
            throw StudioError.unexpectedResponse(step: "studio host")
        }
        let session = try await openSession(courseID: courseID, launchURL: launch)
        return try await video(perspectiveID: perspectiveID, in: session)
    }

    private func video(perspectiveID: String, in session: StudioSession) async throws -> StudioVideo {
        let detail = try await session.api.get("api/media_management/perspectives/\(perspectiveID)",
                                               step: "perspective", auth: session.auth)
        let media = (detail["perspective"] as? [String: Any])?["media"] as? [String: Any]
        let sources = StudioMediaSources.extract(perspectiveSources: media?["sources"])
        guard !sources.isEmpty else { throw StudioError.noDownloadableSource }
        let captions: Result<[StudioCaption], StudioError>
        if let mediaID = media?["id"].map({ "\($0)" }) {
            do {
                let list = try await session.api.get("api/media_management/media/\(mediaID)/caption_files",
                                                     step: "caption list", auth: session.auth)
                captions = .success(Self.captions(in: list, origin: session.api.origin))
            } catch let error as StudioError {
                captions = .failure(error)
            } catch {
                captions = .failure(.downloadFailed("caption list: \(error.localizedDescription)"))
            }
        } else {
            captions = .failure(.unexpectedResponse(step: "perspective media id"))
        }
        return StudioVideo(title: media?["title"] as? String, sources: sources, captions: captions,
                           audioURL: StudioMediaSources.audio(perspectiveSources: media?["sources"]))
    }

    /// The finished tracks in a `caption_files` answer, with absolute URLs.
    static func captions(in list: [String: Any], origin: String) -> [StudioCaption] {
        ((list["caption_files"] as? [[String: Any]]) ?? []).compactMap { file in
            guard (file["status"] as? String).map({ $0 != "failed" && $0 != "processing" }) ?? true,
                  file["is_empty"].map({ "\($0)" }) != "1",
                  let path = file["url"] as? String,
                  let url = URL(string: path.hasPrefix("http") ? path : origin + path) else { return nil }
            let language = (file["srclang"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "und"
            return StudioCaption(language: language,
                                 label: (file["label"] as? String) ?? language,
                                 format: ((file["subtitle_format"] as? String) ?? "srt").lowercased(),
                                 url: url)
        }
    }

    /// The text of a caption file. Like `download_url`, it needs no credential.
    public static func captionText(_ url: URL) async throws -> String {
        let (data, response) = try await URLSession(configuration: .ephemeral).data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw StudioError.downloadFailed("captions: HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private struct StudioSession {
        let api: StudioAPI
        let auth: String
        /// Path Studio's launch landed on (`/lti-app/bare-embed/<mediaId>` for a media launch).
        let landedPath: String
    }

    /// Steps 1–4: launch Studio through Canvas and open a Studio API session.
    private func openSession(courseID: Int, launchURL: URL) async throws -> StudioSession {
        // 1–2. The signed LTI form. Some schools refuse the one-time launch to a
        // browser sign-in (Canvas wants an access token for it); the tool page
        // a browser opens when the student clicks the video carries the same form.
        let form: LTIForm
        do {
            form = try await oneTimeLaunchForm(courseID: courseID, launchURL: launchURL)
        } catch let refused as StudioError {
            form = try await toolPageForm(courseID: courseID, launchURL: launchURL, after: refused)
        }

        // 3. Post it to Studio; the redirect target carries `lti_params`.
        var post = URLRequest(url: form.action)
        post.httpMethod = "POST"
        post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        post.httpBody = Data(Self.formEncode(form.fields).utf8)
        let (_, landed) = try await http(post)
        guard (200..<300).contains(landed.statusCode) else {
            throw StudioError.studioRefused(step: "launch", status: landed.statusCode)
        }
        guard let landedURL = landed.url,
              let ltiParams = URLComponents(url: landedURL, resolvingAgainstBaseURL: false)?
                  .queryItems?.first(where: { $0.name == "lti_params" })?.value,
              let host = landedURL.host else {
            throw StudioError.unexpectedResponse(step: "launch redirect")
        }
        let studio = StudioAPI(origin: "https://\(host)", ltiParams: ltiParams, http: http)

        // 4. Studio session for this launch.
        let launch = try await studio.get("api/lti/launch_params", step: "launch params",
                                          query: [URLQueryItem(name: "lti_params", value: ltiParams)])
        let session = launch["session"] as? [String: Any]
        guard let userID = (session?["user"] as? [String: Any])?["id"].map({ "\($0)" }),
              let token = session?["token"] as? String else {
            throw StudioError.unexpectedResponse(step: "launch params session")
        }
        return StudioSession(api: studio, auth: "Bearer user_id=\"\(userID)\", token=\"\(token)\"",
                             landedPath: landedURL.path)
    }

    /// Streams a rendition's signed `download_url` to `dest` without buffering
    /// the whole video in memory. Sends no credential: the URL is self-signed.
    /// A download that was cut off continues where it stopped.
    public static func download(_ url: URL, to dest: URL) async throws {
        do {
            try await ResumableDownload.download(url, to: dest)
        } catch ResumableDownload.Failure.http(let status) {
            throw StudioError.downloadFailed("HTTP \(status)")
        }
    }

    private func oneTimeLaunchForm(courseID: Int, launchURL: URL) async throws -> LTIForm {
        let launchJSON: Data, launchResp: HTTPURLResponse
        do {
            (launchJSON, launchResp) = try await api.data(for: CanvasRequest(
                path: "courses/\(courseID)/external_tools/sessionless_launch",
                query: [URLQueryItem(name: "url", value: launchURL.absoluteString)]))
        } catch CanvasAPIError.http(let status, _, _) {
            throw StudioError.launchRefused(status)
        }
        guard (200..<300).contains(launchResp.statusCode) else { throw StudioError.launchRefused(launchResp.statusCode) }
        guard let oneTime = (Self.object(launchJSON)?["url"] as? String).flatMap(URL.init(string:)) else {
            throw StudioError.unexpectedResponse(step: "sessionless launch")
        }
        let (formData, formResp) = try await http(URLRequest(url: oneTime))
        guard (200..<300).contains(formResp.statusCode) else {
            throw StudioError.studioRefused(step: "launch page", status: formResp.statusCode)
        }
        guard let form = Self.ltiForm(in: String(decoding: formData, as: UTF8.self)) else {
            throw StudioError.unexpectedResponse(step: "launch form")
        }
        return form
    }

    /// The backup route: the Canvas page that hosts the tool, fetched with
    /// the student's sign-in. A refusal here reports the first refusal too.
    private func toolPageForm(courseID: Int, launchURL: URL, after refused: StudioError) async throws -> LTIForm {
        var page = URLComponents(url: api.environment.baseURL, resolvingAgainstBaseURL: false)
        page?.path = "/courses/\(courseID)/external_tools/retrieve"
        page?.queryItems = [URLQueryItem(name: "url", value: launchURL.absoluteString),
                            URLQueryItem(name: "display", value: "borderless")]
        guard let pageURL = page?.url else { throw refused }
        let (html, response) = try await api.data(for: CanvasRequest(absoluteURL: pageURL))
        guard (200..<300).contains(response.statusCode),
              let form = Self.ltiForm(in: String(decoding: html, as: UTF8.self)) else { throw refused }
        return form
    }

    // MARK: - Helpers

    private struct StudioAPI {
        let origin: String
        let ltiParams: String
        let http: HTTP

        func get(_ path: String, step: String, query: [URLQueryItem] = [],
                 auth: String? = nil) async throws -> [String: Any] {
            guard var c = URLComponents(string: "\(origin)/\(path)") else {
                throw StudioError.unexpectedResponse(step: step)
            }
            if !query.isEmpty { c.queryItems = query }
            guard let url = c.url else { throw StudioError.unexpectedResponse(step: step) }
            var r = URLRequest(url: url)
            r.setValue("application/json", forHTTPHeaderField: "Accept")
            r.setValue(ltiParams, forHTTPHeaderField: "X-Lti-Params")
            if let auth { r.setValue(auth, forHTTPHeaderField: "Authorization") }
            let (data, resp) = try await http(r)
            guard (200..<300).contains(resp.statusCode) else {
                throw StudioError.studioRefused(step: step, status: resp.statusCode)
            }
            guard let obj = CanvasStudioClient.object(data) else { throw StudioError.unexpectedResponse(step: step) }
            return obj
        }
    }

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    struct LTIForm: Equatable {
        var action: URL
        var fields: [(String, String)]
        static func == (a: LTIForm, b: LTIForm) -> Bool {
            a.action == b.action && a.fields.elementsEqual(b.fields, by: { $0 == $1 })
        }
    }

    /// The `<form action>` and its `<input name value>` pairs, entities decoded.
    static func ltiForm(in html: String) -> LTIForm? {
        let tags = HTMLParsing.scanTags(in: html)
        guard let action = tags.first(where: { $0.name == "form" && !$0.isEndTag })?.attr("action")
                .map(HTMLParsing.decodeEntities).flatMap(URL.init(string:)) else { return nil }
        let fields: [(String, String)] = tags.compactMap { tag in
            guard tag.name == "input", let name = tag.attr("name") else { return nil }
            return (HTMLParsing.decodeEntities(name), HTMLParsing.decodeEntities(tag.attr("value") ?? ""))
        }
        return fields.isEmpty ? nil : LTIForm(action: action, fields: fields)
    }

    /// `application/x-www-form-urlencoded`: the OAuth signature is computed over
    /// the decoded values, so every reserved character must be escaped.
    static func formEncode(_ fields: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        return fields.map { "\(enc($0.0))=\(enc($0.1))" }.joined(separator: "&")
    }
}
