import Foundation
import Security
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// Identifies one Canvas account: base URL + the token that authenticates it.
/// The token itself is *never* stored in SwiftData — only its Keychain account key.
public struct CanvasEnvironment: Sendable, Hashable {
    public let baseURL: URL                 // https://canvas.school.edu
    public let keychainAccount: String      // stable key, e.g. archive UUID string

    public init(baseURL: URL, keychainAccount: String) {
        self.baseURL = baseURL
        self.keychainAccount = keychainAccount
    }

    public var apiRoot: URL { baseURL.appendingPathComponent("api/v1") }
}

public enum KeychainError: Error, Sendable {
    case unexpectedStatus(OSStatus)
    case notFound
    case dataEncoding
    case biometricsUnavailable
}

/// Keychain-backed store for Canvas Personal Access Tokens.
///
/// - Items are `kSecClassGenericPassword`, scoped to one service.
/// - `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` keeps tokens off backups
///   and iCloud Keychain while still allowing background sync after first unlock.
/// - Optionally gated behind `LAContext` (Touch ID / Optic ID / password) via a
///   `SecAccessControl` with `.userPresence`.
public struct KeychainTokenStore: Sendable {
    public let service: String

    public init(service: String = "app.canvasarchive.token") {
        self.service = service
    }

    // MARK: Write

    public func save(token: String, account: String, requireBiometrics: Bool) throws {
        guard let tokenData = token.data(using: .utf8) else { throw KeychainError.dataEncoding }

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)   // upsert semantics

        query[kSecValueData as String] = tokenData

        if requireBiometrics {
            var acError: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                [.userPresence],
                &acError
            ) else {
                throw KeychainError.biometricsUnavailable
            }
            query[kSecAttrAccessControl as String] = access
        } else {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    // MARK: Read

    /// - Parameter reason: shown in the biometric prompt when the item is ACL-gated.
    public func readToken(account: String, reason: String = "Unlock your Canvas token") throws -> String {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        #if canImport(LocalAuthentication)
        let ctx = LAContext()
        ctx.localizedReason = reason
        query[kSecUseAuthenticationContext as String] = ctx
        #endif

        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data, let token = String(data: data, encoding: .utf8) else {
                throw KeychainError.dataEncoding
            }
            return token
        case errSecItemNotFound:
            throw KeychainError.notFound
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func deleteToken(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}
