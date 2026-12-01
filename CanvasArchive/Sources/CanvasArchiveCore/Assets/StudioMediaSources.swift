import Foundation

// =============================================================================
// StudioMediaSources.swift
//
// Pure parsing of the several JSON shapes Canvas has used to describe a Studio
// / media-object video's downloadable renditions. Kept free of networking so it
// can be unit-tested against recorded payloads.
//
// Shapes handled:
//   1. `{ "media_sources": [ {url, content_type, height, …}, … ] }`
//      (media_attachments/:id/info, media_objects/:id)
//   2. `[ {url, content_type, height, …}, … ]`   (bare array)
//   3. a Canvas *file* object whose `content-type` / `content_type` is
//      `video/*` — Studio captures are stored as ordinary attachments, so
//      `files/:id` gives the .mp4 directly.
//   4. `{ "media_object": { "media_sources": [...] } }` wrapper
// =============================================================================

public struct StudioMediaSource: Sendable, Equatable {
    public var url: URL
    public var height: Int
    public var contentType: String?
    public init(url: URL, height: Int, contentType: String?) {
        self.url = url; self.height = height; self.contentType = contentType
    }
}

public enum StudioMediaSources {

    public static func parse(_ data: Data) -> [StudioMediaSource] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        return extract(json)
    }

    private static func extract(_ json: Any) -> [StudioMediaSource] {
        if let array = json as? [Any] {
            return array.compactMap { source(from: $0) }
        }
        guard let obj = json as? [String: Any] else { return [] }

        if let sources = obj["media_sources"] as? [Any] {
            let parsed = sources.compactMap { source(from: $0) }
            if !parsed.isEmpty { return parsed }
        }
        if let wrapped = obj["media_object"] {
            let parsed = extract(wrapped)
            if !parsed.isEmpty { return parsed }
        }
        // A file object: only counts when it is actually video.
        let type = (obj["content-type"] as? String) ?? (obj["content_type"] as? String)
        if let type, type.lowercased().hasPrefix("video/"),
           let s = source(from: obj, forcedType: type) {
            return [s]
        }
        return []
    }

    /// Renditions from a Studio perspective's `media.sources`: each carries a
    /// signed `download_url`, a `mime_type`, and its height under `metadata`.
    /// Studio's audio-only rendition in a perspective's `media.sources`, if any.
    static func audio(perspectiveSources any: Any?) -> URL? {
        guard let list = any as? [[String: Any]] else { return nil }
        for o in list {
            guard let type = o["mime_type"] as? String, type.lowercased().hasPrefix("audio/"),
                  let raw = o["download_url"] as? String, let url = URL(string: raw),
                  url.scheme?.lowercased() == "https" else { continue }
            return url
        }
        return nil
    }

    static func extract(perspectiveSources any: Any?) -> [StudioMediaSource] {
        guard let list = any as? [[String: Any]] else { return [] }
        return list.compactMap { o in
            guard let raw = o["download_url"] as? String, let url = URL(string: raw),
                  url.scheme?.lowercased() == "https" else { return nil }
            let type = o["mime_type"] as? String
            if let type, !type.lowercased().hasPrefix("video/") { return nil }
            let height = ((o["metadata"] as? [String: Any])?["height"] as? NSNumber)?.intValue ?? 0
            return StudioMediaSource(url: url, height: height, contentType: type)
        }
    }

    private static func source(from any: Any, forcedType: String? = nil) -> StudioMediaSource? {
        guard let o = any as? [String: Any],
              let raw = o["url"] as? String, !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { return nil }
        let type = forcedType ?? (o["content_type"] as? String) ?? (o["content-type"] as? String)
        // Skip audio-only and caption/track renditions.
        if let type, !type.lowercased().hasPrefix("video/") { return nil }
        let height: Int
        if let i = o["height"] as? Int { height = i }
        else if let s = o["height"] as? String, let i = Int(s) { height = i }
        else { height = 0 }
        return StudioMediaSource(url: url, height: height, contentType: type)
    }

    /// Choose the largest rendition at or under `maxHeight`; otherwise the
    /// smallest one available (better a lower-res copy than none).
    public static func choose(from sources: [StudioMediaSource], maxHeight: Int) -> StudioMediaSource? {
        guard !sources.isEmpty else { return nil }
        let under = sources.filter { $0.height > 0 && $0.height <= maxHeight }
        if let best = under.max(by: { $0.height < $1.height }) { return best }
        return sources.min { $0.height < $1.height }
    }
}
