import Foundation
import Security

// =============================================================================
// CanvasAuthentication.swift
//
// Pluggable authentication seam for the networking layer. `CanvasAPIClient`
// (and the lighter-weight `CanvasAPIService`) hold a `CanvasAuthenticator`
// instead of hardcoding a scheme, so a Personal-Access-Token Bearer flow and a
// browser-session cookie flow can share one client. The cookie flow exists for
// the Safari Web Extension handoff described in README §6 "Xcode integration"
// — `content.js` captures the current Canvas session's cookies and posts them
// to the app as an alternative to asking the student for a PAT.
//
// No production credentials or environment-specific bypasses live here: every
// concrete authenticator is fed its secret through `CredentialStore` (Keychain
// in production, in-memory in tests) or an explicit value the *caller*
// supplies at runtime. Nothing is baked into source.
// =============================================================================

// MARK: - CredentialStore

/// Abstracts secure persistence of a single opaque secret (a PAT, a serialized
/// cookie jar, ...) behind an account key. Authenticators depend on this
/// protocol, not on Keychain directly, so tests substitute an in-memory store
/// and the app substitutes `KeychainCredentialStore`.
public protocol CredentialStore: Sendable {
    func read(account: String) throws -> String
    func save(_ value: String, account: String) throws
    func delete(account: String) throws
}

public enum CredentialStoreError: Error, Sendable, Equatable {
    case notFound
    case unexpectedStatus(OSStatus)
    case dataEncoding
}

/// Keychain-backed `CredentialStore`. Same access-control posture as
/// `KeychainTokenStore` (`kSecClassGenericPassword`,
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) generalised to any
/// string secret — a Bearer token and a session-cookie blob live under
/// different `service` namespaces in the same Keychain.
public struct KeychainCredentialStore: CredentialStore {
    public let service: String

    public init(service: String) {
        self.service = service
    }

    public func read(account: String) throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data, let value = String(data: data, encoding: .utf8) else {
                throw CredentialStoreError.dataEncoding
            }
            return value
        case errSecItemNotFound:
            throw CredentialStoreError.notFound
        default:
            throw CredentialStoreError.unexpectedStatus(status)
        }
    }

    public func save(_ value: String, account: String) throws {
        guard let data = value.data(using: .utf8) else { throw CredentialStoreError.dataEncoding }

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)   // upsert semantics

        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw CredentialStoreError.unexpectedStatus(status) }
    }

    public func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.unexpectedStatus(status)
        }
    }
}

/// In-memory `CredentialStore` — the test double. Never used outside test
/// targets; nothing in the shipping app should hold a secret in a plain
/// dictionary. `CredentialStore`'s methods are synchronous (so a real
/// authenticator doesn't need `await` just to read a Keychain item already
/// cached in-process), so this is a lock-guarded class rather than an actor —
/// same shape as `AuthStrippingSessionDelegate`'s `@unchecked Sendable` + lock.
public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    public init(seed: [String: String] = [:]) {
        self.values = seed
    }

    public func read(account: String) throws -> String {
        lock.lock(); defer { lock.unlock() }
        guard let value = values[account] else { throw CredentialStoreError.notFound }
        return value
    }

    public func save(_ value: String, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        values[account] = value
    }

    public func delete(account: String) throws {
        lock.lock(); defer { lock.unlock() }
        values.removeValue(forKey: account)
    }
}

// MARK: - CanvasAuthenticator

public enum CanvasAuthenticationError: Error, Sendable, Equatable {
    /// The store has no credential yet, or it can't be decoded — the caller
    /// needs to sign in / recapture the session before retrying.
    case credentialUnavailable
}

/// A pluggable strategy for attaching Canvas authentication to an outgoing
/// request. `CanvasAPIClient` and `CanvasAPIService` both hold one of these,
/// so a PAT-based Bearer flow and a browser-session cookie flow are
/// interchangeable at the call site.
public protocol CanvasAuthenticator: Sendable {
    /// Return a copy of `request` with auth headers attached.
    func authorize(_ request: URLRequest) async throws -> URLRequest

    /// Called after a 401 so a cached credential is re-read from the store on
    /// the next attempt instead of retried unchanged.
    func invalidateCachedCredential() async
}

// MARK: - BearerTokenAuthenticator

