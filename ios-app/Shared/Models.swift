import Foundation

// Antwortformate der ipa-source-API (/api/v1). Felder großzügig optional, damit neue oder
// fehlende Felder auf älteren Servern nicht das Dekodieren brechen.

/// Zahl, die der Server mal als Int, mal als Double oder String schickt.
struct FlexNumber: Codable, Hashable {
    let value: Double
    init(_ v: Double) { value = v }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self) { value = d }
        else if let s = try? c.decode(String.self), let d = Double(s) { value = d }
        else { value = 0 }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}

/// ID, die als Zahl oder Text kommen kann (z. B. Telefonnummern bei 2FA).
struct FlexID: Codable, Hashable, CustomStringConvertible {
    let description: String
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { description = String(i) }
        else if let s = try? c.decode(String.self) { description = s }
        else { description = "" }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

struct APIErrorBody: Decodable {
    struct Inner: Decodable { let code: String?; let message: String? }
    let error: Inner
}

struct ServerInfo: Decodable {
    let name: String?
    let version: String?
    let setup_required: Bool?
}

struct TokenResponse: Decodable {
    let token: String
}

struct Me: Decodable {
    struct User: Decodable { let username: String }
    let user: User
    let scope: String?
}

struct ServerStatus: Decodable {
    struct Counts: Decodable { let apps: Int?; let builds: Int?; let sources: Int?; let bytes: Int64? }
    let counts: Counts?
}

// MARK: - Bibliothek

struct Build: Decodable, Identifiable, Hashable {
    let id: Int
    let app_id: Int?
    let version: String?
    let build_version: String?
    let min_os: String?
    let size: Int64?
    let date: String?
    let notes: String?
    let filename: String?
    let origin: String?
    let platform: String?
    let repo: String?
    let download_url: String?

    var isTV: Bool { platform == "tvos" }
    var versionText: String {
        let v = version ?? "?"
        if let b = build_version, !b.isEmpty, b != v { return "\(v) (\(b))" }
        return v
    }
}

struct AppItem: Decodable, Identifiable, Hashable {
    let id: Int
    let bundle_id: String
    let name: String
    let subtitle: String?
    let description: String?
    let developer: String?
    let icon: String?
    let platform: String?
    let build_count: Int?
    let latest: Build?
    let builds: [Build]?

    var isTV: Bool { platform == "tvos" }
}

struct AppsResponse: Decodable { let apps: [AppItem] }

// MARK: - Signieren mit eigenem Zertifikat

struct Cert: Decodable, Identifiable, Hashable {
    let id: Int
    let name: String
    let team_name: String?
    let cert_expires: String?
    let profile_expires: String?
    let profile_type: String?
    let is_default: Bool?
    let expired: Bool?
    let wildcard: Bool?
    let platforms: [String]?

    var supportsTV: Bool { (platforms ?? []).contains("tvos") }
    var supportsIOS: Bool { platforms == nil || platforms!.isEmpty || platforms!.contains("ios") }
}

struct CertsResponse: Decodable {
    struct Caps: Decodable { let zsign: Bool? }
    let certs: [Cert]
    let capabilities: Caps?
}

struct Signed: Decodable, Identifiable {
    let id: Int
    let status: String
    let error: String?
    let app_name: String?
    let version: String?
    let cert_name: String?
    let itms_url: String?
    let install_page: String?
    let ota_ready: Bool?
}

// MARK: - Apple-ID

struct AppleAccount: Decodable, Identifiable, Hashable {
    let id: Int
    let email: String
    let name: String?
    let team_name: String?
    let last_login: String?
    let last_error: String?
}

struct SideloadSource: Codable, Hashable {
    var kind: String
    var channel: String?
    var build_id: Int?
    var url: String?
}

struct Sideload: Decodable, Identifiable, Hashable {
    let id: Int
    let account_id: Int
    let email: String?
    let udid: String
    let device: String?
    let source: SideloadSource?
    let app_name: String?
    let bundle_id: String?
    let via: String
    let auto_refresh: Bool
    let installed_at: String?
    let expires_at: String?
    let last_error: String?
    let version: String?
    let ota_url: String?

