import Foundation

enum APIError: LocalizedError {
    case notConfigured
    case badURL
    case unauthorized(String)
    case server(Int, String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Kein Server eingerichtet."
        case .badURL: return "Ungültige Server-Adresse."
        case .unauthorized(let m): return m.isEmpty ? "Anmeldung abgelaufen – bitte neu anmelden." : m
        case .server(let code, let m): return m.isEmpty ? "Serverfehler (\(code))" : m
        case .decoding(let m): return "Unerwartete Antwort vom Server: \(m)"
        }
    }

    var isUnauthorized: Bool { if case .unauthorized = self { return true } else { return false } }
}

/// Schlanker Client für die REST-API von ipa-source.
final class APIClient: @unchecked Sendable {
    let server: URL
    let token: String
    private let session: URLSession

    init(server: URL, token: String) {
        self.server = server
        self.token = token
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    convenience init?(credentials: Keychain.Credentials) {
        guard let url = APIClient.normalize(credentials.server) else { return nil }
        self.init(server: url, token: credentials.token)
    }

    static func shared() -> APIClient? {
        Keychain.load().flatMap { APIClient(credentials: $0) }
    }

    /// "ipa.example.de" → "https://ipa.example.de", Schrägstrich am Ende weg.
    static func normalize(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), url.host != nil else { return nil }
        return url
    }

    func url(_ path: String) -> URL {
        // path beginnt mit "/" – Query-Teil erhalten
        URL(string: server.absoluteString + path)!
    }

    // MARK: - Kern

