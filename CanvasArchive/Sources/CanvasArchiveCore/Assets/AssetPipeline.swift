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

    public func localize(html: String,
                         baseCourseID: Int,
                         destinationHTMLDir: URL,
                         media: MediaPreferences) async throws -> HTMLLocalizationResult {

        let ctx = courseContext(for: destinationHTMLDir)
        let host = api.environment.baseURL.host
        let resolver = CanvasReferenceResolver(canvasHost: host, baseCourseID: baseCourseID)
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
                // Unlike a YouTube iframe, a Canvas Studio/Kaltura media embed
                // needs the viewer's own Canvas session to load at all — kept
                // as a live `<iframe>` (`keepEmbed`) it renders as a large
                // blank rectangle offline, with only a small link below it
                // that's easy to miss. Replace the whole thing with a real,
                // visible card instead, same as any other un-downloadable
                // embed.
                let outcome = spliceCard(builder: cardBuilder, match: m, vendor: .generic,
                                         protectedContent: true, media: media,
                                         courseDir: courseDir, edits: &edits)
                outcomes.append(outcome)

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
                            edits: inout [(Range<String.Index>, String)]) -> MediaRewriteOutcome {
        let includeShortcut = (media.externalTools == .placeholderCard)
        let card = builder.card(title: m.title ?? vendor.displayName,
                                vendor: vendor,
                                launchURL: m.url,
                                includeShortcut: includeShortcut,
                                protectedContent: protectedContent)
        edits.append((m.range, card.htmlFragment))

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
            guard ref.canvasFileID != nil || isHTTPOnCanvasHost(ref.originalURL) else { continue }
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
                return .success(file)
            } else {
                guard let url = absoluteCanvasURL(ref.originalURL) else {
                    return .failure(.transport(underlying: "not fetchable: \(ref.originalURL)"))
                }
                let (data, response) = try await api.data(for: CanvasRequest(absoluteURL: url))
                try data.write(to: dest, options: .atomic)
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return .success(DownloadedFile(
                    url: dest,
                    bytes: Int64(data.count),
                    sha256: sha,
                    etag: response.value(forHTTPHeaderField: "ETag"),
                    mimeType: response.value(forHTTPHeaderField: "Content-Type") ?? response.mimeType,
                    followedPresignedRedirect: false))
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
    /// depths the rewriter needs. Assumes course directories are direct children
    /// of `layout.root` (which is what `courseDirectory(courseCode:canvasID:)`
    /// produces). Falls back to treating `htmlDir` as its own base if it is not
    /// under `root`.
    func courseContext(for htmlDir: URL) -> CourseContext {
        let rootComps = layout.root.standardizedFileURL.pathComponents
        let dir = htmlDir.standardizedFileURL
        let dirComps = dir.pathComponents

        let underRoot = dirComps.count > rootComps.count
            && Array(dirComps.prefix(rootComps.count)) == rootComps
        let depthFromRoot = underRoot ? dirComps.count - rootComps.count : 1

        var courseDir = dir
        while courseDir.standardizedFileURL.pathComponents.count > rootComps.count + 1 {
            courseDir = courseDir.deletingLastPathComponent()
        }
        let depthWithin = max(0, dirComps.count - courseDir.standardizedFileURL.pathComponents.count)

        return CourseContext(courseDir: underRoot ? courseDir : dir,
                             depthWithinCourse: underRoot ? depthWithin : 0,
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
