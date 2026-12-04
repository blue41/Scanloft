import Foundation
import Security

/// Keeps the user's Claude API key in the Keychain: encrypted by iOS, readable only while
/// the phone is unlocked, never copied to another device or a backup. The key is never
/// written to a file, a preference, a log or anything the web viewer serves.
struct ClaudeKeyStore {
    var service = "dev.scanloft.claude-api-key"
    private let account = "default"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    var hasKey: Bool { load() != nil }

    func load() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    /// Saves the key, replacing any earlier one. Returns false if the Keychain refused it.
    @discardableResult
    func save(_ key: String) -> Bool {
        let cleaned = ClaudeKeyStore.cleaned(key)
        guard !cleaned.isEmpty else { return false }
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(cleaned.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    func remove() {
        SecItemDelete(query as CFDictionary)
    }

    /// A pasted key often arrives with spaces or a line break around it.
    static func cleaned(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Enough of the key to recognise it by, without showing it.
    static func masked(_ key: String) -> String {
        key.count > 12 ? "\(key.prefix(7))…\(key.suffix(4))" : "saved"
    }
}