    private func request(_ method: String, _ path: String, json: Any? = nil, body: Data? = nil,
                         contentType: String? = nil, auth: Bool = true) -> URLRequest {
        var r = URLRequest(url: url("/api/v1" + path))
        r.httpMethod = method
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if auth { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            r.httpBody = try? JSONSerialization.data(withJSONObject: json)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let body {
            r.httpBody = body
            r.setValue(contentType ?? "application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    static func check(_ data: Data, _ resp: URLResponse) throws {
        guard let http = resp as? HTTPURLResponse else { return }
        guard !(200..<300).contains(http.statusCode) else { return }
        let msg = (try? JSONDecoder().decode(APIErrorBody.self, from: data))?.error.message
            ?? String(data: data.prefix(300), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if http.statusCode == 401 { throw APIError.unauthorized(msg) }
        // HTML statt JSON → meist ein vorgeschalteter Login (Reverse-Proxy)
        if msg.lowercased().hasPrefix("<!doctype") || msg.lowercased().hasPrefix("<html") {
            throw APIError.server(http.statusCode, "Der Server hat eine Webseite statt der API geantwortet (Status \(http.statusCode)). Steht ein Login des Reverse-Proxys davor?")
        }
        throw APIError.server(http.statusCode, msg)
    }

    func send<T: Decodable>(_ method: String, _ path: String, json: Any? = nil, auth: Bool = true,
                            timeout: TimeInterval? = nil, as type: T.Type = T.self) async throws -> T {
        var r = request(method, path, json: json, auth: auth)
        if let timeout { r.timeoutInterval = timeout }
        let (data, resp) = try await session.data(for: r)
        try Self.check(data, resp)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    func sendIgnoring(_ method: String, _ path: String, json: Any? = nil) async throws {
        let (data, resp) = try await session.data(for: request(method, path, json: json))
        try Self.check(data, resp)
    }

    func raw(_ path: String) async throws -> Data {
        let (data, resp) = try await session.data(for: request("GET", path))
        try Self.check(data, resp)
        return data
    }

    // MARK: - Anmeldung

    static func login(server: URL, username: String, password: String) async throws -> String {
        let c = APIClient(server: server, token: "")
        let name = "iOS-App"
        let r: TokenResponse = try await c.send("POST", "/auth/token",
                                                json: ["username": username, "password": password, "name": name, "scope": "full"],
                                                auth: false)
        return r.token
    }

    func info() async throws -> ServerInfo { try await send("GET", "/info", auth: false) }
    func me() async throws -> Me { try await send("GET", "/me") }
    func status() async throws -> ServerStatus { try await send("GET", "/status") }

    // MARK: - Bibliothek

    func apps() async throws -> [AppItem] { try await send("GET", "/apps", as: AppsResponse.self).apps }
    func app(_ id: Int) async throws -> AppItem { try await send("GET", "/apps/\(id)") }
    func deleteBuild(_ id: Int) async throws { try await sendIgnoring("DELETE", "/builds/\(id)") }
    func syncAll() async throws { try await sendIgnoring("POST", "/sync") }

    // MARK: - Quellen

    func sources() async throws -> [Source] { try await send("GET", "/sources", as: SourcesResponse.self).sources }
    func addSource(_ body: [String: Any]) async throws -> Source { try await send("POST", "/sources", json: body) }
    func updateSource(_ id: Int, _ body: [String: Any]) async throws -> Source { try await send("PATCH", "/sources/\(id)", json: body) }
    func deleteSource(_ id: Int, deleteBuilds: Bool) async throws {
        try await sendIgnoring("DELETE", "/sources/\(id)" + (deleteBuilds ? "?delete_builds=1" : ""))
    }
    func syncSource(_ id: Int) async throws { try await sendIgnoring("POST", "/sources/\(id)/sync") }
    func syncApp(_ id: Int) async throws -> AppSyncResponse { try await send("POST", "/apps/\(id)/sync") }
    func githubStatus() async throws -> GitHubStatus { try await send("GET", "/github") }
    func githubRepos() async throws -> [GitHubRepo] { try await send("GET", "/github/repos", as: GitHubReposResponse.self).repos }
    func scanRepo(_ fullName: String) async throws -> RepoScan { try await send("GET", "/github/repos/\(fullName)/scan") }

    // MARK: - Eigenes Zertifikat

    func certs() async throws -> CertsResponse { try await send("GET", "/certs") }
    func sign(build: Int, cert: Int, options: SignOptions, bundleID: String = "") async throws -> Signed {
        var body: [String: Any] = ["cert_id": cert, "options": options.json]
        if !bundleID.isEmpty { body["bundle_id"] = bundleID }
        return try await send("POST", "/builds/\(build)/sign", json: body)
    }

    // MARK: - Signier-Optionen, Tweaks, installierte Apps

    func signOptions() async throws -> SignOptionsInfo { try await send("GET", "/sign-options") }
    func setDefaults(_ o: SignOptions) async throws -> SignOptionsInfo {
        try await send("PUT", "/sign-options", json: ["defaults": o.json])
    }
    func remember(_ o: SignOptions, app: Int) async throws {
        try await sendIgnoring("PUT", "/apps/\(app)/sign-options", json: ["options": o.json])
    }
    func addTweak(filename: String, data: Data) async throws -> Tweak {
        let q = filename.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "tweak"
        let (d, resp) = try await session.data(for: request("PUT", "/tweaks?filename=\(q)", body: data))
        try Self.check(d, resp)
        return try JSONDecoder().decode(Tweak.self, from: d)
    }
    func deleteTweak(_ id: Int) async throws { try await sendIgnoring("DELETE", "/tweaks/\(id)") }
    func tweakFile(_ id: Int) async throws -> Data { try await raw("/tweaks/\(id)") }
    func contents(build: Int) async throws -> BuildContents { try await send("GET", "/builds/\(build)/inspect") }
    func matchInstalled(_ apps: [[String: Any]]) async throws -> [InstalledApp] {
        try await send("POST", "/installed/match", json: ["apps": apps], as: InstalledResponse.self).apps
    }
    func signed(_ id: Int) async throws -> Signed { try await send("GET", "/signed/\(id)") }

    // MARK: - Apple-ID

    func appleStatus() async throws -> AppleStatus { try await send("GET", "/appleid") }

    func appleInstall(account: Int, pairingID: Int, udid: String, source: SideloadSource,
                      via: String, autoRefresh: Bool, options: SignOptions = SignOptions()) async throws -> String {
        var src: [String: Any] = ["kind": source.kind]
        if let c = source.channel { src["channel"] = c }
        if let b = source.build_id { src["build_id"] = b }
        if let u = source.url { src["url"] = u }
        if !options.values.isEmpty { src["options"] = options.json }
        var body: [String: Any] = ["pairing_id": pairingID, "source": src, "via": via, "auto_refresh": autoRefresh]
        if !udid.isEmpty { body["udid"] = udid }
        return try await send("POST", "/appleid/\(account)/install", json: body, as: JobRef.self).job
    }

    func appleJob(_ id: String) async throws -> Job { try await send("GET", "/appleid/jobs/\(id)") }
    func appleAnswer(_ id: String, _ response: String) async throws {
        try await sendIgnoring("POST", "/appleid/jobs/\(id)/answer", json: ["response": response])
    }
    func appleCancel(_ id: String) async throws { try await sendIgnoring("DELETE", "/appleid/jobs/\(id)") }

    func refreshSideload(_ id: Int) async throws -> String {
        try await send("POST", "/sideloads/\(id)/refresh", json: [String: Any](), as: JobRef.self).job
    }
    func refreshAll(udid: String? = nil) async throws -> String {
        var body: [String: Any] = [:]
        if let udid { body["udid"] = udid }
        return try await send("POST", "/sideloads/refresh-all", json: body, as: JobRef.self).job
    }
    func setAutoRefresh(_ id: Int, _ on: Bool) async throws {
        try await sendIgnoring("PATCH", "/sideloads/\(id)", json: ["auto_refresh": on])
    }
    func deleteSideload(_ id: Int) async throws { try await sendIgnoring("DELETE", "/sideloads/\(id)") }

    // MARK: - Pairing / Apple TV

    func pairings() async throws -> PairingStatus { try await send("GET", "/pairing") }
    func verify(_ id: Int) async throws -> VerifyResult {
        try await send("POST", "/pairing/\(id)/verify", json: [String: Any](), timeout: 150)
    }
    func pairingFile(_ id: Int) async throws -> Data { try await raw("/pairing/\(id)/file") }
    func deletePairing(_ id: Int) async throws { try await sendIgnoring("DELETE", "/pairing/\(id)") }
    func discover(timeout: Int = 5) async throws -> [DiscoveredService] {
        try await send("GET", "/pairing/discover?timeout=\(timeout)", as: DiscoverResponse.self).services
    }
    func tvApps(_ id: Int) async throws -> TVApps { try await send("GET", "/pairing/\(id)/installed") }
    /// Liest die Liste neu vom Apple TV (dauert, der Server sucht es erst im WLAN).
    func readTVApps(_ id: Int) async throws -> TVApps {
        try await send("POST", "/pairing/\(id)/installed", json: [String: Any](), timeout: 150)
    }
    func updateTVApp(_ id: Int, bundleID: String) async throws -> String {
        try await send("POST", "/pairing/\(id)/installed/update", json: ["bundle_id": bundleID], as: JobRef.self).job
    }
    func uninstallTVApp(_ id: Int, bundleID: String) async throws -> TVApps {
        try await send("POST", "/pairing/\(id)/installed/uninstall", json: ["bundle_id": bundleID], timeout: 180)
    }
    func startAppleTVPairing(ip: String, port: Int) async throws -> String {
        try await send("POST", "/pairing/atv", json: ["ip": ip, "port": port], as: JobRef.self).job
    }
    func pairingJob(_ id: String) async throws -> Job { try await send("GET", "/pairing/jobs/\(id)") }
    func sendPin(_ id: String, _ pin: String) async throws {
        try await sendIgnoring("POST", "/pairing/jobs/\(id)/pin", json: ["pin": pin])
    }
    func cancelPairingJob(_ id: String) async throws { try await sendIgnoring("DELETE", "/pairing/jobs/\(id)") }

    func appleTVInstall(build: Int, pairingID: Int, account: Int? = nil, cert: Int? = nil,
                        autoRefresh: Bool = true, options: SignOptions = SignOptions()) async throws -> String {
        var body: [String: Any] = ["build_id": build, "pairing_id": pairingID, "auto_refresh": autoRefresh,
                                   "options": options.json]
        if let cert { body["method"] = "cert"; body["cert_id"] = cert }
        else if let account { body["method"] = "appleid"; body["account_id"] = account }
        return try await send("POST", "/appletv/install", json: body, as: JobRef.self).job
    }

    // MARK: - Links

    func queueDownload(url: String) async throws -> DownloadQueued {
        try await send("POST", "/downloads", json: ["url": url])
    }

    /// itms-services-Link für eine OTA-Seite ("/install/<token>").
    func itmsURL(forInstallPath path: String) -> URL? {
        let manifest = server.absoluteString + path + "/manifest.plist"
        guard let enc = manifest.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: "itms-services://?action=download-manifest&url=" + enc)
    }
}
