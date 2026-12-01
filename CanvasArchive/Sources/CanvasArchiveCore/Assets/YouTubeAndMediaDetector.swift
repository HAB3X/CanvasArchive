import Foundation

// =============================================================================
// YouTubeAndMediaDetector.swift
//
// Finds the *embeds* in a Canvas body that the attribute rewriter cannot
// handle on its own — the ones that need the whole element swapped, not just a
// URL repointed — and classifies each so the pipeline can apply the user's
// media policy.
//
// Four buckets:
//
//   .youTube        youtube.com/watch?v=, /embed/, youtu.be/, youtube-nocookie
//   .canvasMedia    Canvas' own media: /media_objects/, /media_attachments,
//                   *.instructuremedia.com, an <iframe> carrying data-media-id
//   .externalLTI    a vendor-hosted stream/tool we can card + shortcut
//                   (Panopto, Vimeo, Gradescope, Perusall, Zoom, Ed, …)
//   .drmOrUnknown   an adaptive/protected stream (.m3u8/.mpd, blob:, a widevine
//                   player) or an <iframe> we cannot attribute at all
//
// Each `Match` carries the source range of the *entire element* (start tag
// through matching close tag) so the caller can splice a `<video>`, a fallback
// link, or a placeholder card over it without disturbing the rest of the body.
//
// Detection only — no rewriting, no policy. `Sendable`.
// =============================================================================

// MARK: - YouTubeAndMediaDetector

public struct YouTubeAndMediaDetector: Sendable {

    public enum Classification: Sendable, Equatable {
        case youTube(videoID: String, startSeconds: Int?)
        case canvasMedia(mediaID: String?)
        case externalLTI(vendor: ExternalVendor)
        case drmOrUnknown(reason: String)
    }

    public struct Match: Sendable {
        public var classification: Classification
        /// A browser-openable URL for the thing (canonical watch/viewer URL).
        public var url: String
        /// The full element span in the source string.
        public var range: Range<String.Index>
        /// `"iframe"`, `"video"`, `"audio"`, `"object"`, `"a"`.
        public var tagName: String
        /// Best-effort human label (title attr, link text-ish, or vendor name).
        public var title: String?
        /// Canvas Studio embeds carry `custom_arc_display_download=true` when the
        /// content owner has enabled downloading. Only then does the pipeline
        /// try to pull the `.mp4` into the archive (and still only if the media
        /// preference asks for localization).
        public var downloadPermitted: Bool = false
        /// The raw `custom_arc_media_id` of a Canvas Studio embed, kept verbatim.
        public var studioMediaID: String? = nil
        /// The Studio LTI launch (`*.instructuremedia.com/lti/launch?…`), unwrapped
        /// from any `external_tools/retrieve?url=` wrapper; what
        /// `CanvasStudioClient` opens to reach the video's renditions.
        public var studioLaunchURL: URL? = nil
    }

    public let canvasHost: String?

    public init(canvasHost: String?) {
        self.canvasHost = canvasHost?.lowercased()
    }

    // MARK: Scan

    public func matches(in html: String) -> [Match] {
        var out: [Match] = []
        let tags = HTMLParsing.scanTags(in: html)

        for tag in tags where !tag.isEndTag {
            switch tag.name {
            case "iframe", "embed":
                if let m = classifyFramed(tag, in: html) { out.append(m) }
            case "video", "audio":
                if let m = classifyMediaElement(tag, in: html) { out.append(m) }
            case "object":
                if let src = tag.attr("data"), let m = classifyByURL(src, tag: tag, in: html) { out.append(m) }
            case "a":
                if let href = tag.attr("href"),
                   let cls = youTubeClassification(for: href) {
                    let range = HTMLParsing.elementRange(in: html, openTag: tag)
                    out.append(Match(classification: cls,
                                     url: canonicalYouTubeURL(cls),
                                     range: range,
                                     tagName: "a",
                                     title: tag.attr("title")))
                }
            default:
                break
            }
        }
        return out
    }

    // MARK: - <iframe> / <embed>

