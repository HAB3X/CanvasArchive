import Testing
import Foundation
@testable import CanvasArchiveCore

/// Answers every request with 200 "ok", recording which hosts were asked.
private final class BouncingProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requestedHosts: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.requestedHosts.append(url.host() ?? "")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("ok".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Downloads never reach the home network", .serialized)
struct NetworkAddressGuardTests {

    @Test("Private, loopback, link-local and shared addresses are not public")
    func classify() {
        for address in ["10.0.0.1", "127.0.0.1", "169.254.1.1", "172.20.0.1", "192.168.1.1", "100.64.0.9",
                        "0.0.0.0", "224.0.0.1", "::1", "fe80::1%en0", "fd00::1", "::ffff:192.168.1.1", "nonsense"] {
            #expect(!NetworkAddressGuard.isPublic(address), "\(address)")
        }
        for address in ["93.184.216.34", "1.1.1.1", "172.32.0.1", "2606:4700:4700::1111"] {
            #expect(NetworkAddressGuard.isPublic(address), "\(address)")
        }
    }

    private let addresses: NetworkAddressGuard.Lookup = { host in
        ["router.home": ["192.168.1.1"], "cdn.example.com": ["93.184.216.34"]][host] ?? []
    }

    private var stubbed: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BouncingProtocol.self]
        return configuration
    }

    @Test("A link to a private address is refused before anything is sent")
    func refusesPrivateLink() async throws {
        BouncingProtocol.requestedHosts = []
        await #expect(throws: CanvasAPIError.self) {
            _ = try await RemoteAssetFetch.fetch(URL(string: "http://router.home/cam.jpg")!,
                                                 lookup: addresses, configuration: stubbed)
        }
        #expect(BouncingProtocol.requestedHosts.isEmpty)
    }

    @Test("A redirect into the home network is declined; one to the internet goes ahead")
    func redirectGuard() async throws {
        let guardian = PrivateRedirectGuard(lookup: addresses)
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: URL(string: "https://cdn.example.com/bounce")!)
        let bounce = HTTPURLResponse(url: URL(string: "https://cdn.example.com/bounce")!, statusCode: 302,
                                     httpVersion: nil, headerFields: nil)!
        let toCDN = URLRequest(url: URL(string: "https://cdn.example.com/pic.png")!)
        let toRouter = URLRequest(url: URL(string: "http://router.home/admin")!)

        #expect(await guardian.urlSession(session, task: task, willPerformHTTPRedirection: bounce, newRequest: toCDN) == toCDN)
        #expect(guardian.blockedHost == nil)
        #expect(await guardian.urlSession(session, task: task, willPerformHTTPRedirection: bounce, newRequest: toRouter) == nil)
        #expect(guardian.blockedHost == "router.home")
        session.invalidateAndCancel()
    }

    @Test("A public link is fetched")
    func fetchesPublic() async throws {
        let (data, response) = try await RemoteAssetFetch.fetch(URL(string: "https://cdn.example.com/pic.png")!,
                                                                lookup: addresses, configuration: stubbed)
        #expect(response.statusCode == 200 && data == Data("ok".utf8))
    }
}
