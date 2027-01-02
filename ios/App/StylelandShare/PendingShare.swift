import Foundation
import Security
import os

/// Paylaş menüsünden gelen ve henüz açılmamış bağlantı. Uzantı yazar, uygulama ilk açılışta okuyup siler.
/// Apple paylaşım uzantısının uygulamayı açmasına izin vermediği için ortak anahtar zinciri kullanılır
/// (ek izin istemez, cihazdan çıkmaz). Bir günden eski bağlantı yok sayılır.
enum PendingShare {
    #if DEBUG
    static func log(_ s: String) { Logger(subsystem: "styleland", category: "paylas").notice("PAYLAS_AC \(s, privacy: .public)") }
    #endif

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "styleland.paylas",
         kSecAttrAccount as String: "bekleyen",
         kSecAttrAccessGroup as String: "F73TYBQ5XR.app.styleland.social"]
    }

    static func save(_ text: String) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: ["t": text, "d": Date().timeIntervalSince1970]) else { return false }
        SecItemDelete(query as CFDictionary)
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        #if DEBUG
        log("kayıt \(status)")
        #endif
        return status == errSecSuccess
    }

    static func take() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        SecItemDelete(query as CFDictionary)
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = o["t"] as? String, let at = o["d"] as? Double,
              abs(Date().timeIntervalSince1970 - at) < 86_400 else { return nil }
        return text
    }
}