    /// Frames Canvas itself injects that are not content: blank frames, the SSO
    /// post-message forwarder, and document-preview (canvadoc) sessions.
    static func isPageChrome(_ src: String) -> Bool {
        let low = src.trimmingCharacters(in: .whitespaces).lowercased()
        if low.isEmpty || low.hasPrefix("about:") || low.hasPrefix("javascript:") || low.hasPrefix("data:") {
            return true
        }
        let host = URLComponents(string: src)?.host?.lowercased() ?? ""
        if host == "sso.canvaslms.com" || host.hasSuffix(".sso.canvaslms.com") { return true }
        return low.contains("canvadoc_session") || low.contains("/api/v1/canvadoc")
    }

    private func classifyFramed(_ tag: HTMLParsing.Tag, in html: String) -> Match? {
        if let s = tag.attr("src"), Self.isPageChrome(s), tag.attr("data-media-id") == nil {
            return nil
        }
        guard let src = tag.attr("src"), !src.isEmpty else {
            // Canvas sometimes emits an iframe with only data-media-id.
            if let mid = tag.attr("data-media-id") {
                let range = HTMLParsing.elementRange(in: html, openTag: tag)
                return Match(classification: .canvasMedia(mediaID: mid),
                             url: "",
                             range: range,
                             tagName: tag.name,
                             title: tag.attr("title"))
            }
            return nil
        }
        // A frame the link pass pointed at a saved video (a Canvas upload),
        // with or without Canvas' media id.
        if let mid = tag.attr("data-media-id") ?? (AssetPipeline.isLocalVideo(src) ? "" : nil) {
            let range = HTMLParsing.elementRange(in: html, openTag: tag)
            return Match(classification: .canvasMedia(mediaID: mid.isEmpty ? nil : mid),
                         url: src,
                         range: range,
                         tagName: tag.name,
                         title: tag.attr("title"))
        }
        return classifyByURL(src, tag: tag, in: html)
    }