    var title: String { (app_name?.isEmpty == false ? app_name : bundle_id) ?? "App" }
    var expiry: Date? { APIDate.parse(expires_at) }
}

struct AppleDevice: Decodable, Identifiable, Hashable {
    var id: String { udid }
    let udid: String
    let pairing_id: Int
    let name: String?
    let ios: String?
    let kinds: [String]?
    let device_class: String?

    var isTV: Bool { device_class == "appletv" }
    var title: String { (name?.isEmpty == false ? name : nil) ?? udid }
}

struct AppleStatus: Decodable {
    let available: Bool?
    let anisette_ok: Bool?
    let accounts: [AppleAccount]
    let sideloads: [Sideload]
    let sources: [String: String]?
    let devices: [AppleDevice]
}

// MARK: - Aufträge (Apple-ID, Pairing, USB)

struct TwoFactor: Decodable, Equatable {
    struct Number: Decodable, Equatable, Hashable { let id: FlexID; let number: String? }
    let message: String?
    let unknown: Bool?
    let last_error: String?
    let numbers: [Number]?
}

struct JobResult: Decodable {
    let app_name: String?
    let ota_url: String?
    let bundle_id: String?
    let refreshed: Int?
}

struct Job: Decodable, Identifiable {
    let id: String
    let kind: String?
    let status: String
    let log: [String]?
    let progress: FlexNumber?
    let phase: String?
    let message: String?
    let need_2fa: TwoFactor?
    let error: String?
    let result: JobResult?
    // Pairing
    let need_pin: Bool?
    let pin: String?
    let pairing_id: Int?
    // Alle erneuern
    let total: Int?
    let done: Int?
    let failed: Int?

    var running: Bool { status == "läuft" }
    var succeeded: Bool { status == "fertig" }
}

struct JobRef: Decodable { let job: String }

// MARK: - Pairing / Geräte

struct Pairing: Decodable, Identifiable, Hashable {
    let id: Int
    let udid: String
    let kind: String
    let name: String?
    let ios: String?
    let model: String?
    let ip: String?
    let rp_port: Int?
    let verified_at: String?
    let last_error: String?
    let filename: String?
    let device_class: String?

    var isTV: Bool { device_class == "appletv" }
    var title: String { (name?.isEmpty == false ? name : nil) ?? udid }
    var kindTitle: String { kind == "rp" ? "RPPairing" : "Lockdown" }
    var osTitle: String? {
        guard let ios, !ios.isEmpty else { return nil }
        return (isTV ? "tvOS " : "iOS ") + ios
    }
}

struct PairingStatus: Decodable {
    let available: Bool?
    let pairings: [Pairing]
}

struct DiscoveredService: Decodable, Hashable, Identifiable {
    var id: String { "\(type ?? "")-\(name ?? "")-\(port ?? 0)" }
    let type: String?
    let name: String?
    let host: String?
    let ipv4: [String]?
    let addresses: [String]?
    let port: Int?

    var bestIP: String? { ipv4?.first ?? addresses?.first(where: { !$0.contains(":") }) ?? addresses?.first }
}

struct DiscoverResponse: Decodable { let services: [DiscoveredService] }

struct VerifyResult: Decodable {
    let ok: Bool?
    let ip: String?
}

// MARK: - Upload

struct UploadSession: Decodable {
    let id: String
    let size: Int64?
    let received: Int64?
    let status: String?
    let error: String?
    let chunk_size: Int?
    let app: AppItem?
    let build: Build?
}

struct UploadChunkResponse: Decodable {
    let received: Int64?
}

struct DownloadQueued: Decodable {
    let id: Int?
    let message: String?
}

// MARK: - Datum

enum APIDate {
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parse(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        return iso.date(from: s) ?? isoFrac.date(from: s)
    }
}
