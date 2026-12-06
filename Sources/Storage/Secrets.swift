import CryptoKit
import Domain
import Foundation
import Security

package struct Secrets: Sendable {
    private let service: String

    package init(paths: WorkspacePaths) {
        let suffix = SHA256.hash(data: Data(paths.root.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        service = "app.codexswitchboard.credentials." + suffix
    }

    private func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id]
    }

    package func read(_ id: String) throws -> String? {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var answer: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &answer)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = answer as? Data,
              let value = String(data: bytes, encoding: .utf8) else { throw Failure.keychain }
        return value
    }

    package func set(_ value: String, for id: String) throws {
        let request = query(id)
        let bytes = Data(value.utf8)
        let status = SecItemUpdate(request as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Failure.keychain }
        var record = request
        record[kSecValueData as String] = bytes
        record[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        record[kSecAttrSynchronizable as String] = false
        guard SecItemAdd(record as CFDictionary, nil) == errSecSuccess else { throw Failure.keychain }
    }

    package func delete(_ id: String) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
    }

    package func check() throws {
        let probe = "doctor-" + UUID().uuidString
        try set("local-probe", for: probe)
        defer { try? delete(probe) }
        guard try read(probe) == "local-probe" else { throw Failure.keychain }
        try delete(probe)
    }
}