    private func classifyByURL(_ src: String, tag: HTMLParsing.Tag, in html: String) -> Match? {
        let range = HTMLParsing.elementRange(in: html, openTag: tag)
        let title = tag.attr("title")
        let host = URLComponents(string: src)?.host?.lowercased()
        let lower = src.lowercased()

        if let cls = youTubeClassification(for: src) {
            return Match(classification: cls, url: canonicalYouTubeURL(cls),
                         range: range, tagName: tag.name, title: title)
        }

        // Canvas Studio embed. Two shapes reach us:
        //
        //   * a direct `<iframe src="https://<school>.instructuremedia.com/lti/
        //     launch?custom_arc_media_id=…">` — the launch query is the src's own
        //   * an `…/external_tools/retrieve?display=…&url=<encoded instructuremedia
        //     LTI launch>` wrapper — the launch is the percent-encoded `url=` param
        //
        // Either way the launch carries `custom_arc_media_id` (a bare `<uuid>` or
        // `<uuid>-<attachmentID>`) and, when the owner allows saving,
        // `custom_arc_display_download=true`. `class="lti-embed"` is a strong hint
        // even when the pre-decode substring test misses the Studio host inside a
        // percent-encoded `url=`.
        let decoded = HTMLParsing.decodeEntities(src)
        let hasLTIEmbedHint = (tag.attr("class") ?? "").lowercased().contains("lti-embed")
        if lower.contains("instructuremedia")
            || decoded.lowercased().contains("instructuremedia")
            || hasLTIEmbedHint {
            if let m = arcMediaMatch(decodedSrc: decoded, originalSrc: src, tag: tag, in: html) {
                return m
            }
        }

        // Canvas media.
        // A bare "media" in a Canvas-host URL is weak evidence: an Echo360 LTI
        // launch (`…/external_tools/retrieve?url=…echo360…?mediaId=…`) has it too.
        let strongMedia = lower.contains("/media_objects/") || lower.contains("/media_attachments")
            || lower.contains("instructuremedia.com")
        let weakMedia = (host.map(isCanvasHost) ?? false) && lower.contains("media")
            && ExternalVendor.classify(host: host, launchURL: src) == .generic
        if strongMedia || weakMedia {
            let mid = Self.firstMatch(#"media_objects(?:_iframe)?/([A-Za-z0-9_\-]+)"#, in: src)
                ?? Self.firstMatch(#"media_attachments(?:_iframe)?/([0-9]+)"#, in: src)
                ?? tag.attr("data-media-id")
            return Match(classification: .canvasMedia(mediaID: mid),
                         url: src, range: range, tagName: tag.name, title: title)
        }

        // Adaptive / protected stream.
        if lower.hasPrefix("blob:") || lower.contains(".m3u8") || lower.contains(".mpd")
            || lower.contains("widevine") || lower.contains("/drm/") {
            return Match(classification: .drmOrUnknown(reason: "adaptive or protected stream"),
                         url: src, range: range, tagName: tag.name, title: title)
        }

        // Known vendor-hosted tool/stream.
        let vendor = ExternalVendor.classify(host: host, launchURL: src)
        if vendor != .generic {
            return Match(classification: .externalLTI(vendor: vendor),
                         url: src, range: range, tagName: tag.name, title: title)
        }

        // Anything else in an <iframe> is an un-attributable external embed.
        return Match(classification: .externalLTI(vendor: .generic),
                     url: src, range: range, tagName: tag.name, title: title)
    }

    // MARK: - Canvas Studio (instructuremedia) launch parsing

    /// Builds a `.canvasMedia` match from a Canvas Studio LTI launch, whether the
    /// launch is `decoded` itself (a direct `*.instructuremedia.com` iframe) or
    /// hidden in its `url=` param (an `external_tools/retrieve` wrapper). Returns
    /// `nil` unless a `custom_arc_media_id` is actually present.
    ///
    /// - Parameters:
    ///   - decoded: `src` with HTML entities already resolved (`&amp;` → `&`).
    ///   - originalSrc: the untouched attribute value, kept as `Match.url`.
    private func arcMediaMatch(decodedSrc decoded: String,
                               originalSrc: String,
                               tag: HTMLParsing.Tag,
                               in html: String) -> Match? {
        guard let launch = Self.studioLaunch(from: decoded) else { return nil }
        let range = HTMLParsing.elementRange(in: html, openTag: tag)
        return Match(classification: .canvasMedia(mediaID: launch.mediaID),
                     url: originalSrc,
                     range: range,
                     tagName: tag.name,
                     title: tag.attr("title"),
                     downloadPermitted: launch.permitted,
                     studioMediaID: launch.mediaID,
                     studioLaunchURL: launch.url)
    }

    /// The Studio launch inside `url` — either a direct
    /// `*.instructuremedia.com/lti/launch?…` or a Canvas
    /// `external_tools/retrieve?url=<encoded launch>` wrapper (how both page
    /// embeds and Studio module items arrive). `nil` unless it names a
    /// `custom_arc_media_id`. `url` must already be entity-decoded.
    public static func studioLaunch(from url: String) -> (url: URL, mediaID: String, permitted: Bool)? {
        guard let comps = URLComponents(string: url) else { return nil }
        let launch: URLComponents
        if comps.host?.lowercased().hasSuffix("instructuremedia.com") == true {
            launch = comps
        } else if comps.path.lowercased().contains("external_tools/retrieve"),
                  let inner = comps.queryItems?.first(where: { $0.name == "url" })?.value,
                  let innerComps = URLComponents(string: inner),
                  innerComps.host?.lowercased().hasSuffix("instructuremedia.com") == true {
            launch = innerComps
        } else {
            return nil
        }
        let arc = parseArcMedia(fromLaunchQueryItems: launch.queryItems ?? [])
        guard let mediaID = arc.mediaID, !mediaID.isEmpty, let launchURL = launch.url else { return nil }
        return (launchURL, mediaID, arc.permitted)
    }

    /// Pulls the Studio launch params out of an LTI launch query.
    ///
    /// - `mediaID`   — the raw `custom_arc_media_id`, kept verbatim.
    /// - `permitted` — `custom_arc_display_download == "true"`.
    static func parseArcMedia(fromLaunchQueryItems items: [URLQueryItem])
        -> (mediaID: String?, permitted: Bool) {
        let mediaID = items.first(where: { $0.name == "custom_arc_media_id" })?.value
        let permitted = (items.first(where: { $0.name == "custom_arc_display_download" })?
            .value ?? "").lowercased() == "true"
        return (mediaID, permitted)
    }

    // MARK: - <video> / <audio>

    /// Only flags media elements the attribute rewriter *cannot* localize on
    /// its own: adaptive manifests, `blob:` sources, or a source on a
    /// recognizable streaming vendor. A plain `<video src="…cdn…/lecture.mp4">`
    /// is left for the resolver pass to repoint or the download pass to fetch.
    private func classifyMediaElement(_ tag: HTMLParsing.Tag, in html: String) -> Match? {
        let range = HTMLParsing.elementRange(in: html, openTag: tag)
        let element = String(html[range])
        var sources: [String] = []
        if let s = tag.attr("src") { sources.append(s) }
        for child in HTMLParsing.scanTags(in: element) where child.name == "source" {
            if let s = child.attr("src") { sources.append(s) }
        }
        guard !sources.isEmpty else { return nil }

        for src in sources {
            let lower = src.lowercased()
            if lower.hasPrefix("blob:") || lower.contains(".m3u8") || lower.contains(".mpd") {
                return Match(classification: .drmOrUnknown(reason: "adaptive stream in <\(tag.name)>"),
                             url: src, range: range, tagName: tag.name, title: tag.attr("title"))
            }
            let host = URLComponents(string: src)?.host?.lowercased()
            let vendor = ExternalVendor.classify(host: host, launchURL: src)
            if vendor != .generic {
                return Match(classification: .externalLTI(vendor: vendor),
                             url: src, range: range, tagName: tag.name, title: tag.attr("title"))
            }
        }
        return nil
    }

    // MARK: - YouTube URL parsing

    func youTubeClassification(for raw: String) -> Classification? {
        let comps = URLComponents(string: raw)
        let host = comps?.host?.lowercased() ?? ""
        let isYT = host.contains("youtube.com") || host.contains("youtube-nocookie.com")
            || host == "youtu.be" || host.hasSuffix(".youtu.be")
        guard isYT else { return nil }

        var id: String?
        let path = comps?.path ?? ""
        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            id = path.split(separator: "/").first.map(String.init)
        } else if path.hasPrefix("/embed/") || path.hasPrefix("/shorts/") || path.hasPrefix("/live/") {
            id = path.split(separator: "/").dropFirst().first.map(String.init)
        } else if path == "/watch" {
            id = comps?.queryItems?.first(where: { $0.name == "v" })?.value
        }
        guard let vid = id, isPlausibleID(vid) else { return nil }

        var start: Int?
        if let items = comps?.queryItems {
            if let s = items.first(where: { $0.name == "start" })?.value { start = Int(s) }
            else if let t = items.first(where: { $0.name == "t" })?.value { start = Self.parseTimecode(t) }
        }
        return .youTube(videoID: vid, startSeconds: start)
    }

    func canonicalYouTubeURL(_ cls: Classification) -> String {
        guard case let .youTube(id, start) = cls else { return "" }
        var url = "https://www.youtube.com/watch?v=\(id)"
        if let s = start, s > 0 { url += "&t=\(s)" }
        return url
    }

    private func isPlausibleID(_ s: String) -> Bool {
        s.count >= 6 && s.count <= 64 && s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    static func parseTimecode(_ t: String) -> Int? {
        if let n = Int(t) { return n }
        // "1h2m3s" / "90s" / "2m"
        var total = 0
        var num = ""
        var matched = false
        for ch in t {
            if ch.isNumber { num.append(ch); continue }
            guard let v = Int(num) else { return matched ? total : nil }
            switch ch {
            case "h", "H": total += v * 3600; matched = true
            case "m", "M": total += v * 60; matched = true
            case "s", "S": total += v; matched = true
            default: return matched ? total : nil
            }
            num = ""
        }
        if let v = Int(num) { total += v; matched = true }
        return matched ? total : nil
    }

    // MARK: - Helpers

    func isCanvasHost(_ host: String) -> Bool {
        guard let c = canvasHost else { return false }
        if host == c { return true }
        if c.hasSuffix("instructure.com") && host.hasSuffix(".instructure.com") { return true }
        return false
    }

    static func firstMatch(_ pattern: String, in s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound else { return nil }
        return ns.substring(with: m.range(at: 1))
    }
}
