import Foundation
import Security

/// Secure macOS Keychain storage for `SecretKeyKind` API credentials.
final class KeychainStore: KeychainStoring, Sendable {
    private let service: String

    init(service: String = "com.shawn.voiceinput") {
        self.service = service
    }

    func read(key: SecretKeyKind) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw VoiceInputError.keychainError(status)
        }
        guard let data = item as? Data else {
            throw VoiceInputError.keychainError(errSecDecode)
        }
        guard let string = String(data: data, encoding: .utf8) else {
            throw VoiceInputError.keychainError(errSecDecode)
        }
        return string
    }

    func save(_ value: String, for key: SecretKeyKind) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw VoiceInputError.keychainError(addStatus)
            }
            return
        }

        throw VoiceInputError.keychainError(updateStatus)
    }

    func delete(key: SecretKeyKind) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VoiceInputError.keychainError(status)
        }
    }
}
