import Foundation
import CryptoKit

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
            return prefix + target
        }

        // -- Pass 2: media ---------------------------------------------------
        let (afterMedia, outcomes) = await applyMediaPolicy(
            to: repointed,
            host: host,
            courseDir: ctx.courseDir,
            prefixToCourseRoot: prefix,
            media: media)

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
                                 courseDir: URL,
                                 prefixToCourseRoot: String,
                                 media: MediaPreferences) async -> (String, [MediaRewriteOutcome]) {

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
            let original = String(html[m.range])

            switch m.classification {
            case let .youTube(videoID, _):
                switch media.youtube {
                case .embedLinkOnly:
                    edits.append((m.range, Self.keepEmbed(original, fallbackURL: m.url,
                                                          label: "Watch on YouTube")))
                    outcomes.append(.keptRemoteEmbed(url: URL(string: m.url) ?? fallbackURL))

                case .downloadAndLocalize:
                    let rel = "media/video/\(PathSanitizer.component(videoID, maxLength: 64)).mp4"
                    let dest = courseDir.appendingPathComponent(rel)
                    if let src = URL(string: m.url) {
                        do {
                            _ = try await videoLocalizer.localize(sourceURL: src, into: dest,
                                                                  maxHeight: media.maxVideoHeight)
                            let ref = prefixToCourseRoot + rel
                            edits.append((m.range,
                                "<video controls preload=\"metadata\" src=\"\(HTMLParsing.encodeAttribute(ref))\"></video>"))
                            outcomes.append(.localizedVideo(relativePath: rel))
                        } catch {
                            edits.append((m.range, Self.keepEmbed(original, fallbackURL: m.url,
                                                                  label: "Watch on YouTube")))
                            outcomes.append(.failed(reason: "video localization failed: \(error)"))
                        }
                    } else {
                        edits.append((m.range, Self.keepEmbed(original, fallbackURL: m.url,
                                                              label: "Watch on YouTube")))
                        outcomes.append(.failed(reason: "unparseable YouTube URL"))
                    }
                }

            case .canvasMedia:
                // Canvas Studio embed whose owner enabled downloading, and the
                // user asked for localization: pull the .mp4 into the archive
                // through Canvas's own media-sources API + the auth-stripping
                // downloader. This is the institution's own media platform with
                // the content owner's explicit save permission — not a
                // third-party DRM stream.
                //
                // Anything else — a Kaltura/Studio embed with no download
                // permission, "embed / link only", or any failure along the way
                // — falls back to the visible placeholder card, since a live
                // `<iframe>` renders as a blank rectangle offline.
                // Attempt localization whenever Studio is enabled and we can
                // name the media — the media-sources API is the real authority
                // on whether it's downloadable (it returns renditions or it
                // 403s). Don't gate on the embed's `custom_arc_display_download`
                // flag: Griffith and others often omit it from the iframe even
                // when the media itself is downloadable, which left genuinely
                // savable videos stuck as "keep a link" cards.
                let studioEnabled = media.canvasStudio == .downloadWhenPermitted
                if studioEnabled,
                   (m.canvasFileID != nil || m.studioMediaID != nil),
                   let rel = await localizeCanvasStudio(fileID: m.canvasFileID,
                                                        mediaID: m.studioMediaID,
                                                        title: m.title,
                                                        courseDir: courseDir,
                                                        maxHeight: media.maxVideoHeight) {
                    let ref = prefixToCourseRoot + rel
                    edits.append((m.range,
                        "<video controls preload=\"metadata\" src=\"\(HTMLParsing.encodeAttribute(ref))\"></video>"))
                    outcomes.append(.localizedVideo(relativePath: rel))
                } else {
                    let why: String
                    if !studioEnabled {
                        why = "Canvas Studio download is turned off in Settings ▸ Media."
                    } else if m.canvasFileID == nil && m.studioMediaID == nil {
                        why = "This embed doesn't expose a Canvas Studio media id, so it can't be saved offline."
                    } else {
                        why = "Canvas didn't return a downloadable copy of this Studio video (the owner may have disabled saving)."
                    }
                    let outcome = spliceCard(builder: cardBuilder, match: m, vendor: .generic,
                                             protectedContent: true, media: media,
                                             courseDir: courseDir, note: why, edits: &edits)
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
                        _ = try await videoLocalizer.localize(sourceURL: src, into: dest,
                                                              maxHeight: media.maxVideoHeight)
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

    /// Fetch a Canvas Studio video's media sources and stream the best rendition
    /// (≤ `maxHeight`, else the smallest) into `media/video/` under `courseDir`.
    /// Returns the course-relative path on success, `nil` on any failure —
    /// callers fall back to a placeholder card.
    ///
    /// Only reached when the embed carried `custom_arc_display_download=true`.
    /// `fileID` is the trailing integer of `custom_arc_media_id` when it has
    /// one (Canvas treats it as a media-attachment id); `mediaID` is the raw
    /// id, often a bare UUID. Resolve media sources by whichever identifier we
    /// have and stream the best rendition. When an attachment id exists the
    /// download goes through `api.downloadFile` (auth stripped on the S3/CDN
    /// redirect); a UUID-only `media_objects` source is already a signed CDN
    /// URL and is fetched with no auth.
    private func localizeCanvasStudio(fileID: Int?,
                                     mediaID: String?,
                                     title: String?,
                                     courseDir: URL,
                                     maxHeight: Int) async -> String? {
        struct Source: Decodable {
            var url: String?
            var contentType: String?
            var height: Int?
            enum CodingKeys: String, CodingKey { case url, height; case contentType = "content_type" }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                url = try? c.decode(String.self, forKey: .url)
                contentType = try? c.decode(String.self, forKey: .contentType)
                if let i = try? c.decode(Int.self, forKey: .height) { height = i }
                else if let s = try? c.decode(String.self, forKey: .height) { height = Int(s) }
            }
        }
        struct MediaObject: Decodable { var mediaSources: [Source]?
            enum CodingKeys: String, CodingKey { case mediaSources = "media_sources" } }

        // Canvas has moved this around; try every shape it has used, keyed by
        // whichever identifier the embed gave us.
        let base = api.environment.baseURL
        var requests: [CanvasRequest] = []
        if let fileID {
            requests.append(CanvasRequest(path: "media_attachments/\(fileID)"))
            requests.append(CanvasRequest(absoluteURL: base.appendingPathComponent("media_attachments/\(fileID)/media_sources")))
        }
        if let mediaID, !mediaID.isEmpty {
            requests.append(CanvasRequest(path: "media_objects/\(mediaID)",
                                          query: [URLQueryItem(name: "include[]", value: "sources")]))
            requests.append(CanvasRequest(absoluteURL: base.appendingPathComponent("media_objects/\(mediaID)/media_sources")))
        }
        guard !requests.isEmpty else { return nil }

        var sources: [Source] = []
        for req in requests {
            guard let (data, resp) = try? await api.data(for: req),
                  (200..<300).contains(resp.statusCode) else { continue }
            if let obj = try? JSONDecoder().decode(MediaObject.self, from: data),
               let s = obj.mediaSources, !s.isEmpty { sources = s; break }
            if let arr = try? JSONDecoder().decode([Source].self, from: data), !arr.isEmpty {
                sources = arr; break
            }
        }
        let ranked = sources.compactMap { s -> (url: URL, height: Int)? in
            guard let u = s.url, let parsed = URL(string: u) else { return nil }
            return (parsed, s.height ?? 0)
        }
        guard !ranked.isEmpty else { return nil }
        let underCap = ranked.filter { $0.height > 0 && $0.height <= maxHeight }
        let chosen = underCap.max { $0.height < $1.height }
            ?? ranked.min { $0.height < $1.height }!

        let stemBase = title ?? mediaID ?? fileID.map(String.init) ?? "studio-video"
        let stem = PathSanitizer.component(stemBase, maxLength: 60)
        let rel = "media/video/\(stem).mp4"
        let dest = courseDir.appendingPathComponent(rel)
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        do {
            if let fileID {
                _ = try await api.downloadFile(canvasFileID: fileID, downloadURL: chosen.url,
                                               into: dest, expectedETag: nil, progress: nil)
            } else {
                let (data, _) = try await api.fetchRemoteAsset(chosen.url)
                try data.write(to: dest, options: .atomic)
            }
            return rel
        } catch {
            return nil
        }
    }

    /// Lecture-capture vendors `yt-dlp` has an extractor for. Gradescope/
    /// Perusall/Ed aren't video hosts at all, so they're not here regardless
    /// of the media preference — only vendors where "download it" is a
    /// meaningful choice.
    static func isDownloadableVideoVendor(_ vendor: ExternalVendor) -> Bool {
        switch vendor {
        case .panopto, .zoom, .vimeo: true
        case .gradescope, .edx, .perusall, .youtube, .generic: false
        }
    }

    /// Keep a remote embed but make it archive-friendly: `loading="lazy"` on an
    /// `<iframe>`, plus a visible fallback link after the element.
    static func keepEmbed(_ element: String, fallbackURL: String, label: String) -> String {
        var s = element
        if s.first == "<",
           let gt = HTMLParsing.quoteAwareTagEnd(in: s, from: s.index(after: s.startIndex)) {
            let startTag = String(s[s.startIndex...gt]).lowercased()
            if startTag.contains("<iframe"), !startTag.contains("loading=") {
                let insertAt = (s[s.index(before: gt)] == "/") ? s.index(before: gt) : gt
                s.insert(contentsOf: " loading=\"lazy\"", at: insertAt)
            }
        }
        let href = HTMLParsing.encodeAttribute(fallbackURL)
        let text = HTMLParsing.encodeText(label)
        return s + "\n<p class=\"canvas-archive-embed-fallback\" style=\"font-size:13px;margin:6px 0;\">"
            + "<a href=\"\(href)\" target=\"_blank\" rel=\"noopener noreferrer\">\(text) \u{2197}</a></p>"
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
            if let fileID = ref.canvasFileID {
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
        let rootComps = root.standardizedFileURL.pathComponents
        let dir = htmlDir.standardizedFileURL
        let dirComps = dir.pathComponents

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
        while courseDir.standardizedFileURL.pathComponents.count > courseDepth {
            courseDir = courseDir.deletingLastPathComponent()
        }
        let courseComps = courseDir.standardizedFileURL.pathComponents.count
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
