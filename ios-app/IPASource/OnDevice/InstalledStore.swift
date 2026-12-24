import Foundation

/// Welche Apps auf diesem iPhone installiert sind und für welche es in der Bibliothek etwas Neueres gibt.
@MainActor
final class InstalledStore: ObservableObject {
    static let shared = InstalledStore()

    /// Was ipa-source selbst installiert hat – damit erkennt der Server auch neue Builds mit gleicher Version,
    /// und „Alle aktualisieren“ weiß, womit signiert wurde.
    struct Record: Codable {
        var buildID: Int
        var version: String
        var signing: String
        var options: SignOptions
        var bundleID: String?
    }

    @Published private(set) var apps: [InstalledApp] = []
    @Published private(set) var checked: Date?
    @Published private(set) var loading = false
    @Published var error: String?
    private(set) var records: [String: Record] = [:]

    var updates: [InstalledApp] { apps.filter(\.update) }
    var current: [InstalledApp] { apps.filter { $0.app_id != nil && !$0.update } }
    var others: [InstalledApp] { apps.filter { $0.app_id == nil } }

    private struct Saved: Codable { var apps: [InstalledApp]; var checked: Date?; var records: [String: Record] }
    private let file: URL

    private init() {
        file = DeviceStore.shared.dir.appendingPathComponent("installed.json")
        if let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Saved.self, from: d) {
            apps = s.apps
            checked = s.checked
            records = s.records
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(Saved(apps: apps, checked: checked, records: records)) {
            try? d.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func record(_ bundleID: String, _ r: Record) {
        records[bundleID] = r
        save()
    }

    /// App-Liste vom iPhone holen (über das VPN) und abgleichen.
    func refresh(api: APIClient) async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let list = try await OnDevice.shared.installedApps()
            try await match(list, api: api)
            checked = Date()
            save()
        } catch { self.error = error.localizedDescription }
    }

    /// Zuletzt gelesene Liste erneut mit der Bibliothek vergleichen – geht ohne VPN.
    func rematch(api: APIClient) async {
        guard !apps.isEmpty, !loading else { return }
        try? await match(apps.map { ["bundle_id": $0.bundle_id, "name": $0.name, "version": $0.version, "build": $0.build] }, api: api)
        save()
    }

    private func match(_ list: [[String: Any]], api: APIClient) async throws {
        let items = list.map { a -> [String: Any] in
            var a = a
            // nur solange die installierte Version noch die von uns installierte ist
            if let r = records[a["bundle_id"] as? String ?? ""], r.version == a["version"] as? String { a["build_id"] = r.buildID }
            return a
        }
        apps = try await api.matchInstalled(items)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    #if DEBUG
    /// Liste vorgeben; der Abgleich folgt beim Laden vom Server.
    func preload(_ list: [[String: Any]]) {
        apps = list.map { .init(bundle_id: $0["bundle_id"] as? String ?? "", name: $0["name"] as? String ?? "",
                                version: $0["version"] as? String ?? "", build: $0["build"] as? String ?? "",
                                app_id: nil, latest: nil, update: false) }
        checked = Date().addingTimeInterval(-600)
    }
    #endif

    func clear() {
        apps = []
        checked = nil
        records = [:]
        save()
    }
}
