//
//  ResumableDownload.swift
//  CanvasArchiveCore
//
//  Large downloads (lecture videos) that continue where they stopped.
//

import Foundation

/// A lecture video is hundreds of megabytes over home or campus Wi-Fi. When the
/// connection drops, the bytes already saved stay in `.<name>.part`, beside
/// `.<name>.part.etag` holding the server's version tag (ETag). The next
/// attempt, even with a freshly signed URL, asks only for the rest (`Range`),
/// and only if the file is unchanged (`If-Range`); a changed file comes whole
/// and replaces the partial. Without a version tag nothing is resumed: an
/// unchanged file couldn't be told from a re-uploaded one. Same rules as the
/// Windows/Linux port's `resume.py`.
public enum ResumableDownload {

    public enum Failure: Error, Equatable, Sendable {
        case http(status: Int)
    }

    static func partialURL(for dest: URL) -> URL {
        dest.deletingLastPathComponent().appendingPathComponent("." + dest.lastPathComponent + ".part")
    }

    static func tagURL(for dest: URL) -> URL {
        dest.deletingLastPathComponent().appendingPathComponent("." + dest.lastPathComponent + ".part.etag")
    }

    /// Bytes of `dest` already saved by an earlier, interrupted attempt.
    public static func partialSize(of dest: URL) -> Int64 {
        let size = try? FileManager.default.attributesOfItem(atPath: partialURL(for: dest).path)[.size] as? Int64
        return size ?? 0
    }

    /// Streams `url` to `dest`, continuing a partial download when the server
    /// allows it. A failure leaves the partial for the next attempt.
    @discardableResult
    public static func download(_ url: URL, to dest: URL,
                                configuration: URLSessionConfiguration = .ephemeral,
                                chunkSize: Int = 1 << 20) async throws -> Int64 {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = partialURL(for: dest), tagFile = tagURL(for: dest)
        let have = partialSize(of: dest)
        let knownTag = (try? String(contentsOf: tagFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var request = URLRequest(url: url)
        if have > 0, !knownTag.isEmpty {
            request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range")
            request.setValue(knownTag, forHTTPHeaderField: "If-Range")
        }
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            bytes.task.cancel()
            throw Failure.http(status: (response as? HTTPURLResponse)?.statusCode ?? -1)
        }

        let appending = http.statusCode == 206 && rangeStart(http) == have
        if !appending {
            // A whole file: new, changed since, or the server ignored Range.
            let tag = (http.value(forHTTPHeaderField: "ETag") ?? "").trimmingCharacters(in: .whitespaces)
            if tag.isEmpty { try? fm.removeItem(at: tagFile) } else { try Data(tag.utf8).write(to: tagFile) }
            guard fm.createFile(atPath: part.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: part.path])
            }
        }
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        if appending { try handle.seekToEnd() }

        var buffer = Data()
        buffer.reserveCapacity(chunkSize)
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= chunkSize {
                    try handle.write(contentsOf: buffer)   // saved progress survives a drop
                    buffer.removeAll(keepingCapacity: true)
                }
            }
        } catch {
            try? handle.write(contentsOf: buffer)          // keep what arrived before the drop
            throw error
        }
        try handle.write(contentsOf: buffer)
        try handle.close()

        let size = partialSize(of: dest)
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: part, to: dest)
        try? fm.removeItem(at: tagFile)
        return size
    }

    private static func rangeStart(_ http: HTTPURLResponse) -> Int64? {
        // "bytes 50000-102399/102400"
        guard let value = http.value(forHTTPHeaderField: "Content-Range"),
              let dash = value.firstIndex(of: "-") else { return nil }
        return Int64(value[..<dash].split(separator: " ").last ?? "")
    }
}
