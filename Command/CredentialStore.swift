import Foundation
import Security

/// Stores the credential that iMCP issued to `imcp` in the login keychain.
///
/// A command-line tool has no provisioning profile,
/// so it can't use the data protection keychain that the app uses.
enum CredentialStore {
    static let service = "com.jkzh40.imcp"
    static let account = "client-credential"

    struct KeychainError: Swift.Error, CustomStringConvertible {
        let operation: String
        let status: OSStatus

        var description: String {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain \(operation) failed: \(message)"
        }
    }

    private static var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }

    /// Returns the stored credential, or `nil` if there isn't one.
    static func read() throws -> String? {
        var lookup = query
        lookup[kSecReturnData] = true
        lookup[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError(operation: "read", status: errSecDecode) }
            return String(decoding: data, as: UTF8.self)
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError(operation: "read", status: status)
        }
    }

    /// Stores `credential`, replacing any stored credential.
    static func save(_ credential: String) throws {
        let data = Data(credential.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = query
            item[kSecValueData] = data
            item[kSecAttrLabel] = "imcp client credential"
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(operation: "add", status: added) }
        default:
            throw KeychainError(operation: "update", status: status)
        }
    }

    /// Deletes the stored credential and returns whether there was one.
    static func delete() throws -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw KeychainError(operation: "delete", status: status)
        }
    }
}
