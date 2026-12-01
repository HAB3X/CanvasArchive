import Testing
import Foundation
@testable import CanvasArchiveCore

/// Serves `body`; can drop the connection after `cutAfter` bytes, and honours
/// Range + If-Range the way S3/CloudFront do.
private final class ResumingServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var etag = "\"v1\""
    nonisolated(unsafe) static var cutAfter: Int?
    nonisolated(unsafe) static var ranges: [String?] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let range = request.value(forHTTPHeaderField: "Range")
        Self.ranges.append(range)
        var start = 0
        if let range, request.value(forHTTPHeaderField: "If-Range") == Self.etag, !Self.etag.isEmpty {
            start = Int(range.dropFirst("bytes=".count).dropLast()) ?? 0
        }
        let rest = Self.body.subdata(in: start..<Self.body.count)
        var headers = ["Content-Length": "\(rest.count)"]
        if !Self.etag.isEmpty { headers["ETag"] = Self.etag }
        if start > 0 { headers["Content-Range"] = "bytes \(start)-\(Self.body.count - 1)/\(Self.body.count)" }
        let response = HTTPURLResponse(url: request.url!, statusCode: start > 0 ? 206 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let cut = Self.cutAfter {
            Self.cutAfter = nil   // only the first request is cut off
            client?.urlProtocol(self, didLoad: rest.prefix(cut))
            // A real drop comes a while after the last bytes arrived.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
            return
        }
        client?.urlProtocol(self, didLoad: rest)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Resuming a cut-off download", .serialized)
struct ResumableDownloadTests {

    private let body = Data((0..<102_400).map { UInt8($0 % 251) })

    private var stubbed: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumingServer.self]
        return configuration
    }

    private func fresh(etag: String = "\"v1\"", cutAfter: Int?) throws -> URL {
        ResumingServer.body = body
        ResumingServer.etag = etag
        ResumingServer.cutAfter = cutAfter
        ResumingServer.ranges = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Lecture 1.mp4")
    }

    @Test("A cut-off download continues where it stopped, even with a newly signed URL")
    func continues() async throws {
        let dest = try fresh(cutAfter: 50_000)
        await #expect(throws: (any Error).self) {
            try await ResumableDownload.download(URL(string: "https://cdn.example.com/x.mp4?sig=1")!, to: dest,
                                                 configuration: stubbed, chunkSize: 4096)
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        #expect(ResumableDownload.partialSize(of: dest) == 50_000)   // everything that arrived before the drop

        try await ResumableDownload.download(URL(string: "https://cdn.example.com/x.mp4?sig=2")!, to: dest,
                                             configuration: stubbed, chunkSize: 4096)
        #expect(try Data(contentsOf: dest) == body)
        #expect(ResumingServer.ranges == [nil, "bytes=50000-"])
        #expect(ResumableDownload.partialSize(of: dest) == 0)
    }

    @Test("A file changed since starts again")
    func changedFileStartsAgain() async throws {
        let dest = try fresh(cutAfter: 50_000)
        await #expect(throws: (any Error).self) {
            try await ResumableDownload.download(URL(string: "https://cdn.example.com/x.mp4")!, to: dest,
                                                 configuration: stubbed, chunkSize: 4096)
        }
        ResumingServer.etag = "\"v2\""
        try await ResumableDownload.download(URL(string: "https://cdn.example.com/x.mp4")!, to: dest,
                                             configuration: stubbed, chunkSize: 4096)
        #expect(try Data(contentsOf: dest) == body)
    }

    @Test("Without a version tag nothing is resumed")
    func noTagNoResume() async throws {
        let dest = try fresh(etag: "", cutAfter: 50_000)
        await #expect(throws: (any Error).self) {
            try await ResumableDownload.download(URL(string: "https://cdn.example.com/x.mp4")!, to: dest,
                                                 configuration: stubbed, chunkSize: 4096)
        }
        try await ResumableDownload.download(URL(string: "https://cdn.example.com/x.mp4")!, to: dest,
                                             configuration: stubbed, chunkSize: 4096)
        #expect(try Data(contentsOf: dest) == body)
        #expect(ResumingServer.ranges == [nil, nil])
    }
}
