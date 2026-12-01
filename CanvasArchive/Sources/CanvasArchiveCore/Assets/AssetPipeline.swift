import Foundation
import CryptoKit
import os

// =============================================================================
// AssetPipeline.swift
//
// The `AssetPipelining` conformance: one actor that localizes an HTML body and
// then fetches everything that localization discovered.
//
// `localize(html:baseCourseID:destinationHTMLDir:media:)` runs four passes over
// the body, in this order, each feeding the next:
//
//   1. Attribute repoint — `HTMLParsing.rewriteAttributes` drives every
//      resource-bearing attribute through `CanvasReferenceResolver`. Internal
//      references are repointed at their planned archive path (made relative to
//      the HTML file's own directory); `DiscoveredAssetRef`s are collected for
//      pass-2 downloading. External references are left untouched.
//
//   2. Media — `YouTubeAndMediaDetector` locates embeds that need the whole
//      element swapped. Policy from `MediaPreferences`:
//        • YouTube + .embedLinkOnly  → keep the iframe, add loading="lazy" and
//          a visible fallback link                    → .keptRemoteEmbed
//        • YouTube + .downloadAndLocalize → run the video localizer; on success
//          swap for <video controls>                  → .localizedVideo
//          on failure fall back to the lazy embed     → .failed
//        • Canvas media → keep the embed + fallback link (localizing Canvas
//          media needs the media-sources API and is out of scope here)
//        • external LTI / DRM → splice a native card, write a .webloc shortcut
//          under media/shortcuts/                     → .placeholderCard
//
//   3. Math — `MathAssetInjector` wires vendored KaTeX into <head> when the
//      body contains LaTeX, and folds Canvas `equation_image` PNGs into
//      renderable spans.
//
// `fetchAssets(_:courseID:into:)` downloads the discovered refs concurrently,
// bounded by `maxConcurrentDownloads` (default 6) via an `AsyncSemaphore`.
// Canvas files go through `api.downloadFile` (which strips auth on the S3
// redirect); same-host non-file assets get a plain authenticated GET. A single
// failure never throws — every ref resolves to a `Result` keyed by the URL as
// written in the source.
//
// The actor holds no mutable state; the `actor` keyword is the contract's, and
// the heavy lifting runs in `nonisolated` helpers so downloads actually run in
// parallel rather than serializing on the actor's executor.
// =============================================================================

// MARK: - AssetPipeline

