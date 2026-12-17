import Foundation
import Security

/// Zugangsdaten (Server-URL + API-Token) im Schlüsselbund.
///
/// App und Teilen-Erweiterung teilen sich die Daten über eine gemeinsame Keychain-Gruppe
/// `<TeamID>.com.kernelguru.ipasource.shared`, sofern die Signatur das erlaubt (Wildcard-Profil
/// mit `keychain-access-groups = TEAMID.*`). Klappt das nicht, speichert jedes Ziel für sich.
enum Keychain {
    private static let service = "com.kernelguru.ipasource"
    private static let account = "credentials"
    private static let sharedSuffix = "com.kernelguru.ipasource.shared"

    struct Credentials: Codable, Equatable {
        var server: String
        var token: String
        var username: String?
    }

    /// Team-Präfix aus der Standard-Zugriffsgruppe dieses Prozesses (z. B. "ABCDE12345").
    private static var teamPrefix: String? = {
        let probe = "prefix-probe"
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: probe,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = Data("x".utf8)
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(query as CFDictionary, &result)
        }
        guard status == errSecSuccess,
              let attrs = result as? [String: Any],
              let group = attrs[kSecAttrAccessGroup as String] as? String,
              let dot = group.firstIndex(of: ".") else { return nil }
        return String(group[..<dot])
    }()

    private static var sharedGroup: String? {
        teamPrefix.map { "\($0).\(sharedSuffix)" }
    }

    private static func baseQuery(group: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }

    private static func read(group: String?) -> Credentials? {
        var q = baseQuery(group: group)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }

    @discardableResult
    private static func write(_ creds: Credentials, group: String?) -> Bool {
        guard let data = try? JSONEncoder().encode(creds) else { return false }
        SecItemDelete(baseQuery(group: group) as CFDictionary)
        var q = baseQuery(group: group)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func load() -> Credentials? {
        if let g = sharedGroup, let c = read(group: g) { return c }
        return read(group: nil)
    }

    static func save(_ creds: Credentials) {
        write(creds, group: nil)
        if let g = sharedGroup { write(creds, group: g) }
    }

    static func clear() {
        SecItemDelete(baseQuery(group: nil) as CFDictionary)
        if let g = sharedGroup { SecItemDelete(baseQuery(group: g) as CFDictionary) }
    }
}
