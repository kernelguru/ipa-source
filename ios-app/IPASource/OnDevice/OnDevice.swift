import Foundation
import UIKit
import UserNotifications

/// Pairing, Pairing-Datei verteilen und Installieren direkt auf diesem iPhone.
@MainActor
final class OnDevice: ObservableObject {
    static let shared = OnDevice()
    static let hostName = "ipa-source"

    /// Wo bekannte Apps die Pairing-Datei erwarten (relativ zu ihrem Documents-Ordner) – wie auf dem Server.
    static let targets: [(name: String, path: String)] = [
        ("StikDebug", "pairingFile.plist"), ("StosDebug", "pairingFile.plist"), ("Feather", "pairingFile.plist"),
        ("Ksign", "pairingFile.plist"), ("Antrag", "pairingFile.plist"), ("Protokolle", "pairingFile.plist"),
        ("Reynard", "pairingFile.plist"), ("SideStore", "pairingFile.plist"), ("LiveContainer", "pairingFile.plist"),
    ]

    struct TargetApp: Identifiable, Hashable {
        var id: String { bundleID }
        let bundleID: String
        let name: String
        let path: String
    }

    @Published var busy: String?
    @Published var log: [String] = []
    @Published var pin: String?
    @Published var needPin = false
    @Published var lastError: String?
    @Published var progress: Double?

    let store = DeviceStore.shared
    let vpn = VPN.shared
    private var job: String?
    private var advertiser: Bonjour.Advertiser?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    private func note(_ s: String) { log.append(s) }

    private func begin(_ title: String) {
        busy = title
        lastError = nil
        log = []
        progress = nil
    }

    private func finish(_ error: Error? = nil) {
        busy = nil
        progress = nil
        if let error { lastError = error.localizedDescription }
        UIApplication.shared.isIdleTimerDisabled = false
        endBackground()
    }

