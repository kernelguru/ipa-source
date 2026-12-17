import Foundation
import SwiftUI

/// Zentraler Zustand: Zugangsdaten, geladene Daten vom Server, gemeinsame Aktionen.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var credentials: Keychain.Credentials?
    @Published var serverVersion: String?
    @Published var counts: ServerStatus.Counts?

    @Published var apps: [AppItem] = []
    @Published var apple: AppleStatus?
    @Published var pairings: [Pairing] = []
    @Published var certs: [Cert] = []
    @Published var zsignAvailable = false

    @Published var loading = false
    @Published var lastError: String?
    @Published var needsLogin = false

    /// Datei, die per „Öffnen in“/Teilen an die App ging und hochgeladen werden soll.
    @Published var pendingUpload: URL?

    var notifyEnabled: Bool { Prefs.notifyEnabled }
    var notifyLeadHours: Int { Prefs.notifyLeadHours }

    private(set) var api: APIClient?

    init() {
        credentials = Keychain.load()
        api = credentials.flatMap { APIClient(credentials: $0) }
        needsLogin = api == nil
    }

    var isConfigured: Bool { api != nil }

    // MARK: - Anmeldung

    func signIn(server: String, username: String, password: String) async throws {
        guard let url = APIClient.normalize(server) else { throw APIError.badURL }
        let token = try await APIClient.login(server: url, username: username, password: password)
        try await finishSignIn(url: url, token: token, username: username)
    }

    func signIn(server: String, token: String) async throws {
        guard let url = APIClient.normalize(server) else { throw APIError.badURL }
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let me = try await APIClient(server: url, token: t).me()
        try await finishSignIn(url: url, token: t, username: me.user.username)
    }

    private func finishSignIn(url: URL, token: String, username: String) async throws {
        let creds = Keychain.Credentials(server: url.absoluteString, token: token, username: username)
        Keychain.save(creds)
        credentials = creds
        api = APIClient(server: url, token: token)
        needsLogin = false
        await reload()
    }

    func signOut() {
        Keychain.clear()
        credentials = nil
        api = nil
        apps = []; apple = nil; pairings = []; certs = []
        needsLogin = true
        Notifier.removeAll()
    }

    // MARK: - Laden

    func reload() async {
        guard let api else { return }
        loading = true
        defer { loading = false }
        lastError = nil
        async let a: Void = loadApps(api)
        async let b: Void = loadApple(api)
        async let c: Void = loadPairings(api)
        async let d: Void = loadCerts(api)
        async let e: Void = loadInfo(api)
        _ = await (a, b, c, d, e)
    }

    private func handle(_ error: Error) {
        if let e = error as? APIError, e.isUnauthorized {
            needsLogin = true
        }
        if (error as? URLError)?.code == .cancelled { return }
        lastError = error.localizedDescription
    }

    func loadInfo(_ api: APIClient) async {
        do {
            serverVersion = try await api.info().version
            counts = try await api.status().counts
        } catch { handle(error) }
    }

    func loadApps(_ api: APIClient? = nil) async {
        guard let api = api ?? self.api else { return }
        do { apps = try await api.apps() } catch { handle(error) }
    }

    func loadApple(_ api: APIClient? = nil) async {
        guard let api = api ?? self.api else { return }
        do {
            let s = try await api.appleStatus()
            apple = s
            await Notifier.reschedule(s.sideloads, enabled: notifyEnabled, leadHours: notifyLeadHours)
        } catch { handle(error) }
    }

    func loadPairings(_ api: APIClient? = nil) async {
        guard let api = api ?? self.api else { return }
        do { pairings = try await api.pairings().pairings } catch { handle(error) }
    }

    func loadCerts(_ api: APIClient? = nil) async {
        guard let api = api ?? self.api else { return }
        do {
            let r = try await api.certs()
            certs = r.certs
            zsignAvailable = r.capabilities?.zsign ?? true
        } catch { handle(error) }
    }

    // MARK: - Hilfen

    var sideloads: [Sideload] { apple?.sideloads ?? [] }
    var accounts: [AppleAccount] { apple?.accounts ?? [] }
    var devices: [AppleDevice] { apple?.devices ?? [] }
    var iPhones: [AppleDevice] { devices.filter { !$0.isTV } }
    var appleTVs: [AppleDevice] { devices.filter(\.isTV) }

    var nextExpiry: Sideload? {
        sideloads.filter { $0.expiry != nil }.min { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }
    }

    /// Absolute URL für Pfade wie "/icons/1.png" oder bereits absolute Adressen.
    func resolve(_ s: String?) -> URL? {
        guard let s, !s.isEmpty else { return nil }
        if s.hasPrefix("http") { return URL(string: s) }
        guard let api else { return nil }
        return URL(string: api.server.absoluteString + (s.hasPrefix("/") ? s : "/" + s))
    }

    func handleOpen(_ url: URL) {
        if url.isFileURL {
            // Datei aus „Öffnen in“ – in den Temp-Ordner kopieren, Inbox-Kopie ist sonst weg
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                pendingUpload = dest
            } catch {
                lastError = "Datei konnte nicht gelesen werden: \(error.localizedDescription)"
            }
        }
    }
}
