import Foundation

/// Wert einer Signier-Option (Schalter, Auswahl/Text oder Liste).
enum OptionValue: Codable, Hashable {
    case bool(Bool), text(String), ids([Int]), list([String])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let s = try? c.decode(String.self) { self = .text(s) }
        else if let i = try? c.decode([Int].self) { self = .ids(i) }
        else { self = .list((try? c.decode([String].self)) ?? []) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .text(let s): try c.encode(s)
        case .ids(let i): try c.encode(i)
        case .list(let l): try c.encode(l)
        }
    }
    var json: Any {
        switch self {
        case .bool(let b): return b
        case .text(let s): return s
        case .ids(let i): return i
        case .list(let l): return l
        }
    }
}

/// Alle Optionen für eine App – gleiche Schlüssel auf dem Server und auf dem iPhone.
struct SignOptions: Codable, Hashable {
    var values: [String: OptionValue] = [:]

    init(_ v: [String: OptionValue] = [:]) { values = v }
    init(from decoder: Decoder) throws {
        values = try decoder.singleValueContainer().decode([String: OptionValue].self)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }

    func bool(_ k: String) -> Bool { if case .bool(let b)? = values[k] { return b } else { return false } }
    func text(_ k: String) -> String { if case .text(let s)? = values[k] { return s } else { return "" } }
    func ids(_ k: String) -> [Int] { if case .ids(let i)? = values[k] { return i } else { return [] } }
    func list(_ k: String) -> [String] { if case .list(let l)? = values[k] { return l } else { return [] } }

    mutating func set(_ k: String, _ on: Bool) { values[k] = on ? .bool(true) : nil }
    mutating func set(_ k: String, _ s: String) { values[k] = s.isEmpty ? nil : .text(s) }
    mutating func set(_ k: String, _ i: [Int]) { values[k] = i.isEmpty ? nil : .ids(i) }
    mutating func set(_ k: String, _ l: [String]) { values[k] = l.isEmpty ? nil : .list(l) }

    var json: [String: Any] { values.mapValues(\.json) }
    func only(_ keys: Set<String>) -> SignOptions { SignOptions(values.filter { keys.contains($0.key) }) }
}

struct SignOptionInfo: Codable, Identifiable, Hashable {
    struct Choice: Codable, Hashable { let value: String; let label: String }
    var id: String { key }
    let key: String
    let group: String
    let kind: String
    let label: String
    let description: String
    let choices: [Choice]?
    let per_app: Bool?
    let apple_id: Bool?
}

struct Tweak: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let filename: String
    let size: Int64?
}

struct SignOptionsInfo: Codable {
    let options: [SignOptionInfo]
    let defaults: SignOptions
    let tweaks: [Tweak]
    let suffix: String
    let available: Bool

    /// "Game Mode, ProMotion, 2 Tweaks"
    func summary(_ o: SignOptions, appleID: Bool = false) -> String {
        var parts = options.filter { o.values[$0.key] != nil && (!appleID || $0.apple_id == true) }.map(\.label)
        if !appleID {
            let n = o.ids("tweaks").count
            if n > 0 { parts.append(n == 1 ? "1 Tweak" : "\(n) Tweaks") }
            let r = o.list("remove_files").count + o.list("remove_dylibs").count
            if r > 0 { parts.append("\(r) entfernt") }
        }
        return parts.isEmpty ? "Keine" : parts.joined(separator: ", ")
    }
}

struct BuildContents: Decodable { let dylibs: [String]; let files: [String] }

/// Installierte App im Abgleich mit der Bibliothek.
struct InstalledApp: Codable, Identifiable, Hashable {
    struct Latest: Codable, Hashable {
        let id: Int
        let version: String?
        let build_version: String?
        let date: String?
        let size: Int64?
    }
    var id: String { bundle_id }
    let bundle_id: String
    let name: String
    let version: String
    let build: String
    let app_id: Int?
    let latest: Latest?
    let update: Bool
    /// Nur Apple TV: womit ipa-source die App dort installiert hat.
    var origin: Origin?

    struct Origin: Codable, Hashable {
        let method: String
        let label: String?
        let expires_at: String?
    }

    var versionText: String { build.isEmpty || build == version ? version : "\(version) (\(build))" }
    var latestText: String {
        guard let l = latest else { return "" }
        let v = l.version ?? "?"
        if let b = l.build_version, !b.isEmpty, b != v { return "\(v) (\(b))" }
        return v
    }
}

struct InstalledResponse: Decodable { let apps: [InstalledApp] }

/// Apps auf einem Apple TV, zuletzt vom Server gelesen.
struct TVApps: Decodable {
    let checked_at: String?
    let apps: [InstalledApp]

    var checked: Date? { APIDate.parse(checked_at) }
    var updates: [InstalledApp] { apps.filter(\.update) }
    var current: [InstalledApp] { apps.filter { $0.app_id != nil && !$0.update } }
    var others: [InstalledApp] { apps.filter { $0.app_id == nil } }
}