public actor AssetPipeline: AssetPipelining {

    public let api: any CanvasAPIProviding
    public let layout: any ArchiveLayoutProviding
    public let videoLocalizer: any VideoLocalizing
    public let maxConcurrentDownloads: Int

    public init(api: any CanvasAPIProviding,
                layout: any ArchiveLayoutProviding,
                videoLocalizer: any VideoLocalizing = DisabledVideoLocalizer(),
                maxConcurrentDownloads: Int = 6) {
        self.api = api
        self.layout = layout
        self.videoLocalizer = videoLocalizer
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
    }

    // MARK: - localize

    public func localize(html rawHTML: String,
                         baseCourseID: Int,
                         destinationHTMLDir: URL,
                         media: MediaPreferences,
                         fileIndex: [Int: FileNameHint] = [:]) async throws -> HTMLLocalizationResult {

        // Repair bytes that Canvas itself served double-encoded (a real “
        // arriving as `â€œ`). No `<meta charset>` can fix wrong bytes; this
        // re-decodes them. No-op on clean text.
        let html = HTMLParsing.repairDoubleEncodedUTF8(rawHTML)

        let ctx = courseContext(for: destinationHTMLDir)
        let host = api.environment.baseURL.host
        let resolver = CanvasReferenceResolver(canvasHost: host, baseCourseID: baseCourseID,
                                               remoteAssetPolicy: media.images,
                                               fileIndex: fileIndex)
        let prefix = ctx.depthWithinCourse > 0
            ? String(repeating: "../", count: ctx.depthWithinCourse)
            : ""

        // -- Pass 1: attribute repoint ------------------------------------
        let box = RefBox()
        let repointed = HTMLParsing.rewriteAttributes(in: html) { tag, attr, value in
            guard let res = resolver.resolve(rawValue: value, tag: tag, attr: attr) else { return nil }
            if let ref = res.ref { box.add(ref) }
            guard let target = res.rewrittenTarget else { return nil }
            // The path on disk is literal; the link must be a valid URL, or a
            // name containing '#', '%' or '?' (e.g. "Lecture #3.pdf") breaks.
            return prefix + (target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target)
        }

        // -- Pass 2: media ---------------------------------------------------
        let (afterMedia, outcomes) = await applyMediaPolicy(
            to: repointed,
            host: host,
            courseID: baseCourseID,
            courseDir: ctx.courseDir,
            prefixToCourseRoot: prefix,
            media: media,
            uploadedVideos: Self.uploadedVideoIDs(box.refs))

        // -- Pass 3: math --------------------------------------------------
        let mathResult = MathAssetInjector().inject(into: afterMedia,
                                                    depthFromArchiveRoot: ctx.depthFromArchiveRoot)
        for r in mathResult.assetRefs { box.add(r) }

        // -- Pass 4: charset -------------------------------------------------
        // Every localized page is written as UTF-8 bytes; without a declared
        // charset WebKit renders a file:// doc as Windows-1252 (mojibake on
        // smart quotes / dashes). Runs unconditionally, math or not.
        let finalHTML = HTMLParsing.ensuringUTF8Charset(mathResult.html)

        return HTMLLocalizationResult(html: finalHTML,
                                     assetRefs: box.refs,
                                     mediaOutcomes: outcomes)
    }

    // MARK: Media policy

    private func applyMediaPolicy(to html: String,
                                 host: String?,
                                 courseID: Int,
                                 courseDir: URL,
                                 prefixToCourseRoot: String,
                                 media: MediaPreferences,
                                 uploadedVideos: [String: Int] = [:]) async -> (String, [MediaRewriteOutcome]) {

        let detector = YouTubeAndMediaDetector(canvasHost: host)
        let matches = detector.matches(in: html)
        guard !matches.isEmpty else { return (html, []) }

        let cardBuilder = ExternalToolCardBuilder(shortcutExtension: "webloc")
        let fallbackURL = api.environment.baseURL

        var edits: [(Range<String.Index>, String)] = []
        var outcomes: [MediaRewriteOutcome] = []

        for m in matches {
            // Skip a match nested inside an edit we already took.
            if edits.contains(where: { $0.0.overlaps(m.range) }) { continue }

            switch m.classification {
            case let .youTube(videoID, _):
                switch media.youtube {
                case .embedLinkOnly:
                    edits.append((m.range, Self.linkCard(title: m.title, url: m.url,
                                                          label: "Watch on YouTube")))
                    outcomes.append(.keptRemoteEmbed(url: URL(string: m.url) ?? fallbackURL))

                case .downloadAndLocalize:
                    let rel = "media/video/\(PathSanitizer.component(videoID, maxLength: 64)).mp4"
                    let dest = courseDir.appendingPathComponent(rel)
                    if let src = URL(string: m.url) {
                        do {
                            try await localizeOnce(src, into: dest, maxHeight: media.maxVideoHeight)
                            let ref = prefixToCourseRoot + rel
                            edits.append((m.range,
                                "<video controls preload=\"metadata\" src=\"\(HTMLParsing.encodeAttribute(ref))\"></video>"))
                            outcomes.append(.localizedVideo(relativePath: rel))
                        } catch {
                            edits.append((m.range, Self.linkCard(title: m.title, url: m.url,
                                                                  label: "Watch on YouTube")))
                            outcomes.append(.failed(reason: "video localization failed: \(error)"))
                        }
                    } else {
                        edits.append((m.range, Self.linkCard(title: m.title, url: m.url,
                                                              label: "Watch on YouTube")))
                        outcomes.append(.failed(reason: "unparseable YouTube URL"))
                    }
                }

            case .canvasMedia:
                // A Canvas Studio embed, or a video uploaded straight to Canvas.
                // Try to save it whenever Studio download is enabled: Studio's own
                // answer is the authority on whether a copy exists, and Griffith
                // omits `custom_arc_display_download` on some saveable videos.
                // Anything that can't be saved keeps a visible card saying why,
                // since a live `<iframe>` renders as a blank rectangle offline.
                if Self.isLocalVideo(m.url) {
                    // A video uploaded to Canvas: the link pass already pointed the
                    // frame at its saved file, which the file download fetches.
                    // Its captions come from the Media Tracks API.
                    let linked = m.url.hasPrefix(prefixToCourseRoot) ? String(m.url.dropFirst(prefixToCourseRoot.count)) : m.url
                    let path = linked.split(separator: "?").first.map(String.init) ?? linked
                    let rel = path.removingPercentEncoding ?? path
                    if let fileID = uploadedVideos[rel] {
                        await saveUploadCaptions(fileID: fileID, forVideo: rel, courseDir: courseDir)
                    }
                    edits.append((m.range, Captions.videoElement(
                        video: rel, captions: Captions.saved(forVideo: rel, courseDir: courseDir),
                        prefix: prefixToCourseRoot)))
                    outcomes.append(.localizedVideo(relativePath: rel))
                    continue
                }
                let saved: Result<String, StudioError>
                if media.canvasStudio != .downloadWhenPermitted {
                    saved = .failure(.disabled)
                } else if let launch = m.studioLaunchURL, let mediaID = m.studioMediaID {
                    saved = await localizeStudioVideo(courseID: courseID, launchURL: launch, mediaID: mediaID,
                                                      title: m.title, courseDir: courseDir,
                                                      maxHeight: media.maxVideoHeight,
                                                      saveAudio: media.saveLectureAudio,
                                                      transcribe: media.transcribeLectures)
                } else {
                    saved = .failure(.noMediaID)
                }
                switch saved {
                case .success(let rel):
                    edits.append((m.range, Captions.videoElement(
                        video: rel, captions: Captions.saved(forVideo: rel, courseDir: courseDir),
                        prefix: prefixToCourseRoot,
                        audio: media.saveLectureAudio ? Captions.savedAudio(forVideo: rel, courseDir: courseDir) : nil)))
                    outcomes.append(.localizedVideo(relativePath: rel))
                case .failure(let error):
                    let outcome = spliceCard(builder: cardBuilder, match: m, vendor: .generic,
                                             protectedContent: true, media: media,
                                             courseDir: courseDir, note: error.message, edits: &edits)
                    outcomes.append(outcome)
                }

            case let .externalLTI(vendor):
                // `YTDLPVideoLocalizer` isn't YouTube-specific — it just runs
                // `yt-dlp <url>`, which has extractors for Panopto/Zoom/Vimeo
                // too. The YouTube toggle already means "download video
                // content instead of leaving a link"; honor that here for any
                // vendor yt-dlp can actually handle, falling back to the
                // normal placeholder card on failure exactly like YouTube does.
                if Self.isDownloadableVideoVendor(vendor), media.youtube == .downloadAndLocalize,
                   let src = URL(string: m.url) {
                    let key = "\(vendor.rawValue)-\(ContentHasher.hashHTML(m.url).prefix(16))"
                    let rel = "media/video/\(PathSanitizer.component(key, maxLength: 64)).mp4"
                    let dest = courseDir.appendingPathComponent(rel)
                    do {
                        try await localizeOnce(src, into: dest, maxHeight: media.maxVideoHeight)
                        let ref = prefixToCourseRoot + rel
                        edits.append((m.range,
                            "<video controls preload=\"metadata\" src=\"\(HTMLParsing.encodeAttribute(ref))\"></video>"))
                        outcomes.append(.localizedVideo(relativePath: rel))
                        continue
                    } catch {
                        // Fall through to the placeholder card below.
                    }
                }
                let outcome = spliceCard(builder: cardBuilder, match: m, vendor: vendor,
                                         protectedContent: false, media: media,
                                         courseDir: courseDir, edits: &edits)
                outcomes.append(outcome)

            case .drmOrUnknown:
                let vendor = ExternalVendor.classify(host: URLComponents(string: m.url)?.host,
                                                     launchURL: m.url)
                let outcome = spliceCard(builder: cardBuilder, match: m, vendor: vendor,
                                         protectedContent: true, media: media,
                                         courseDir: courseDir, edits: &edits)
                outcomes.append(outcome)
            }
        }

        // Apply splices back-to-front so earlier ranges stay valid.
        var body = html
        for (range, text) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            body.replaceSubrange(range, with: text)
        }
        return (body, outcomes)
    }

    private func spliceCard(builder: ExternalToolCardBuilder,
                            match m: YouTubeAndMediaDetector.Match,
                            vendor: ExternalVendor,
                            protectedContent: Bool,
                            media: MediaPreferences,
                            courseDir: URL,
                            note: String? = nil,
                            edits: inout [(Range<String.Index>, String)]) -> MediaRewriteOutcome {
        let includeShortcut = (media.externalTools == .placeholderCard)
        let card = builder.card(title: m.title ?? vendor.displayName,
                                vendor: vendor,
                                launchURL: m.url,
                                includeShortcut: includeShortcut,
                                protectedContent: protectedContent)
        var fragment = card.htmlFragment
        if let note, !note.isEmpty {
            fragment += "\n<p class=\"canvas-archive-note\" style=\"font-size:12px;opacity:.7;margin:4px 0;\">"
                + HTMLParsing.encodeText(note) + "</p>"
        }
        edits.append((m.range, fragment))

        if includeShortcut, let relPath = card.plannedShortcutRelativePath {
            let dest = courseDir.appendingPathComponent(relPath)
            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? Data(card.weblocContents.utf8).write(to: dest, options: .atomic)
            // Sibling .url for cross-platform archives.
            let urlSibling = dest.deletingPathExtension().appendingPathExtension("url")
            try? Data(card.urlContents.utf8).write(to: urlSibling, options: .atomic)
        }
        return card.outcome
    }

    /// Save a Canvas Studio video into `media/video/` under `courseDir` and
    /// return its course-relative path. Opens the embed's Studio launch through
    /// `CanvasStudioClient`, then streams the best rendition at or under
    /// `maxHeight` (else the smallest) from its signed CDN URL, with no
    /// credential. The file is named from `mediaID`, so a video embedded on
    /// several pages and in a module is fetched once and reused on re-sync.
    public func localizeStudioVideo(courseID: Int,
                                    launchURL: URL,
                                    mediaID: String,
                                    title: String?,
                                    courseDir: URL,
                                    maxHeight: Int,
                                    saveAudio: Bool,
                                    transcribe: Bool = false) async -> Result<String, StudioError> {
        // The same video under another title (a page embed and a module item
        // name it differently) is the same file: reuse it.
        if let existing = Self.savedStudioVideo(mediaID: mediaID, courseDir: courseDir) {
            // Saved before captions (or the audio copy) were kept: fetch just those, once.
            let marker = courseDir.appendingPathComponent(Captions.checkedMarker(forVideo: existing))
            let needCaptions = !FileManager.default.fileExists(atPath: marker.path)
            let needAudio = saveAudio && Captions.savedAudio(forVideo: existing, courseDir: courseDir) == nil
            if needCaptions || needAudio {
                do {
                    let video = try await CanvasStudioClient(api: api).video(courseID: courseID, launchURL: launchURL)
                    if needCaptions { await saveCaptions(video.captions, forVideo: existing, courseDir: courseDir) }
                    if needAudio { try await saveAudioCopy(of: video, forVideo: existing, courseDir: courseDir) }
                } catch {
                    // The video itself is saved; its captions are retried next sync.
                    Self.log.error("captions for \(existing, privacy: .public) not fetched: \(String(describing: error), privacy: .public)")
                }
            }
            if transcribe { await transcribeIfUncaptioned(existing, courseDir: courseDir) }
            return .success(existing)
        }
        let rel = Self.studioVideoPath(mediaID: mediaID, title: title)
        let dest = courseDir.appendingPathComponent(rel)
        do {
            let video = try await CanvasStudioClient(api: api).video(courseID: courseID, launchURL: launchURL)
            guard let chosen = StudioMediaSources.choose(from: video.sources, maxHeight: maxHeight) else {
                return .failure(.noDownloadableSource)
            }
            try await CanvasStudioClient.download(chosen.url, to: dest)
            await saveCaptions(video.captions, forVideo: rel, courseDir: courseDir)
            if saveAudio { try await saveAudioCopy(of: video, forVideo: rel, courseDir: courseDir) }
            if transcribe { await transcribeIfUncaptioned(rel, courseDir: courseDir) }
            return .success(rel)
        } catch let error as StudioError {
            return .failure(error)
        } catch {
            return .failure(.downloadFailed("\(error)"))
        }
    }

    /// A lecture with no captions gets some made on this Mac, once: the
    /// marker stops a lecture with no speech (or a failed try) being redone
    /// every sync.
    func transcribeIfUncaptioned(_ video: String, courseDir: URL) async {
        let videoURL = courseDir.appendingPathComponent(video)
        let marker = courseDir.appendingPathComponent(LectureTranscriber.triedMarker(forVideo: video))
        guard Captions.files(besideVideo: videoURL).isEmpty,
              !FileManager.default.fileExists(atPath: marker.path),
              FileManager.default.fileExists(atPath: videoURL.path) else { return }
        do {
            if let made = try await LectureTranscriber.webVTT(of: videoURL) {
                try Data(made.vtt.utf8).write(to: courseDir.appendingPathComponent(
                    Captions.path(forVideo: video, language: made.language)), options: .atomic)
            }
        } catch {
            Self.log.error("transcript for \(video, privacy: .public) not made: \(String(describing: error), privacy: .public)")
        }
        FileManager.default.createFile(atPath: marker.path, contents: Data())
    }

    /// Studio's audio-only rendition saved as `<video stem>.m4a`, when Studio has one.
    private func saveAudioCopy(of video: StudioVideo, forVideo rel: String, courseDir: URL) async throws {
        guard let audio = video.audioURL else { return }
        let dest = courseDir.appendingPathComponent((rel as NSString).deletingPathExtension + ".m4a")
        try await CanvasStudioClient.download(audio, to: dest)
    }

    /// Download `source` with the video localizer unless an earlier sync
    /// already saved it at `dest` (the same video embedded on many pages, or
    /// a page re-localized after a setting change).
    private func localizeOnce(_ source: URL, into dest: URL, maxHeight: Int) async throws {
        if let size = try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 { return }
        _ = try await videoLocalizer.localize(sourceURL: source, into: dest, maxHeight: maxHeight)
    }

    /// Write each caption track beside `video` as WebVTT, then the marker that
    /// says they're done. A track that fails leaves no marker, so the next
    /// sync tries again; the video is kept either way.
    private func saveCaptions(_ captions: Result<[StudioCaption], StudioError>, forVideo video: String,
                              courseDir: URL) async {
        let tracks: [StudioCaption]
        switch captions {
        case .success(let list): tracks = list
        case .failure(let error):
            Self.log.error("caption list for \(video, privacy: .public) unavailable: \(error.message, privacy: .public)")
            return
        }
        var complete = true
        var written = Set<String>()
        for track in tracks {
            let rel = Captions.path(forVideo: video, language: track.language)
            guard written.insert(rel).inserted else { continue } // one track per language
            do {
                let text = try await CanvasStudioClient.captionText(track.url)
                try Data(Captions.webVTT(from: text, format: track.format).utf8)
                    .write(to: courseDir.appendingPathComponent(rel), options: .atomic)
            } catch {
                complete = false
                Self.log.error("caption \(rel, privacy: .public) not saved: \(String(describing: error), privacy: .public)")
            }
        }
        if complete {
            FileManager.default.createFile(
                atPath: courseDir.appendingPathComponent(Captions.checkedMarker(forVideo: video)).path,
                contents: Data())
        }
    }

    /// Course-relative path → Canvas file id, for the videos the link pass
    /// pointed at their saved file.
    static func uploadedVideoIDs(_ refs: [DiscoveredAssetRef]) -> [String: Int] {
        var out: [String: Int] = [:]
        for ref in refs {
            if let id = ref.canvasFileID, isLocalVideo(ref.plannedRelativePath) { out[ref.plannedRelativePath] = id }
        }
        return out
    }

    /// The caption tracks of a video recorded into a Canvas page, from
    /// `media_attachments/:id/media_tracks`, written as `<video stem>.<locale>.vtt`.
    /// Fetched once (the marker); a refusal leaves the video without captions.
    private func saveUploadCaptions(fileID: Int, forVideo video: String, courseDir: URL) async {
        let marker = courseDir.appendingPathComponent(Captions.checkedMarker(forVideo: video))
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let request = CanvasRequest(path: "media_attachments/\(fileID)/media_tracks",
                                    query: [URLQueryItem(name: "include[]", value: "content")])
        let tracks: [MediaTrack]
        do {
            let (data, _) = try await api.data(for: request)
            tracks = try JSONDecoder().decode([MediaTrack].self, from: data)
        } catch {
            Self.log.info("no captions for Canvas video \(fileID, privacy: .public): \(String(describing: error), privacy: .public)")
            return
        }
        for (language, text) in Captions.tracksByLanguage(tracks.map { ($0.locale, $0.content) }) {
            let rel = Captions.path(forVideo: video, language: language)
            let url = courseDir.appendingPathComponent(rel)
            do {
                // The page can be written before the video file's own download.
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url, options: .atomic)
            } catch {
                Self.log.error("caption \(rel, privacy: .public) not saved: \(String(describing: error), privacy: .public)")
                return
            }
        }
        try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: marker.path, contents: Data())
    }

    /// One entry of the Media Tracks API.
    struct MediaTrack: Decodable {
        var locale: String?
        var content: String?
    }

    private static let log = Logger(subsystem: "app.canvasarchive", category: "assets")

    /// `media/video/<title>-<id hash>.mp4`: readable, and unique per Studio media.
    static func studioVideoPath(mediaID: String, title: String?) -> String {
        let stem = PathSanitizer.component(title ?? "studio-video", maxLength: 60)
        return "media/video/\(stem)-\(ContentHasher.hashHTML(mediaID).prefix(10)).mp4"
    }

    /// The course-relative path of a non-empty saved copy of this Studio media,
    /// whatever title it was saved under.
    static func savedStudioVideo(mediaID: String, courseDir: URL) -> String? {
        let suffix = "-\(ContentHasher.hashHTML(mediaID).prefix(10)).mp4"
        let dir = courseDir.appendingPathComponent("media/video")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        guard let name = names.first(where: { $0.hasSuffix(suffix) && !$0.hasPrefix(".") }),
              let size = try? dir.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0 else { return nil }
        return "media/video/\(name)"
    }

    /// A relative archive path to a video file (no scheme, not site-absolute).
    static func isLocalVideo(_ src: String) -> Bool {
        let path = src.split(separator: "?").first.map(String.init) ?? src
        guard !path.contains(":"), !path.hasPrefix("/") else { return false }
        return ["mp4", "m4v", "mov", "webm"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    /// Lecture-capture vendors `yt-dlp` has an extractor for. Gradescope/
    /// Perusall/Ed aren't video hosts at all, so they're not here regardless
    /// of the media preference — only vendors where "download it" is a
    /// meaningful choice.
    static func isDownloadableVideoVendor(_ vendor: ExternalVendor) -> Bool {
        switch vendor {
        case .panopto, .zoom, .vimeo: true
        case .gradescope, .edx, .perusall, .echo360, .youtube, .generic: false
        }
    }

    /// A remote video we can't save, as a self-contained link card. It loads
    /// nothing until clicked: the archive must open fully offline, and a live
    /// `<iframe>` would reach the internet on page load (or show a blank box
    /// when there is none).
    static func linkCard(title: String?, url: String, label: String) -> String {
        let href = HTMLParsing.encodeAttribute(url)
        let name = title.map { "<strong>\(HTMLParsing.encodeText($0))</strong><br>" } ?? ""
        return "<div class=\"canvas-archive-link-card\" style=\"border:1px solid #8884;border-radius:8px;"
            + "padding:10px 14px;margin:8px 0;\">\(name)"
            + "<a href=\"\(href)\" target=\"_blank\" rel=\"noopener noreferrer\">"
            + "\(HTMLParsing.encodeText(label)) \u{2197}</a></div>"
    }

    // MARK: - fetchAssets

    public func fetchAssets(_ refs: [DiscoveredAssetRef],
                            courseID: Int,
                            into courseDir: URL) async -> [String: Result<DownloadedFile, CanvasAPIError>] {

        struct Job: Sendable {
            var key: String
            var originalURLs: [String]
            var ref: DiscoveredAssetRef
        }

        var byKey: [String: Job] = [:]
        var order: [String] = []
        for ref in refs {
            // Already resolved to another record's own local copy — that
            // record's own sync step writes its file. Downloading
            // `originalURL` here (the Canvas API endpoint the link's
            // `data-api-endpoint` carries) would overwrite it with raw JSON.
            if ref.kind == .internalDocumentLink { continue }
            // A Canvas file id, an http(s) URL on the Canvas host, OR any
            // http(s) URL the reference resolver already decided to localise
            // (remote `<img>` on an Instructure S3 bucket / CloudFront, or any
            // host under the `.localizeAll` policy) — the resolver is the
            // policy authority, so trust a planned path it handed back.
            let fetchable = ref.canvasFileID != nil
                || isHTTPOnCanvasHost(ref.originalURL)
                || (ref.originalURL.hasPrefix("http") && !ref.plannedRelativePath.isEmpty)
            guard fetchable else { continue }
            let key = ref.canvasFileID.map { "file:\($0)" } ?? "url:\(ref.originalURL)"
            if byKey[key] != nil {
                byKey[key]?.originalURLs.append(ref.originalURL)
            } else {
                byKey[key] = Job(key: key, originalURLs: [ref.originalURL], ref: ref)
                order.append(key)
            }
        }
        let jobs = order.compactMap { byKey[$0] }
        guard !jobs.isEmpty else { return [:] }

        let semaphore = AsyncSemaphore(value: maxConcurrentDownloads)
        var collected: [String: Result<DownloadedFile, CanvasAPIError>] = [:]

        await withTaskGroup(of: (String, Result<DownloadedFile, CanvasAPIError>).self) { group in
            for job in jobs {
                group.addTask { [self] in
                    await semaphore.wait()
                    let result = await downloadOne(ref: job.ref, courseID: courseID, courseDir: courseDir)
                    await semaphore.signal()
                    return (job.key, result)
                }
            }
            for await (key, result) in group {
                for original in byKey[key]?.originalURLs ?? [] {
                    collected[original] = result
                }
            }
        }
        return collected
    }

    // MARK: Download one ref (nonisolated — runs off the actor for real parallelism)

    nonisolated func downloadOne(ref: DiscoveredAssetRef,
                                 courseID: Int,
                                 courseDir: URL) async -> Result<DownloadedFile, CanvasAPIError> {
        let dest = courseDir.appendingPathComponent(ref.plannedRelativePath)
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if ref.kind == .annotatedPDF {
                let data = try await CanvasDocViewer(api: api).annotatedPDF(previewURL: ref.originalURL)
                try data.write(to: dest, options: .atomic)
                return .success(DownloadedFile(
                    url: dest, bytes: Int64(data.count),
                    sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                    etag: nil, mimeType: "application/pdf", followedPresignedRedirect: false))
            } else if let fileID = ref.canvasFileID {
                let base = api.environment.baseURL.absoluteString
                let root = base.hasSuffix("/") ? String(base.dropLast()) : base
                guard let dl = URL(string: "\(root)/files/\(fileID)/download?download_frd=1") else {
                    return .failure(.transport(underlying: "bad file URL for id \(fileID)"))
                }
                let file = try await api.downloadFile(canvasFileID: fileID,
                                                      downloadURL: dl,
                                                      into: dest,
                                                      expectedETag: nil,
                                                      progress: nil)
                Self.normalizeTextFileEncoding(at: dest)
                return .success(file)
            } else if let url = absoluteCanvasURL(ref.originalURL) {
                // Same Canvas host — authenticated GET.
                let (raw, response) = try await api.data(for: CanvasRequest(absoluteURL: url))
                let data = Self.normalizedTextData(raw, ext: dest.pathExtension,
                                                   contentType: response.value(forHTTPHeaderField: "Content-Type"))
                try data.write(to: dest, options: .atomic)
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return .success(DownloadedFile(
                    url: dest,
                    bytes: Int64(data.count),
                    sha256: sha,
                    etag: response.value(forHTTPHeaderField: "ETag"),
                    mimeType: response.value(forHTTPHeaderField: "Content-Type") ?? response.mimeType,
                    followedPresignedRedirect: false))
            } else if ref.originalURL.hasPrefix("http"), let url = URL(string: ref.originalURL) {
                // Non-Canvas asset host (Instructure S3 bucket, CloudFront,
                // inst-fs) — the reference resolver already applied the
                // localisation policy. Fetch with NO `Authorization` header;
                // a Canvas bearer makes S3 reject the request.
                let (raw, response) = try await api.fetchRemoteAsset(url)
                let data = Self.normalizedTextData(raw, ext: dest.pathExtension,
                                                   contentType: response.value(forHTTPHeaderField: "Content-Type"))
                try data.write(to: dest, options: .atomic)
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return .success(DownloadedFile(
                    url: dest,
                    bytes: Int64(data.count),
                    sha256: sha,
                    etag: response.value(forHTTPHeaderField: "ETag"),
                    mimeType: response.value(forHTTPHeaderField: "Content-Type") ?? response.mimeType,
                    followedPresignedRedirect: false))
            } else {
                return .failure(.transport(underlying: "not fetchable: \(ref.originalURL)"))
            }
        } catch let error as CanvasAPIError {
            return .failure(error)
        } catch {
            return .failure(.transport(underlying: "\(error)"))
        }
    }

    // MARK: - Path context

    struct CourseContext {
        var courseDir: URL
        var depthWithinCourse: Int      // components from courseDir down to the HTML dir
        var depthFromArchiveRoot: Int   // components from archive root down to the HTML dir
    }

    /// Locate the course directory that contains `htmlDir` and measure the two
    /// depths the rewriter needs.
    ///
    /// The on-disk scheme is `<root>/courses/<courseDir>/<section>/…` — the
    /// course folder sits *two* segments below the archive root, under a
    /// `courses/` wrapper (see `ArchiveLayout.coursesRoot`). Trimming back to
    /// only one segment below root (the old behaviour) made every rewritten
    /// relative asset link one `../` too deep, so localized `<img>` / file
    /// links resolved above the folder that actually holds the bytes.
    func courseContext(for htmlDir: URL) -> CourseContext {
        Self.courseContext(root: layout.root, htmlDir: htmlDir)
    }

    /// Pure form of `courseContext(for:)` — see that method's doc. Extracted so
    /// the `../` arithmetic can be unit-tested without an actor instance.
    nonisolated static func courseContext(root: URL, htmlDir: URL) -> CourseContext {
        // `/private` alias removed on both: a section folder created for the first
        // time (here, not yet on disk) would otherwise not compare as inside the root.
        let rootComps = ArchiveLayout.comparableComponents(root)
        let dir = htmlDir.standardizedFileURL
        let dirComps = ArchiveLayout.comparableComponents(dir)

        let underRoot = dirComps.count > rootComps.count
            && Array(dirComps.prefix(rootComps.count)) == rootComps
        guard underRoot else {
            return CourseContext(courseDir: dir, depthWithinCourse: 0, depthFromArchiveRoot: 1)
        }
        let depthFromRoot = dirComps.count - rootComps.count

        // Course dir = `<root>/courses/<courseDir>` → rootComps + 2 components.
        // If `htmlDir` is already at or above that level, use it as-is.
        let courseDepth = rootComps.count + 2
        var courseDir = dir
        while ArchiveLayout.comparableComponents(courseDir).count > courseDepth {
            courseDir = courseDir.deletingLastPathComponent()
        }
        let courseComps = ArchiveLayout.comparableComponents(courseDir).count
        let depthWithin = max(0, dirComps.count - courseComps)

        return CourseContext(courseDir: courseDir,
                             depthWithinCourse: depthWithin,
                             depthFromArchiveRoot: depthFromRoot)
    }

    // MARK: - URL helpers

    nonisolated func isHTTPOnCanvasHost(_ raw: String) -> Bool {
        guard raw.hasPrefix("http"), let host = URLComponents(string: raw)?.host else { return false }
        return sameCanvasHost(host)
    }

    nonisolated func absoluteCanvasURL(_ raw: String) -> URL? {
        if raw.hasPrefix("http") {
            guard let u = URL(string: raw), let host = u.host, sameCanvasHost(host) else { return nil }
            return u
        }
        if raw.hasPrefix("/") {
            let base = api.environment.baseURL.absoluteString
            let root = base.hasSuffix("/") ? String(base.dropLast()) : base
            return URL(string: root + raw)
        }
        return nil
    }

    nonisolated func sameCanvasHost(_ host: String) -> Bool {
        guard let canvas = api.environment.baseURL.host?.lowercased() else { return false }
        let h = host.lowercased()
        if h == canvas { return true }
        if canvas.hasSuffix("instructure.com") && h.hasSuffix(".instructure.com") { return true }
        return false
    }

    // MARK: - Text asset encoding

    /// Caption / subtitle / plain-text assets that a course serves as
    /// Latin-1 / Windows-1252 render as mojibake offline. Extensions where a
    /// re-encode to UTF-8 is safe (never a binary container).
    static let textAssetExtensions: Set<String> = [
        "vtt", "srt", "sub", "ass", "txt", "csv", "tsv", "md", "srt", "json", "xml"
    ]

    /// Return `data` re-encoded as UTF-8 when it is a text asset that isn't
    /// already valid UTF-8; strips a leading UTF-8 BOM. Binary data and
    /// already-clean UTF-8 pass through untouched.
    nonisolated static func normalizedTextData(_ data: Data, ext: String, contentType: String?) -> Data {
        let ct = (contentType ?? "").lowercased()
        let looksText = textAssetExtensions.contains(ext.lowercased())
            || ct.hasPrefix("text/") || ct.contains("vtt") || ct.contains("subrip")
        guard looksText, !data.isEmpty else { return data }

        var d = data
        if d.starts(with: [0xEF, 0xBB, 0xBF]) { d.removeFirst(3) }
        if String(data: d, encoding: .utf8) != nil { return d }
        for enc: String.Encoding in [.windowsCP1252, .isoLatin1] {
            if let s = String(data: d, encoding: enc), let u = s.data(using: .utf8) { return u }
        }
        return d
    }

    /// In-place UTF-8 normalisation for a text file already written to disk
    /// (the streaming Canvas-file download path). Best-effort; no-op for
    /// binaries and valid UTF-8.
    nonisolated static func normalizeTextFileEncoding(at url: URL) {
        let ext = url.pathExtension.lowercased()
        guard textAssetExtensions.contains(ext),
              let raw = try? Data(contentsOf: url) else { return }
        let fixed = normalizedTextData(raw, ext: ext, contentType: nil)
        if fixed != raw { try? fixed.write(to: url, options: .atomic) }
    }
}

// MARK: - RefBox

/// Order-preserving de-duplicating sink for `DiscoveredAssetRef`s, used inside
/// the synchronous `rewriteAttributes` transform closure.
final class RefBox {
    private(set) var refs: [DiscoveredAssetRef] = []
    private var seen: Set<DiscoveredAssetRef> = []

    func add(_ ref: DiscoveredAssetRef) {
        if seen.insert(ref).inserted { refs.append(ref) }
    }
}

// MARK: - AsyncSemaphore

/// A minimal FIFO counting semaphore for bounding task-group fan-out. No
/// `DispatchSemaphore` (which would block an executor thread); pure
/// continuations.
public actor AsyncSemaphore {
    private var value: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(value: Int) { self.value = max(0, value) }

    public func wait() async {
        if value > 0 { value -= 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func signal() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            value += 1
        }
    }
}
