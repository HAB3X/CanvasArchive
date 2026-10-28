import Foundation
import CanvasArchiveCore

/// `studio-launch-probe <course id> <studio launch url>` — walks the route a
/// browser takes into Canvas Studio with only an API token:
///   1. `GET /api/v1/courses/:id/external_tools/sessionless_launch?url=…`
///   2. load the one-time launch URL it returns (an auto-submitting LTI form)
///   3. POST that form to Studio and report what Studio hands back.
/// Prints statuses, hosts, form field names and cookie names only — never the
/// token, the launch verifier, signatures or cookie values.
func runStudioLaunchProbe(api: CanvasAPIClient, courseID: String, launchURL: String) async {
    let step1 = CanvasRequest(path: "courses/\(courseID)/external_tools/sessionless_launch",
                              query: [URLQueryItem(name: "url", value: launchURL)])
    let sessionURL: URL
    do {
        let (data, resp) = try await api.data(for: step1)
        print("1. sessionless_launch → \(resp.statusCode)")
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("   body: \(String(decoding: data.prefix(400), as: UTF8.self))"); return
        }
        print("   keys: \(json.keys.sorted())  name: \(json["name"] ?? "-")")
        guard let s = json["url"] as? String, let u = URL(string: s) else { return }
        print("   launch url host+path: \(u.host ?? "?")\(u.path)")
        sessionURL = u
    } catch { print("1. sessionless_launch failed: \(error)"); return }

    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = HTTPCookieStorage()
    config.httpCookieAcceptPolicy = .always
    let session = URLSession(configuration: config)

    guard let (formData, formResp) = try? await session.data(from: sessionURL),
          let formHTTP = formResp as? HTTPURLResponse else { print("2. launch page failed"); return }
    let formHTML = String(decoding: formData, as: UTF8.self)
    print("2. launch page → \(formHTTP.statusCode) \(formHTTP.url?.host ?? "?")\(formHTTP.url?.path ?? "")")
    let action = firstCapture(#"<form[^>]*action="([^"]+)""#, in: formHTML).map(decodeHTMLEntities)
    let fields = allCaptures(#"<input[^>]*name="([^"]+)"[^>]*value="([^"]*)""#, in: formHTML)
    print("   form action: \(action.flatMap { URL(string: $0) }.map { "\($0.host ?? "?")\($0.path)" } ?? "none")")
    print("   form fields: \(fields.map(\.0).sorted())")
    // Values only for the Studio media fields: the rest carry the student's name and email.
    for (name, value) in fields where name.hasPrefix("custom_arc_") || name == "lti_message_type" || name == "lti_version" {
        print("     \(name) = \(decodeHTMLEntities(value))")
    }
    guard let action, let actionURL = URL(string: action) else {
        print("   page head: \(formHTML.prefix(600).replacingOccurrences(of: "\n", with: " "))"); return
    }

    var post = URLRequest(url: actionURL)
    post.httpMethod = "POST"
    post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var body = URLComponents()
    body.queryItems = fields.map { URLQueryItem(name: $0.0, value: decodeHTMLEntities($0.1)) }
    post.httpBody = Data((body.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    guard let (studioData, studioResp) = try? await session.data(for: post),
          let studioHTTP = studioResp as? HTTPURLResponse else { print("3. Studio POST failed"); return }
    let studioHTML = String(decoding: studioData, as: UTF8.self)
    if let dump = ProcessInfo.processInfo.environment["STUDIO_PROBE_DUMP"] {
        try? studioData.write(to: URL(fileURLWithPath: dump))
    }
    print("3. Studio launch → \(studioHTTP.statusCode) \(studioHTTP.url?.host ?? "?")\(studioHTTP.url?.path ?? "")")
    print("   content-type: \(studioHTTP.value(forHTTPHeaderField: "Content-Type") ?? "-")  bytes: \(studioData.count)")
    let cookies = config.httpCookieStorage?.cookies ?? []
    print("   cookies: \(cookies.map { "\($0.domain):\($0.name)" }.sorted())")
    let apiPaths = Set(allCaptures(#"["'(](/api/[A-Za-z0-9_/\-{}:.]+)"#, in: studioHTML).map(\.0)).sorted()
    print("   /api paths mentioned: \(apiPaths.prefix(40))")
    let names = Set(allCaptures(#"\b([A-Za-z_]*(?:[Tt]oken|[Ss]ession|[Dd]ownload|[Mm]edia)[A-Za-z_]*)\b"#,
                                in: studioHTML).map(\.0)).sorted()
    print("   token/session/download/media identifiers: \(names.prefix(60))")
    let scripts = allCaptures(#"<script[^>]*src="([^"]+)""#, in: studioHTML).map(\.0)
    print("   scripts: \(scripts.prefix(10))")

    // 4+: the calls Studio's own player makes (taken from its public JS bundle).
    let finalURL = studioHTTP.url
    let query = finalURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
    print("   final URL query keys: \(query.map(\.name))")
    guard let ltiParams = query.first(where: { $0.name == "lti_params" })?.value,
          let origin = finalURL.flatMap({ URL(string: "https://\($0.host ?? "")") }) else {
        print("   no lti_params on the final URL — stopping"); return
    }
    let mediaID = finalURL?.lastPathComponent ?? ""

    func studioGET(_ path: String, _ items: [URLQueryItem], auth: String?) async -> (Int, [String: Any]?) {
        var c = URLComponents(url: origin.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        c.queryItems = items.isEmpty ? nil : items
        var r = URLRequest(url: c.url!)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue(ltiParams, forHTTPHeaderField: "X-Lti-Params")
        if let auth { r.setValue(auth, forHTTPHeaderField: "Authorization") }
        guard let (d, resp) = try? await session.data(for: r) else { return (-1, nil) }
        return ((resp as? HTTPURLResponse)?.statusCode ?? -1, try? JSONSerialization.jsonObject(with: d) as? [String: Any])
    }
    func shape(_ v: Any?, depth: Int = 0) -> String {
        if let d = v as? [String: Any] {
            guard depth < 3 else { return "{\(d.count) keys}" }
            return "{" + d.keys.sorted().map { "\($0): \(shape(d[$0], depth: depth + 1))" }.joined(separator: ", ") + "}"
        }
        if let a = v as? [Any] { return "[\(a.count)× \(a.first.map { shape($0, depth: depth + 1) } ?? "-")]" }
        if v is String { return "str" }
        return v.map { "\(type(of: $0))" } ?? "nil"
    }

    let (s4, launch) = await studioGET("api/lti/launch_params", [URLQueryItem(name: "lti_params", value: ltiParams)], auth: nil)
    print("4. launch_params → \(s4)  shape: \(shape(launch).prefix(900))")
    let sess = (launch?["session"] as? [String: Any])
    let userID = (sess?["user"] as? [String: Any])?["id"].map { "\($0)" }
    let token = sess?["token"] as? String
    guard let userID, let token else { print("   no session user/token in launch_params"); return }
    let auth = "Bearer user_id=\"\(userID)\", token=\"\(token)\""

    let (s5, persp) = await studioGET("api/media_management/media/\(mediaID)/lti_perspective",
                                      [URLQueryItem(name: "lti_params", value: ltiParams)], auth: auth)
    print("5. lti_perspective → \(s5)  shape: \(shape(persp))")
    guard let pid = persp?["perspective_id"].map({ "\($0)" }) else { return }

    let (s6, p) = await studioGET("api/media_management/perspectives/\(pid)", [], auth: auth)
    print("6. perspective → \(s6)  shape: \(shape(p).prefix(1500))")
    let media = ((p?["perspective"] as? [String: Any])?["media"] as? [String: Any])
    let sources = (media?["sources"] as? [[String: Any]]) ?? []
    for src in sources {
        let u = (src["download_url"] as? String).flatMap(URL.init(string:))
        print("   source keys: \(src.keys.sorted()) metadata: \(shape(src["metadata"])) \((src["metadata"] as? [String: Any]).map { m in m.filter { !($0.value is String) || ($0.value as! String).count < 30 } }.map { "\($0)" } ?? "")")
        print("   source: definition=\(src["definition"] ?? "-") height=\(src["height"] ?? "-") size=\(src["size"] ?? "-") type=\(src["mime_type"] ?? src["content_type"] ?? "-") download host=\(u?.host ?? "-")")
    }
    print("   media keys: \(media?.keys.sorted() ?? [])")
    print("   media title: \(media?["title"] ?? "-")")
    if let first = sources.first, let u = (first["download_url"] as? String).flatMap(URL.init(string:)) {
        var head = URLRequest(url: u); head.httpMethod = "HEAD"
        if let (_, r) = try? await URLSession.shared.data(for: head), let h = r as? HTTPURLResponse {
            print("7. download HEAD (no auth) → \(h.statusCode) type=\(h.value(forHTTPHeaderField: "Content-Type") ?? "-") length=\(h.value(forHTTPHeaderField: "Content-Length") ?? "-")")
        }
    }
}

private func firstCapture(_ pattern: String, in s: String) -> String? {
    allCaptures(pattern, in: s).first?.0
}

private func allCaptures(_ pattern: String, in s: String) -> [(String, String)] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    let ns = s as NSString
    return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
        let a = ns.substring(with: m.range(at: 1))
        let b = m.numberOfRanges > 2 && m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ""
        return (a, b)
    }
}

private func decodeHTMLEntities(_ s: String) -> String {
    s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
}
