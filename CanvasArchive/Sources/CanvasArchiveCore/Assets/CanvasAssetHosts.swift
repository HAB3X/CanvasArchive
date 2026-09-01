import Foundation

// =============================================================================
// CanvasAssetHosts.swift
//
// Hosts that serve Canvas-associated *binary assets* (RCE image uploads, the
// file CDN, inst-fs nodes, Canvas Studio media) but are NOT the Canvas API
// host. Canvas page bodies frequently carry fully-formed `<img src>` /
// `<source src>` URLs pointing straight at these — an S3 bucket or a
// CloudFront distribution — with no `/files/:id/download` indirection. The
// reference resolver has to recognise them as fetchable, and the download
// pipeline has to fetch them with NO `Authorization` header (they are
// pre-signed or public; a stray Canvas bearer token makes S3 answer `400`).
//
// Pure + `Sendable`.
// =============================================================================

public enum CanvasAssetHosts {

    /// `true` when `host` is a known Canvas upload bucket, file CDN, inst-fs
    /// node, or Canvas Studio media host — i.e. somewhere a Canvas body
    /// legitimately points an asset at, that we should localise.
    public static func isDownloadableAssetHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }

        // Canvas upload buckets:
        //   instructure-uploads.s3.amazonaws.com
        //   instructure-uploads-apse2.s3.ap-southeast-2.amazonaws.com
        //   inst-fs-iad-prod.inscloud.net
        if h.hasSuffix(".amazonaws.com") && h.contains("instructure") { return true }

        // CloudFront distributions Canvas fronts its RCE assets with
        // (e.g. du11hjcvx0uqb.cloudfront.net).
        if h.hasSuffix(".cloudfront.net") { return true }

        // Canvas' per-tenant user-content domain — where the RCE serves pasted
        // images and inline attachments (`ENV.files_domain`, e.g.
        // `cluster200.canvas-user-content.com`). This is the common case for a
        // decorative `<img>` in a page body and was the gap behind "the image
        // shows as a broken box but the sync log has no failure".
        if h == "canvas-user-content.com" || h.hasSuffix(".canvas-user-content.com") { return true }

        // Instructure cloud gateway (rich-content service, LTI asset hosts).
        if h == "inscloudgate.net" || h.hasSuffix(".inscloudgate.net") { return true }

        // Any Instructure-operated S3 bucket, however the region/name is spelled.
        if h.hasSuffix(".amazonaws.com") && (h.contains("instructure") || h.contains("canvas")) { return true }

        // inst-fs (Instructure File Service) nodes.
        if h.hasSuffix(".inscloud.net") || h.hasPrefix("inst-fs-") { return true }

        // Canvas Studio / Arc media hosts (griffith-prod.instructuremedia.com …).
        if h == "instructuremedia.com" || h.hasSuffix(".instructuremedia.com") { return true }

        return false
    }

    /// Best-effort filesystem extension for a downloaded asset: declared
    /// content type first, then the URL path. `nil` when nothing usable is
    /// available (the caller keeps whatever name it already planned).
    public static func fileExtension(forContentType contentType: String?, url: URL?) -> String? {
        if let raw = contentType?.lowercased()
            .split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces),
           let ext = extByMIME[raw] {
            return ext
        }
        if let ext = url?.pathExtension.lowercased(), !ext.isEmpty, ext.count <= 5,
           ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return ext
        }
        return nil
    }

    private static let extByMIME: [String: String] = [
        "application/pdf": "pdf",
        "application/msword": "doc",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
        "application/vnd.ms-excel": "xls",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
        "application/vnd.ms-powerpoint": "ppt",
        "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
        "application/vnd.oasis.opendocument.text": "odt",
        "application/vnd.oasis.opendocument.spreadsheet": "ods",
        "application/vnd.oasis.opendocument.presentation": "odp",
        "application/zip": "zip",
        "application/x-zip-compressed": "zip",
        "application/rtf": "rtf",
        "text/rtf": "rtf",
        "text/plain": "txt",
        "text/csv": "csv",
        "text/html": "html",
        "image/png": "png",
        "image/jpeg": "jpg",
        "image/gif": "gif",
        "image/webp": "webp",
        "image/svg+xml": "svg",
        "image/bmp": "bmp",
        "image/tiff": "tif",
        "video/mp4": "mp4",
        "video/quicktime": "mov",
        "video/webm": "webm",
        "audio/mpeg": "mp3",
        "audio/mp4": "m4a",
        "audio/x-m4a": "m4a",
        "audio/wav": "wav",
        "audio/x-wav": "wav",
    ]
}
