//
//  NetworkAddressGuard.swift
//  CanvasArchiveCore
//
//  Keeps downloads from somebody else's page off the student's own network.
//

import Foundation

/// A page body can point an `<img>` at any address, including the student's
/// router or printer (`http://192.168.1.1/...`). Fetching it would reach their
/// home or campus network on that page author's behalf, so links outside Canvas
/// that resolve to a non-public address are refused. Same rule as the
/// Windows/Linux port's `non_public_address`.
public enum NetworkAddressGuard {

    public typealias Lookup = @Sendable (String) -> [String]

    /// The first address `host` resolves to that isn't on the public internet,
    /// or nil. A name that doesn't resolve returns nil: the request itself then
    /// fails and says why.
    public static func nonPublicAddress(of host: String, lookup: Lookup = resolve) -> String? {
        lookup(host).first { !isPublic($0) }
    }

    /// Every address the system resolver gives for `host`.
    @Sendable public static func resolve(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        var out: [String] = []
        for node in sequence(first: first, next: { $0.pointee.ai_next }) {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(node.pointee.ai_addr, node.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: buffer))
            }
        }
        return out
    }

    /// Whether a numeric IPv4 or IPv6 address is on the public internet.
    /// Anything unparseable counts as not public.
    public static func isPublic(_ address: String) -> Bool {
        let bare = address.split(separator: "%", maxSplits: 1).first.map(String.init) ?? address
        var v4 = in_addr()
        if inet_pton(AF_INET, bare, &v4) == 1 {
            return isPublicV4(withUnsafeBytes(of: v4.s_addr) { Array($0) })
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            return isPublicV6(withUnsafeBytes(of: v6) { Array($0) })
        }
        return false
    }

    private static func isPublicV4(_ b: [UInt8]) -> Bool {
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _): return false                 // this network, private, loopback
        case (100, 64...127): return false                           // carrier-grade NAT
        case (169, 254): return false                                // link-local
        case (172, 16...31): return false                            // private
        case (192, 168): return false                                // private
        case (198, 18...19): return false                            // benchmarking
        case (192, 0) where b[2] == 0 || b[2] == 2: return false     // IETF, documentation
        case (198, 51) where b[2] == 100: return false                // documentation
        case (203, 0) where b[2] == 113: return false                // documentation
        case (224...255, _): return false                            // multicast, reserved, broadcast
        default: return true
        }
    }

    private static func isPublicV6(_ b: [UInt8]) -> Bool {
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
            return isPublicV4(Array(b[12..<16]))                     // IPv4-mapped
        }
        if b[0..<15].allSatisfy({ $0 == 0 }) { return false }        // :: and ::1
        if b[0] & 0xfe == 0xfc { return false }                      // unique local fc00::/7
        if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return false }      // link-local fe80::/10
        if b[0] == 0xff { return false }                             // multicast
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8 { return false }   // documentation
        return true
    }
}

/// Refuses a redirect into a non-public address, so a public link can't
/// bounce a fetch into the home network.
final class PrivateRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lookup: NetworkAddressGuard.Lookup
    private let lock = NSLock()
    private var refusedHost: String?   // guarded by `lock`

    init(lookup: @escaping NetworkAddressGuard.Lookup) {
        self.lookup = lookup
    }

    var blockedHost: String? { lock.withLock { refusedHost } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let host = request.url?.host(), NetworkAddressGuard.nonPublicAddress(of: host, lookup: lookup) != nil
        else { return request }
        lock.withLock { refusedHost = host }
        return nil
    }
}