/// `Authorization: Bearer <token>` from a Canvas Personal Access Token.
/// Serializes the first credential read behind an actor so a biometric-gated
/// Keychain item prompts at most once per client lifetime, then caches it.
public actor BearerTokenAuthenticator: CanvasAuthenticator {
    private let store: any CredentialStore
    private let account: String
    private var cached: String?

    public init(store: any CredentialStore, account: String) {
        self.store = store
        self.account = account
    }

    public func authorize(_ request: URLRequest) async throws -> URLRequest {
        let token = try resolvedToken()
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    public func invalidateCachedCredential() async {
        cached = nil
    }

    private func resolvedToken() throws -> String {
        if let cached { return cached }
        let value: String
        do {
            value = try store.read(account: account)
        } catch {
            throw CanvasAuthenticationError.credentialUnavailable
        }
        guard !value.isEmpty else { throw CanvasAuthenticationError.credentialUnavailable }
        cached = value
        return value
    }
}

// MARK: - SessionCookieAuthenticator

/// `Cookie` + `X-CSRF-Token` from a captured browser session — the Safari Web
/// Extension handoff path (README §6) for institutions where a student can't
/// self-issue a Personal Access Token.
public actor SessionCookieAuthenticator: CanvasAuthenticator {

    /// A captured Canvas session. `cookies` is whatever the extension scraped
    /// (`canvas_session`, `_csrf_token`, any CDN/WAF cookies the origin
    /// requires); `csrfToken` is sent back verbatim as `X-CSRF-Token` because
    /// Canvas's Rails stack rejects state-changing requests without it.
    public struct Session: Codable, Sendable, Equatable {
        public var cookies: [String: String]
        public var csrfToken: String?

        public init(cookies: [String: String], csrfToken: String? = nil) {
            self.cookies = cookies
            self.csrfToken = csrfToken
        }

        /// Parse a raw `Cookie:` header value as copied from a browser's dev
        /// tools / network inspector (`"a=1; b=2; c=3"`) into a `Session`. If
        /// `csrfToken` isn't supplied explicitly, this falls back to whatever
        /// value came in under Canvas's own `_csrf_token` cookie, since that's
        /// the same value the Rails stack expects echoed back as
        /// `X-CSRF-Token`.
        public init(rawCookieHeader: String, csrfToken: String? = nil) {
            var cookies: [String: String] = [:]
            for part in rawCookieHeader.split(separator: ";") {
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, let eq = trimmed.firstIndex(of: "=") else { continue }
                let key = String(trimmed[trimmed.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
                let value = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty else { continue }
                cookies[key] = value
            }
            self.cookies = cookies
            self.csrfToken = csrfToken?.isEmpty == false ? csrfToken : cookies["_csrf_token"]
        }
    }

    private enum Source: Sendable {
        case fixed(Session)
        case store(any CredentialStore, account: String)
    }

    private let source: Source
    private var cached: Session?

    /// Session supplied directly by the caller (e.g. already decoded from the
    /// extension's native-messaging payload for this run).
    public init(session: Session) {
        self.source = .fixed(session)
    }

    /// Session persisted as JSON in a `CredentialStore` (e.g. Keychain), read
    /// lazily and cached for the authenticator's lifetime.
    public init(store: any CredentialStore, account: String) {
        self.source = .store(store, account: account)
    }

    public func authorize(_ request: URLRequest) async throws -> URLRequest {
        let session = try resolvedSession()
        var request = request
        request.setValue(Self.cookieHeader(from: session.cookies), forHTTPHeaderField: "Cookie")
        if let csrf = session.csrfToken, !csrf.isEmpty {
            request.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token")
        }
        return request
    }

    public func invalidateCachedCredential() async {
        cached = nil
    }

    private func resolvedSession() throws -> Session {
        if let cached { return cached }
        let session: Session
        switch source {
        case .fixed(let fixed):
            session = fixed
        case .store(let store, let account):
            guard let raw = try? store.read(account: account),
                  let data = raw.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(Session.self, from: data)
            else { throw CanvasAuthenticationError.credentialUnavailable }
            session = decoded
        }
        guard !session.cookies.isEmpty else { throw CanvasAuthenticationError.credentialUnavailable }
        cached = session
        return session
    }

    /// Sorted by key for deterministic, testable output — Canvas doesn't care
    /// about cookie ordering.
    static func cookieHeader(from cookies: [String: String]) -> String {
        cookies.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }
}