    private func keepAlive() {
        UIApplication.shared.isIdleTimerDisabled = true      // große Apps: nicht mittendrin sperren
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "ipa-source") { [weak self] in self?.endBackground() }
    }

    private func endBackground() {
        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
        bgTask = .invalid
    }

    func cancel() {
        if let job { Core.cancel(job: job) }
        advertiser?.stop()
        advertiser = nil
    }

    // MARK: - Koppeln

    /// iOS 27+: ipa-source gibt sich als Computer zum Koppeln aus. Am iPhone in den Einstellungen
    /// „ipa-source“ wählen und die PIN eingeben, die hier (und als Mitteilung) erscheint.
    func pairAsComputer() async {
        begin("Warte auf das iPhone …")
        keepAlive()
        _ = await Notifier.requestPermission()
        let jid = UUID().uuidString
        job = jid
        pin = nil
        do {
            let r = try await Core.call("accept", ["job": jid, "name": Self.hostName, "timeout": 300]) { [weak self] ev in
                self?.handlePairEvent(ev)
            }
            advertiser?.stop()
            advertiser = nil
            try await savePairing(r)
            note("Gekoppelt mit \(store.pairing?.name ?? "iPhone").")
            pin = nil
            await refreshInfo()
            finish()
        } catch {
            advertiser?.stop()
            advertiser = nil
            pin = nil
            finish(error)
        }
    }

    /// Alternative: das Gerät bietet „manuelles Koppeln“ an und zeigt selbst einen Code.
    func pairWithCode() async {
        begin("Suche Kopplungsdienst …")
        let jid = UUID().uuidString
        job = jid
        do {
            try await vpn.require()
            let found = await Bonjour.browse(type: "_remotepairing-manual-pairing._tcp.", seconds: 4)
            guard let svc = found.first else {
                throw Core.Failure(message: "Kein Gerät bietet gerade manuelles Koppeln an.")
            }
            busy = "Koppeln …"
            let r = try await Core.call("manualpair", ["job": jid, "ip": VPN.address, "port": svc.port,
                                                        "host": Self.hostName, "timeout": 240]) { [weak self] ev in
                if ev["event"] as? String == "need_pin" { self?.needPin = true }
                if let m = ev["message"] as? String { self?.note(m) }
            }
            needPin = false
            try await savePairing(r)
            await refreshInfo()
            finish()
        } catch {
            needPin = false
            finish(error)
        }
    }

    func submitPin(_ p: String) {
        guard let job else { return }
        Core.setPin(job: job, pin: p)
        needPin = false
    }

    private func handlePairEvent(_ ev: [String: Any]) {
        switch ev["event"] as? String {
        case "advertise":
            let port = (ev["port"] as? Int) ?? Int((ev["port"] as? Double) ?? 0)
            let name = ev["service"] as? String ?? Self.hostName
            let txt = (ev["txt"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
            advertiser = Bonjour.Advertiser(type: "_remotepairing-pairable-host._tcp.", name: name, port: port, txt: txt)
            busy = "Am iPhone „ipa-source“ zum Koppeln wählen – wie beim Koppeln mit dem Server"
        case "show_pin":
            let p = ev["pin"] as? String ?? "\(ev["pin"] ?? "")"
            pin = p
            busy = "PIN am iPhone eingeben"
            let c = UNMutableNotificationContent()
            c.title = "ipa-source: PIN zum Koppeln"
            c.body = p
            c.sound = .default
            if #available(iOS 15.0, *) { c.interruptionLevel = .timeSensitive }
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "pair-pin", content: c, trigger: nil))
        default:
            break
        }
        if let m = ev["message"] as? String { note(m) }
    }

    private func savePairing(_ r: [String: Any]) async throws {
        guard let b64 = r["rp_b64"] as? String, let data = Data(base64Encoded: b64) else {
            throw Core.Failure(message: "Keine Pairing-Datei erhalten.")
        }
        let p = DeviceStore.Pairing(udid: r["udid"] as? String ?? "", name: r["name"] as? String ?? UIDevice.current.name,
                                    model: r["model"] as? String ?? "", ios: UIDevice.current.systemVersion,
                                    identifier: r["identifier"] as? String ?? "", hostName: Self.hostName,
                                    rpPort: 0, created: Date(), uploadedPairingID: nil)
        try store.setPairing(p, data: data)
    }

    // MARK: - Verbindung zum eigenen iPhone

    /// Port des eigenen RemotePairing-Dienstes (per Bonjour, geprüft über das VPN).
    func port() async throws -> Int {
        try await vpn.require()
        guard let p = store.pairing else { throw Core.Failure(message: "Noch nicht gekoppelt.") }
        if p.rpPort > 0, (try? await Core.call("verify", conn(p.rpPort))) != nil { return p.rpPort }
        let found = await Bonjour.browse(type: "_remotepairing._tcp.", seconds: 3)
        let own = found.filter { $0.txt["identifier"] == p.udid } + found.filter { $0.txt["identifier"] != p.udid }
        for f in own {
            if (try? await Core.call("verify", conn(f.port))) != nil {
                store.update { $0.rpPort = f.port }
                return f.port
            }
        }
        throw Core.Failure(message: "Der RemotePairing-Dienst dieses iPhones antwortet nicht. WLAN an? Pairing noch gültig?")
    }

    private func conn(_ port: Int) -> [String: Any] {
        ["ip": VPN.address, "port": port, "rp": store.pairingFileURL.path, "host": store.pairing?.hostName ?? Self.hostName]
    }

    func verify() async {
        begin("Prüfe Pairing …")
        do {
            let p = try await port()
            note("Pairing gültig (Port \(p)).")
            await refreshInfo()
            finish()
        } catch { finish(error) }
    }

    func refreshInfo() async {
        guard let p = try? await port(),
              let r = try? await Core.call("devinfo", conn(p)), let d = r["device"] as? [String: Any] else { return }
        store.update {
            if let u = d["UniqueDeviceID"] as? String, !u.isEmpty { $0.udid = u }
            if let n = d["DeviceName"] as? String, !n.isEmpty { $0.name = n }
            if let v = d["ProductVersion"] as? String, !v.isEmpty { $0.ios = v }
            if let m = d["ProductType"] as? String, !m.isEmpty { $0.model = m }
        }
    }

    // MARK: - Pairing-Datei verteilen

    func findTargets() async throws -> [TargetApp] {
        let p = try await port()
        let r = try await Core.call("apps", conn(p))
        let apps = r["apps"] as? [[String: Any]] ?? []
        var out: [TargetApp] = []
        for a in apps {
            let bid = a["bundle_id"] as? String ?? ""
            let names = [a["name"] as? String ?? "", a["bundle_name"] as? String ?? ""]
            if let t = Self.targets.first(where: { t in names.contains { $0.localizedCaseInsensitiveContains(t.name) } })
                ?? (bid == "com.stik.sj" ? Self.targets[0] : nil) {
                out.append(TargetApp(bundleID: bid, name: names.first { !$0.isEmpty } ?? t.name, path: t.path))
            }
        }
        return out.sorted { $0.name < $1.name }
    }

    func push(to apps: [TargetApp]) async -> [String] {
        begin("Kopiere Pairing-Datei …")
        var done: [String] = []
        do {
            guard let data = store.pairingData else { throw Core.Failure(message: "Noch nicht gekoppelt.") }
            let p = try await port()
            for a in apps {
                do {
                    var args = conn(p)
                    args["bundle"] = a.bundleID
                    args["path"] = a.path
                    args["data_b64"] = data.base64EncodedString()
                    _ = try await Core.call("push", args)
                    done.append(a.name)
                    note("\(a.name): kopiert")
                } catch {
                    note("\(a.name): \(error.localizedDescription)")
                }
            }
            finish()
        } catch { finish(error) }
        return done
    }

    // MARK: - Auf den Server laden

    func upload(api: APIClient) async {
        begin("Lade auf den Server …")
        do {
            guard let p = store.pairing, let data = store.pairingData else { throw Core.Failure(message: "Noch nicht gekoppelt.") }
            let r: Pairing = try await api.send("POST", "/pairing/import", json: [
                "kind": "rp", "data_b64": data.base64EncodedString(), "udid": p.udid, "name": p.name,
                "ios": p.ios, "model": p.model, "rp_port": p.rpPort, "host_name": p.hostName,
            ])
            store.update { $0.uploadedPairingID = r.id }
            note("Auf dem Server gespeichert.")
            finish()
        } catch { finish(error) }
    }

    // MARK: - Installieren

    enum Signing: Equatable {
        case local(DeviceStore.LocalCert), server(Int), unsigned

        /// Kurzform zum Merken ("local:…", "server:3")
        var key: String {
            switch self {
            case .local(let c): return "local:\(c.id)"
            case .server(let id): return "server:\(id)"
            case .unsigned: return ""
            }
        }
        @MainActor static func from(_ key: String) -> Signing? {
            if key.hasPrefix("server:"), let id = Int(key.dropFirst(7)) { return .server(id) }
            return DeviceStore.shared.certs.first { "local:\($0.id)" == key }.map { .local($0) }
        }
    }
    enum Delivery: String { case direct, safari }

    /// Optionen samt eigener Bundle-ID und Icon (Icon nur beim Signieren auf dem iPhone).
    struct Request {
        var signing: Signing
        var delivery: Delivery
        var options = SignOptions()
        var bundleID = ""
        var icon: Data?
    }

    private func workDir() throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ondevice", isDirectory: true)
        try? FileManager.default.removeItem(at: tmp)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    /// Optionen in das Format des Rust-Kerns übersetzen: Tweaks als Dateien bereitlegen.
    private func coreOptions(_ r: Request, api: APIClient?, tmp: URL) async throws -> [String: Any] {
        var o = r.options.json
        for k in ["filepicker", "tweaks", "random_suffix"] { o[k] = nil }
        var inject: [String] = []
        if r.options.bool("filepicker"), let p = Bundle.main.path(forResource: "FilePickerFix", ofType: "dylib") { inject.append(p) }
        for id in r.options.ids("tweaks") {
            guard let api, let t = try await api.signOptions().tweaks.first(where: { $0.id == id }) else {
                throw Core.Failure(message: "Ein ausgewählter Tweak ist nicht mehr auf dem Server.")
            }
            busy = "Lade Tweak \(t.name) …"
            let dir = tmp.appendingPathComponent("tweak-\(id)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = dir.appendingPathComponent(t.filename)
            try await api.tweakFile(id).write(to: f)
            inject.append(f.path)
        }
        if !inject.isEmpty { o["inject"] = inject }
        if let e = Bundle.main.path(forResource: "ElleKit", ofType: "dylib") { o["ellekit_path"] = e }
        if let icon = r.icon {
            let f = tmp.appendingPathComponent("icon.png")
            try icon.write(to: f)
            o["icon"] = f.path
        }
        // nur die Hilfsbibliothek allein ist keine Änderung
        if o.count == 1, o["ellekit_path"] != nil { return [:] }
        return o
    }

    private func signLocally(_ ipa: URL, cert: DeviceStore.LocalCert, bundleID: String, request r: Request, api: APIClient?,
                             tmp: URL) async throws -> (URL, [String: Any]) {
        let opts = try await coreOptions(r, api: api, tmp: tmp)
        busy = "Signiere auf dem iPhone …"
        progress = nil
        let ident = try store.identity(for: cert)
        let out = tmp.appendingPathComponent("signed.ipa")
        var args: [String: Any] = [
            "ipa": ipa.path, "out": out.path, "key_der_b64": ident.keyDER.base64EncodedString(),
            "cert_der_b64": ident.certDER.base64EncodedString(),
            "chain_b64": ident.chainDER.map { $0.base64EncodedString() }.joined(separator: ","),
            "profile_b64": ident.profile.base64EncodedString(), "options": opts,
        ]
        if !r.bundleID.isEmpty { args["bundle_id"] = r.bundleID }
        else if r.options.bool("random_suffix"), !bundleID.isEmpty, let api {
            args["bundle_id"] = "\(bundleID).\(try await api.signOptions().suffix)"
        }
        let res = try await Core.call("sign", args) { [weak self] ev in if let m = ev["message"] as? String { self?.note(m) } }
        return (out, res)
    }

    /// Lädt den Build, signiert ihn (lokal oder auf dem Server) und installiert ihn auf diesem iPhone.
    func install(api: APIClient, build: Build, app: AppItem, request r: Request,
                 openURL: @escaping (URL) -> Void) async -> Bool {
        begin("Bereite vor …")
        keepAlive()
        do {
            let tmp = try workDir()
            defer { if r.delivery == .direct { try? FileManager.default.removeItem(at: tmp) } }
            var ipa: URL?          // nil: schon beim Laden installiert
            var bundleID = app.bundle_id
            var version = r.options.text("app_version").isEmpty ? (build.version ?? "1.0") : r.options.text("app_version")
            switch r.signing {
            case .server(let certID):
                busy = "Signiere auf dem Server …"
                var s = try await api.sign(build: build.id, cert: certID, options: r.options, bundleID: r.bundleID)
                while s.status == "wartet" || s.status == "läuft" {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    s = try await api.signed(s.id)
                }
                guard s.status == "fertig" else { throw Core.Failure(message: s.error ?? "Signieren fehlgeschlagen") }
                if let b = s.bundle_id, !b.isEmpty { bundleID = b }
                if r.delivery == .safari {
                    // liegt fertig auf dem Server – kein Umweg über das iPhone nötig
                    guard s.ota_ready != false, let link = s.itms_url, let url = URL(string: link) else {
                        throw Core.Failure(message: "Installation per Safari braucht HTTPS – Basis-URL des Servers prüfen.")
                    }
                    openURL(url)
                    finish()
                    return true
                }
                guard let link = s.download_url, let url = URL(string: link) else {
                    throw Core.Failure(message: "Kein Download-Link für die signierte App.")
                }
                ipa = try await stream(url, api: api) ? nil : download(url, to: tmp.appendingPathComponent("signed.ipa"), auth: api)
            case .local(let cert):
                guard let src = resolveDownload(build, api: api) else { throw Core.Failure(message: "Kein Download-Link für den Build.") }
                let raw = try await download(src, to: tmp.appendingPathComponent("unsigned.ipa"), auth: api)
                let (out, res) = try await signLocally(raw, cert: cert, bundleID: app.bundle_id, request: r, api: api, tmp: tmp)
                if let b = res["bundle_id"] as? String, !b.isEmpty { bundleID = b }
                if let v = res["version"] as? String, !v.isEmpty { version = v }
                try? FileManager.default.removeItem(at: raw)
                ipa = out
                try? await api.remember(r.options, app: app.id)
            case .unsigned:
                guard let src = resolveDownload(build, api: api) else { throw Core.Failure(message: "Kein Download-Link für den Build.") }
                if r.delivery == .direct, try await stream(src, api: api) { ipa = nil }
                else { ipa = try await download(src, to: tmp.appendingPathComponent("app.ipa"), auth: api) }
            }
            if let ipa {
                try await deliver(ipa: ipa, bundleID: bundleID, version: version, title: app.name,
                                  delivery: r.delivery, api: api, openURL: openURL)
            }
            if r.delivery == .direct {
                InstalledStore.shared.record(bundleID, .init(buildID: build.id, version: version, signing: r.signing.key,
                                                             options: r.options, bundleID: r.bundleID))
            }
            finish()
            if r.delivery == .direct { await InstalledStore.shared.refresh(api: api) }
            return true
        } catch {
            finish(error)
            return false
        }
    }

    /// Eine IPA-Datei (z. B. aus „Dateien“) installieren.
    func install(file: URL, request r: Request, api: APIClient?, openURL: @escaping (URL) -> Void) async -> Bool {
        begin("Bereite vor …")
        keepAlive()
        do {
            let tmp = try workDir()
            defer { if r.delivery == .direct { try? FileManager.default.removeItem(at: tmp) } }
            var ipa = file
            var bundleID = await Self.bundleID(of: file) ?? ""
            if case .local(let cert) = r.signing {
                let (out, res) = try await signLocally(file, cert: cert, bundleID: bundleID, request: r, api: api, tmp: tmp)
                if let b = res["bundle_id"] as? String, !b.isEmpty { bundleID = b }
                ipa = out
            }
            try await deliver(ipa: ipa, bundleID: bundleID, version: "1.0", title: file.deletingPathExtension().lastPathComponent,
                              delivery: r.delivery, api: api, openURL: openURL)
            finish()
            return true
        } catch {
            finish(error)
            return false
        }
    }

    // MARK: - Installierte Apps und Updates

    func installedApps() async throws -> [[String: Any]] {
        let r = try await Core.call("apps", conn(try await port()))
        return (r["apps"] as? [[String: Any]] ?? []).map { a in
            let name = [a["name"], a["bundle_name"], a["bundle_id"]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
            return ["bundle_id": a["bundle_id"] as? String ?? "", "name": name, "version": a["version"] as? String ?? "",
                    "build": a["build"] as? String ?? ""]
        }
    }

    /// Gespeicherte Einstellungen, mit denen sich eine App ohne Rückfrage aktualisieren lässt.
    func updateRequest(for a: InstalledApp) -> Request? {
        guard let r = InstalledStore.shared.records[a.bundle_id], let s = Signing.from(r.signing) else { return nil }
        return Request(signing: s, delivery: .direct, options: r.options, bundleID: r.bundleID ?? "")
    }

    /// Mehrere Updates nacheinander; gibt die Namen der fehlgeschlagenen zurück.
    func update(_ list: [InstalledApp], model: AppModel) async -> [String] {
        var failed: [String] = []
        for a in list {
            guard let api = model.api, let r = updateRequest(for: a), let app = model.apps.first(where: { $0.id == a.app_id }),
                  let build = app.latest else { failed.append(a.name); continue }
            if await !install(api: api, build: build, app: app, request: r, openURL: { _ in }) {
                failed.append("\(a.name): \(lastError ?? "Fehler")")
            }
        }
        return failed
    }

    private let server = LocalServer()

    private func deliver(ipa: URL, bundleID: String, version: String, title: String, delivery: Delivery,
                         api: APIClient?, openURL: @escaping (URL) -> Void) async throws {
        switch delivery {
        case .direct:
            busy = "Installiere …"
            try await coreInstall(port: try await port(), ["ipa": ipa.path])
        case .safari:
            guard let api else { throw Core.Failure(message: "Für die Installation per Safari braucht es den Server (Manifest per HTTPS).") }
            busy = "Starte lokalen Server …"
            let port = try await server.start(serving: ipa)
            var bid = bundleID
            if bid.isEmpty { bid = await Self.bundleID(of: ipa) ?? "app" }
            let r: LocalInstallResponse = try await api.send("POST", "/local-install", json: [
                "url": "http://127.0.0.1:\(port)/app.ipa", "bundle_id": bid, "version": version, "title": title,
            ])
            guard r.ota_ready != false, let url = URL(string: r.itms_url) else {
                throw Core.Failure(message: "Der Server braucht HTTPS für die Installation per Safari.")
            }
            note("Bitte die Installation bestätigen und ipa-source dabei geöffnet lassen, bis der Download fertig ist.")
            openURL(url)
        }
    }

    private func coreInstall(port: Int, _ extra: [String: Any]) async throws {
        let jid = UUID().uuidString
        job = jid
        let args = conn(port).merging(extra) { $1 }.merging(["job": jid]) { $1 }
        let res = try await Core.call("install", args) { [weak self] ev in
            if let pr = ev["progress"] as? Double { self?.progress = pr / 100 }
            else if let pr = ev["progress"] as? Int { self?.progress = Double(pr) / 100 }
            if let m = ev["message"] as? String { self?.busy = m }
        }
        if let t = res["stats"] as? String { note(t) }
        note("Installiert.")
    }

    /// Schreibt die IPA schon beim Laden in den Installationsordner von iOS und installiert sie,
    /// ohne Kopie in der App. false, wenn der Server keine Teilstücke liefert.
    private func stream(_ url: URL, api: APIClient) async throws -> Bool {
        busy = "Verbinde …"
        let p = try await port()                 // vor dem Laden merken, wenn das VPN nicht läuft
        guard let dl = try await StreamDownload.open(authorized(url, api)) else { return false }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return false }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        busy = "Lade IPA …"
        let feed = Task.detached { await dl.run(into: writeEnd) }
        do {
            try await coreInstall(port: p, ["fd": Int(readEnd), "size": dl.size])   // schließt readEnd
        } catch {
            let why = dl.failure
            feed.cancel()
            if let why, !(why is CancellationError) { throw why }
            throw error
        }
        return true
    }

    private func authorized(_ url: URL, _ api: APIClient) -> URLRequest {
        var req = URLRequest(url: url)
        if url.host == api.server.host { req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization") }
        return req
    }

    private struct LocalInstallResponse: Decodable { let itms_url: String; let ota_ready: Bool? }

    private func resolveDownload(_ build: Build, api: APIClient) -> URL? {
        guard let s = build.download_url, !s.isEmpty else { return nil }
        if s.hasPrefix("http") { return URL(string: s) }
        return URL(string: api.server.absoluteString + (s.hasPrefix("/") ? s : "/" + s))
    }

    private func download(_ url: URL, to dest: URL, auth api: APIClient) async throws -> URL {
        busy = "Lade IPA …"
        let req = authorized(url, api)
        let delegate = DownloadProgress { [weak self] p in Task { @MainActor in self?.progress = p } }
        let (tmp, resp) = try await URLSession.shared.download(for: req, delegate: delegate)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw Core.Failure(message: "Download fehlgeschlagen (HTTP \(h.statusCode))")
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        progress = nil
        return dest
    }

    /// CFBundleIdentifier einer IPA (liest nur Info.plist aus dem ZIP).
    static func bundleID(of ipa: URL) async -> String? {
        (try? await Core.call("ipainfo", ["ipa": ipa.path]))?["bundle_id"] as? String
    }
}

/// Fortschritt für URLSession-Downloads (über task.progress, das auch bei async-Downloads läuft).
final class DownloadProgress: NSObject, URLSessionTaskDelegate {
    let onProgress: (Double) -> Void
    private var observation: NSKeyValueObservation?
    init(_ f: @escaping (Double) -> Void) { onProgress = f }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            self?.onProgress(p.fractionCompleted)
        }
    }
}
