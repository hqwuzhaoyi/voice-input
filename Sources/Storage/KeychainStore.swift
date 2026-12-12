import Foundation
import Security

/// Secure Keychain storage for `SecretKeyKind` API credentials.
final class KeychainStore: KeychainStoring, Sendable {
    private let service: String
    private let accessGroup: String?

    init(service: String = "com.shawn.voiceinput", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func baseQuery(for key: SecretKeyKind) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    func read(key: SecretKeyKind) throws -> String? {
        var query = baseQuery(for: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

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
        let query = baseQuery(for: key)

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
        let query = baseQuery(for: key)

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VoiceInputError.keychainError(status)
        }
    }
}
