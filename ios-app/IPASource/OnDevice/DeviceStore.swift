import Foundation
import Security

/// Daten für „auf diesem iPhone“: eigene Pairing-Datei und importierte Zertifikate.
/// Dateien liegen in Application Support (nur bei entsperrtem Gerät lesbar), Passwörter im Schlüsselbund.
@MainActor
final class DeviceStore: ObservableObject {
    static let shared = DeviceStore()

    struct Pairing: Codable, Equatable {
        var udid: String
        var name: String
        var model: String
        var ios: String
        var identifier: String
        var hostName: String
        var rpPort: Int
        var created: Date
        var uploadedPairingID: Int?
    }

    struct LocalCert: Codable, Identifiable, Equatable {
        var id: String
        var name: String
        var team: String
        var expires: Date?
        var profileName: String
        var profileExpires: Date?
        var appID: String
        var hasNetworkExtension: Bool
    }

    @Published private(set) var pairing: Pairing?
    @Published private(set) var certs: [LocalCert] = []

    let dir: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("OnDevice", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("certs"), withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        pairing = load("pairing.json")
        certs = load("certs.json") ?? []
    }

    // MARK: - Speicher

    private func load<T: Decodable>(_ name: String) -> T? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(T.self, from: d)
    }

    private func save<T: Encodable>(_ value: T, _ name: String) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(value) {
            try? d.write(to: dir.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    // MARK: - Pairing

    var pairingFileURL: URL { dir.appendingPathComponent("device.rppairing") }

    var pairingData: Data? { try? Data(contentsOf: pairingFileURL) }

    func setPairing(_ p: Pairing, data: Data) throws {
        try data.write(to: pairingFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        pairing = p
        save(p, "pairing.json")
    }

    func update(_ change: (inout Pairing) -> Void) {
        guard var p = pairing else { return }
        change(&p)
        pairing = p
        save(p, "pairing.json")
    }

    func clearPairing() {
        try? FileManager.default.removeItem(at: pairingFileURL)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("pairing.json"))
        pairing = nil
    }

    // MARK: - Zertifikate (.p12 + .mobileprovision)

    struct Identity {
        let keyDER: Data
        let certDER: Data
        let chainDER: [Data]
        let profile: Data
    }

    private func certDir(_ id: String) -> URL { dir.appendingPathComponent("certs/\(id)", isDirectory: true) }

    /// Prüft und speichert ein Zertifikatspaar.
    func importCert(p12: Data, password: String, profile: Data) throws -> LocalCert {
        let ident = try Self.open(p12: p12, password: password)
        guard let info = ProfileInfo(profile) else { throw Core.Failure(message: "Das Provisioning-Profil ist ungültig.") }
        let certName = SecCertificateCreateWithData(nil, ident.certDER as CFData)
            .flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? info.name
        let id = UUID().uuidString
        let d = certDir(id)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try p12.write(to: d.appendingPathComponent("cert.p12"), options: .completeFileProtectionUntilFirstUserAuthentication)
        try profile.write(to: d.appendingPathComponent("embedded.mobileprovision"), options: .completeFileProtectionUntilFirstUserAuthentication)
        Keychain.setSecret(password, account: "p12-\(id)")
        let c = LocalCert(id: id, name: certName, team: info.teamName.isEmpty ? info.teamID : "\(info.teamName) (\(info.teamID))",
                          expires: info.expires, profileName: info.name, profileExpires: info.expires,
                          appID: info.appID, hasNetworkExtension: info.hasNetworkExtension)
        certs.append(c)
        save(certs, "certs.json")
        return c
    }

    func deleteCert(_ c: LocalCert) {
        try? FileManager.default.removeItem(at: certDir(c.id))
        Keychain.setSecret(nil, account: "p12-\(c.id)")
        certs.removeAll { $0.id == c.id }
        save(certs, "certs.json")
    }

    func identity(for c: LocalCert) throws -> Identity {
        let d = certDir(c.id)
        let p12 = try Data(contentsOf: d.appendingPathComponent("cert.p12"))
        let profile = try Data(contentsOf: d.appendingPathComponent("embedded.mobileprovision"))
        var ident = try Self.open(p12: p12, password: Keychain.secret(account: "p12-\(c.id)") ?? "")
        ident = Identity(keyDER: ident.keyDER, certDER: ident.certDER, chainDER: ident.chainDER, profile: profile)
        return ident
    }

    /// .p12 mit dem Security-Framework öffnen: privater Schlüssel (PKCS#1) + Zertifikat + Kette als DER.
    nonisolated static func open(p12: Data, password: String) throws -> Identity {
        var items: CFArray?
        let status = SecPKCS12Import(p12 as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        guard status == errSecSuccess else {
            throw Core.Failure(message: status == errSecAuthFailed ? "Falsches Passwort für die .p12-Datei." : "Die .p12-Datei lässt sich nicht öffnen (\(status)).")
        }
        guard let first = (items as? [[String: Any]])?.first,
              let idRef = first[kSecImportItemIdentity as String] else {
            throw Core.Failure(message: "Kein Schlüssel in der .p12-Datei.")
        }
        let identity = idRef as! SecIdentity
        var key: SecKey?
        var cert: SecCertificate?
        SecIdentityCopyPrivateKey(identity, &key)
        SecIdentityCopyCertificate(identity, &cert)
        guard let key, let cert else { throw Core.Failure(message: "Schlüssel oder Zertifikat fehlt in der .p12-Datei.") }
        var err: Unmanaged<CFError>?
        guard let keyData = SecKeyCopyExternalRepresentation(key, &err) as Data? else {
            throw Core.Failure(message: "Privater Schlüssel nicht lesbar: \(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        let certDER = SecCertificateCopyData(cert) as Data
        let chain = ((first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? [])
            .map { SecCertificateCopyData($0) as Data }
            .filter { $0 != certDER }
        return Identity(keyDER: keyData, certDER: certDER, chainDER: chain, profile: Data())
    }
}

/// Liest die wichtigsten Felder eines .mobileprovision (CMS-Hülle um eine Plist).
struct ProfileInfo {
    let name: String
    let teamID: String
    let teamName: String
    let appID: String
    let expires: Date?
    let devices: [String]
    let hasNetworkExtension: Bool

    init?(_ data: Data) {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        guard let pl = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return nil }
        let ent = pl["Entitlements"] as? [String: Any] ?? [:]
        name = pl["Name"] as? String ?? "Profil"
        teamID = (pl["TeamIdentifier"] as? [String])?.first ?? ""
        teamName = pl["TeamName"] as? String ?? ""
        appID = ent["application-identifier"] as? String ?? ""
        expires = pl["ExpirationDate"] as? Date
        devices = pl["ProvisionedDevices"] as? [String] ?? []
        hasNetworkExtension = ent["com.apple.developer.networking.networkextension"] != nil
    }
}

extension Keychain {
    private static let secretService = "com.kernelguru.ipasource.secret"

    static func setSecret(_ value: String?, account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: secretService, kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        guard let value else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func secret(account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: secretService,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
}
