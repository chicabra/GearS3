import Foundation
import Security

/// API keys never leave the iPhone except to the provider they belong to.
enum Keychain {
    private static func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "GearBridge", kSecAttrAccount as String: name]
    }
    static func read(_ name: String) -> String {
        var q = query(name)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    static func write(_ name: String, _ value: String) {
        SecItemDelete(query(name) as CFDictionary)
        guard !value.isEmpty else { return }
        var q = query(name)
        q[kSecValueData as String] = Data(value.utf8)
        // Readable with the phone locked in a pocket, once unlocked after a restart.
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}
