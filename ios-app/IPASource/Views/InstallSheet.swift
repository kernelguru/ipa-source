import SwiftUI
import UIKit

/// Einen Build installieren: per Apple-ID (WLAN/USB/Safari), mit eigenem Zertifikat (Safari)
/// oder aufs Apple TV (Apple-ID oder eigenes Zertifikat).
struct InstallSheet: View {
    let app: AppItem
    let build: Build

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    enum Method: String, CaseIterable, Identifiable {
        case appleID, cert, onDevice
        var id: String { rawValue }
        var title: String {
            switch self {
            case .appleID: return "Apple-ID"
            case .cert: return "Zertifikat"
            case .onDevice: return "Dieses iPhone"
            }
        }
    }

    @State private var method: Method = .appleID
    @State private var accountID: Int?
    @State private var certID: Int?
    @State private var target = AppleTarget()
    @State private var tvPairingID: Int?
    @State private var autoRefresh = true
    @State private var busy = false
    @State private var status: String?
    @State private var error: String?
    @State private var job: JobHandle?
    @State private var odSigning = "local:"
    @State private var delivery: OnDevice.Delivery = .direct
    @ObservedObject private var od = OnDevice.shared
    @ObservedObject private var store = DeviceStore.shared

    private var isTV: Bool { build.isTV || app.isTV }
    private var usableCerts: [Cert] {
        model.certs.filter { c in !(c.expired ?? false) && (isTV ? c.supportsTV : c.supportsIOS) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        AppIconView(url: model.resolve(app.icon), size: 44, tv: isTV)
                        VStack(alignment: .leading) {
                            Text(app.name).font(.headline)
                            Text(build.versionText).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Picker("Signieren mit", selection: $method) {
                        ForEach(Method.allCases.filter { !(isTV && $0 == .onDevice) }) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(method == .appleID
                         ? "Kostenlose Apple-ID: 7 Tage gültig, höchstens 3 Apps gleichzeitig. ipa-source erneuert automatisch."
                         : method == .cert
                         ? "Mit deinem eigenen Zertifikat signiert der Server (zsign). Gültig, solange Zertifikat und Profil gültig sind."
                         : "Signieren und installieren direkt auf diesem iPhone – mit einem Zertifikat auf dem iPhone oder auf dem Server.")
                }

                if isTV {
                    Section {
                        if model.appleTVs.isEmpty {
                            Text("Kein Apple TV gekoppelt – unter „Geräte“ koppeln.").foregroundStyle(.secondary)
                        } else {
                            Picker("Apple TV", selection: $tvPairingID) {
                                ForEach(model.appleTVs) { d in Text(d.title).tag(Int?.some(d.pairing_id)) }
                            }
                        }
                    } header: { Text("Ziel") } footer: {
                        Text("Installation per WLAN. Das Apple TV muss eingeschaltet sein.")
                    }
                }

                switch method {
                case .appleID:
                    AccountPicker(accountID: $accountID)
                    if !isTV { AppleTargetSection(target: $target, allowTV: false) }
                    if isTV || target.via != "safari" {
                        Toggle("Automatisch erneuern", isOn: $autoRefresh)
                    }
                case .onDevice:
                    Section {
                        Picker("Zertifikat", selection: $odSigning) {
                            ForEach(store.certs) { Text("\($0.name) (iPhone)").tag("local:\($0.id)") }
                            ForEach(usableCerts) { Text("\($0.name) (Server)").tag("server:\($0.id)") }
                        }
                        if store.certs.isEmpty {
                            NavigationLink("Zertifikat auf dem iPhone hinzufügen") { LocalCertsView() }
                        }
                    } header: { Text("Signieren") }
                    DeliveryPicker(delivery: $delivery)
                    if let b = od.busy {
                        Section {
                            HStack { ProgressView(); Text(b).font(.callout) }
                            if let p = od.progress { ProgressView(value: p) }
                        }
                    }
                    if let e = od.lastError { Section { Text(e).foregroundStyle(.red).font(.callout) } }
                case .cert:
                    Section {
                        if usableCerts.isEmpty {
                            Text(isTV ? "Kein gültiges Zertifikat mit tvOS-Profil hinterlegt." : "Kein gültiges Zertifikat hinterlegt – im Web-Admin unter „Signieren“ hinzufügen.")
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Zertifikat", selection: $certID) {
                                ForEach(usableCerts) { c in
                                    Text(c.name + (c.is_default == true ? " (Standard)" : "")).tag(Int?.some(c.id))
                                }
                            }
                            if let c = usableCerts.first(where: { $0.id == certID }), let exp = APIDate.parse(c.profile_expires) {
                                LabeledContent("Profil gültig bis", value: exp.formatted(date: .abbreviated, time: .omitted))
                            }
                        }
                    } header: { Text("Zertifikat") } footer: {
                        if !isTV { Text("Nach dem Signieren öffnet sich die Installation per Safari.") }
                    }
                    if !model.zsignAvailable {
                        Section { Label("zsign fehlt im Server-Image.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    }
                }

                if let status { Section { HStack { ProgressView(); Text(status) } } }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle("Installieren")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { Task { await start() } }.disabled(busy || !canStart)
                }
            }
            .onAppear(perform: preselect)
            .sheet(item: $job, onDismiss: { dismiss() }) { h in
                JobSheet(handle: h) { _ in Task { await model.loadApple() } }
            }
        }
    }

    private var canStart: Bool {
        switch method {
        case .appleID:
            guard accountID != nil else { return false }
            return isTV ? tvPairingID != nil : target.isValid
        case .cert:
            return certID != nil && (!isTV || tvPairingID != nil)
        case .onDevice:
            return odSigningValue != nil && od.busy == nil && (delivery == .safari || store.pairing != nil)
        }
    }

    private var odSigningValue: OnDevice.Signing? {
        if odSigning.hasPrefix("local:"), let c = store.certs.first(where: { "local:\($0.id)" == odSigning }) { return .local(c) }
        if odSigning.hasPrefix("server:"), let id = Int(odSigning.dropFirst(7)) { return .server(id) }
        return nil
    }

    private func preselect() {
        accountID = accountID ?? model.accounts.first?.id
        target.preselect(model.iPhones)
        tvPairingID = tvPairingID ?? model.appleTVs.first?.pairing_id
        certID = certID ?? (usableCerts.first(where: { $0.is_default == true }) ?? usableCerts.first)?.id
        if model.accounts.isEmpty && !usableCerts.isEmpty { method = .cert }
        if let c = store.certs.first { odSigning = "local:\(c.id)" }
        else if let c = usableCerts.first { odSigning = "server:\(c.id)" }
    }

    private func start() async {
        guard let api = model.api else { return }
        busy = true
        error = nil
        defer { busy = false; status = nil }
        do {
            switch (method, isTV) {
            case (.appleID, true):
                let id = try await api.appleTVInstall(build: build.id, pairingID: tvPairingID ?? 0, account: accountID, autoRefresh: autoRefresh)
                job = JobHandle(id: id, kind: .apple, title: app.name)
            case (.cert, true):
                let id = try await api.appleTVInstall(build: build.id, pairingID: tvPairingID ?? 0, cert: certID)
                job = JobHandle(id: id, kind: .apple, title: app.name)
            case (.appleID, false):
                let id = try await api.appleInstall(account: accountID ?? 0, pairingID: target.pairingID ?? 0, udid: target.manualUDID,
                                                    source: SideloadSource(kind: "build", build_id: build.id),
                                                    via: target.via, autoRefresh: autoRefresh)
                job = JobHandle(id: id, kind: .apple, title: app.name, openOTA: target.via == "safari")
            case (.cert, false):
                try await signAndOpen(api)
            case (.onDevice, _):
                guard let sig = odSigningValue else { return }
                let ok = await od.install(api: api, build: build, app: app, signing: sig, delivery: delivery) { openURL($0) }
                if ok && delivery == .direct { dismiss() }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Eigenes Zertifikat: signieren lassen, warten, dann per Safari (itms-services) installieren.
    private func signAndOpen(_ api: APIClient) async throws {
        guard let certID else { return }
        status = "Signiere …"
        var s = try await api.sign(build: build.id, cert: certID)
        while s.status == "wartet" || s.status == "läuft" {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            s = try await api.signed(s.id)
        }
        guard s.status == "fertig" else { throw APIError.server(500, s.error ?? "Signieren fehlgeschlagen") }
        guard s.ota_ready != false, let link = s.itms_url, let url = URL(string: link) else {
            throw APIError.server(400, "Installation per Safari braucht HTTPS – Basis-URL des Servers prüfen.")
        }
        status = "Öffne Installation …"
        openURL(url)
        dismiss()
    }
}
