import SwiftUI
import UIKit

struct SideloadRow: View {
    let sideload: Sideload
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(sideload.title).font(.body.weight(.medium)).lineLimit(1)
                if let v = sideload.version, !v.isEmpty {
                    Text(v).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                ExpiryLabel(date: sideload.expiry)
            }
            ExpiryBar(installed: APIDate.parse(sideload.installed_at), expires: sideload.expiry)
            HStack(spacing: 6) {
                Image(systemName: viaSymbol).font(.caption2)
                Text([sideload.device, viaText].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                    .lineLimit(1)
                if sideload.auto_refresh {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.caption2).foregroundStyle(.green)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if let e = sideload.last_error, !e.isEmpty, !compact {
                Text(e).font(.caption).foregroundStyle(.red).lineLimit(3)
            }
        }
        .padding(.vertical, 2)
    }

    private var viaText: String? {
        switch sideload.via {
        case "wifi": return "WLAN"
        case "usb": return "USB"
        case "safari": return "Safari"
        default: return sideload.via
        }
    }
    private var viaSymbol: String {
        switch sideload.via {
        case "wifi": return "wifi"
        case "usb": return "cable.connector"
        default: return "safari"
        }
    }
}

/// Mit der Apple-ID installierte Apps, nach Gerät.
struct SideloadsSection: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var runner = ActionRunner()
    @State private var job: JobHandle?
    @State private var showInstall = false
    @State private var confirmDelete: Sideload?

    private var grouped: [(String, [Sideload])] {
        let byDevice = Dictionary(grouping: model.sideloads) { $0.device?.isEmpty == false ? $0.device! : $0.udid }
        return byDevice.map { ($0.key, $0.value.sorted { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }) }
            .sorted { $0.0 < $1.0 }
    }

    var body: some View {
        VStack(spacing: 12) {
            if model.apple?.available == false {
                GlassCard(tint: .orange) { Text("Der Apple-ID-Helfer ist in diesem Server-Image nicht enthalten.").font(.callout) }
            } else if model.apple?.anisette_ok == false {
                GlassCard(tint: .orange) { Text("Anisette-Server nicht erreichbar – die Anmeldung bei Apple schlägt fehl.").font(.callout) }
            }
            if model.sideloads.isEmpty {
                GlassEmpty(title: "Noch nichts installiert", symbol: "person.badge.key",
                           text: model.accounts.isEmpty ? "Lege im Web-Admin unter „Apple-ID“ zuerst einen Apple-Account an."
                               : "Installiere SideStore, LiveContainer oder eine App aus der Bibliothek mit deiner Apple-ID.") {
                    if !model.accounts.isEmpty { Button("SideStore installieren") { showInstall = true }.buttonStyle(.glassProminent) }
                }
            } else {
                HStack(spacing: 12) {
                    Button { refreshAll() } label: { Label("Alle erneuern", systemImage: "arrow.clockwise") }
                    Button { showInstall = true } label: { Label("SideStore", systemImage: "plus") }.disabled(model.accounts.isEmpty)
                }
                .buttonStyle(.glass).controlSize(.large).buttonSizing(.flexible)
            }
            ForEach(grouped, id: \.0) { group in
                GlassHeader(group.0, "iphone")
                ForEach(group.1, id: \.rowID) { s in card(s) }
            }
            if !model.accounts.isEmpty {
                GlassHeader("Apple-Accounts", "person.crop.circle")
                ForEach(model.accounts, id: \.rowID) { a in
                    GlassCard {
                        GlassRow(symbol: "apple.logo", title: a.email,
                                 subtitle: (a.last_error?.isEmpty == false ? a.last_error : nil) ?? a.team_name ?? a.name,
                                 color: a.last_error?.isEmpty == false ? .red : .primary, chevron: false)
                    }
                }
            }
        }
        .sheet(isPresented: $showInstall) { SideStoreInstallSheet { job = $0 } }
        .sheet(item: $job) { h in JobSheet(handle: h) { _ in Task { await model.loadApple() } } }
        .confirmationDialog("Eintrag entfernen?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { s in
            Button("Entfernen", role: .destructive) {
                runner.run("Entferne …") {
                    try await model.api?.deleteSideload(s.id)
                    await model.loadApple()
                }
            }
        } message: { _ in Text("Die App bleibt auf dem Gerät, wird aber nicht mehr erneuert.") }
        .actionRunner(runner)
    }

    private func card(_ s: Sideload) -> some View {
        GlassCard {
            HStack(alignment: .top, spacing: 12) {
                SideloadRow(sideload: s)
                Menu {
                    Button { refresh(s) } label: { Label(s.via == "safari" ? "Neu signieren (Safari)" : "Jetzt erneuern", systemImage: "arrow.clockwise") }
                    if s.via != "safari" {
                        Toggle(isOn: Binding(get: { s.auto_refresh }, set: { _ in toggleAuto(s) })) {
                            Label("Automatisch erneuern", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    if s.via == "safari", let path = s.ota_url, !path.isEmpty, let url = model.api?.itmsURL(forInstallPath: path) {
                        Link(destination: url) { Label("Per Safari installieren", systemImage: "safari") }
                    }
                    Button(role: .destructive) { confirmDelete = s } label: { Label("Entfernen", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 30, height: 30).contentShape(.rect)
                }
                .accessibilityLabel("Aktionen für \(s.title)")
            }
        }
    }

    private func refresh(_ s: Sideload) {
        runner.run("Starte …") {
            guard let api = model.api else { throw APIError.notConfigured }
            let id = try await api.refreshSideload(s.id)
            job = JobHandle(id: id, kind: .apple, title: s.title, openOTA: s.via == "safari")
        }
    }

    private func refreshAll() {
        runner.run("Starte …") {
            guard let api = model.api else { throw APIError.notConfigured }
            job = JobHandle(id: try await api.refreshAll(), kind: .apple, title: "Alle erneuern")
        }
    }

    private func toggleAuto(_ s: Sideload) {
        runner.run("Speichere …") {
            try await model.api?.setAutoRefresh(s.id, !s.auto_refresh)
            await model.loadApple()
        }
    }
}

/// LiveContainer + SideStore oder SideStore mit der Apple-ID installieren.
struct SideStoreInstallSheet: View {
    var onStart: (JobHandle) -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var kind = "lc-sidestore"
    @State private var channel = "nightly"
    @State private var accountID: Int?
    @State private var target = AppleTarget()
    @State private var autoRefresh = true
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section("App") {
                        Picker("App", selection: $kind) {
                            ForEach((model.apple?.sources ?? ["lc-sidestore": "LiveContainer + SideStore", "sidestore": "SideStore"])
                                .sorted(by: { $0.key < $1.key }), id: \.key) { pair in
                                Text(pair.value).tag(pair.key)
                            }
                        }
                        Picker("Version", selection: $channel) {
                            Text("Nightly").tag("nightly")
                            Text("Stable").tag("stable")
                        }
                        .pickerStyle(.segmented)
                        if channel == "stable" {
                            Text("Stable (0.6.x) versteht kein RPPairing. Ab iOS 17.4 lieber Nightly nehmen.")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                    }
                    AccountPicker(accountID: $accountID)
                    AppleTargetSection(target: $target, allowTV: false)
                    if target.via != "safari" {
                        Toggle("Automatisch erneuern", isOn: $autoRefresh)
                    }
                    if let error { Section { Text(error).foregroundStyle(.red) } }
                }
                .glassRows()
            }
            .glassForm()
            .navigationTitle("Installieren")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { Task { await start() } }.disabled(busy || accountID == nil || !target.isValid)
                }
            }
            .onAppear { accountID = accountID ?? model.accounts.first?.id; target.preselect(model.iPhones) }
        }
    }

    private func start() async {
        guard let api = model.api, let accountID else { return }
        busy = true
        defer { busy = false }
        do {
            let id = try await api.appleInstall(account: accountID, pairingID: target.pairingID ?? 0, udid: target.manualUDID,
                                                source: SideloadSource(kind: kind, channel: channel), via: target.via,
                                                autoRefresh: autoRefresh)
            dismiss()
            onStart(JobHandle(id: id, kind: .apple, title: model.apple?.sources?[kind] ?? "SideStore", openOTA: target.via == "safari"))
        } catch { self.error = error.localizedDescription }
    }
}

struct AccountPicker: View {
    @Binding var accountID: Int?
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Section("Apple-ID") {
            if model.accounts.isEmpty {
                Text("Kein Apple-Account – im Web-Admin anlegen.").foregroundStyle(.secondary)
            } else {
                Picker("Account", selection: $accountID) {
                    ForEach(model.accounts) { a in Text(a.email).tag(Int?.some(a.id)) }
                }
            }
        }
    }
}

/// Ziel einer Apple-ID-Installation: Gerät + Weg (WLAN, USB, Safari).
struct AppleTarget {
    var pairingID: Int?
    var via = "wifi"
    var manualUDID = ""

    var isValid: Bool {
        if pairingID != nil { return true }
        return via == "safari" && manualUDID.range(of: "^[0-9A-Fa-f-]{24,40}$", options: .regularExpression) != nil
    }

    mutating func preselect(_ devices: [AppleDevice]) {
        if pairingID == nil { pairingID = devices.first?.pairing_id }
    }
}

struct AppleTargetSection: View {
    @Binding var target: AppleTarget
    var allowTV: Bool
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Section {
            Picker("Gerät", selection: $target.pairingID) {
                ForEach(allowTV ? model.devices : model.iPhones) { d in
                    Text(d.title + (d.ios.map { $0.isEmpty ? "" : " (\(d.isTV ? "tvOS" : "iOS") \($0))" } ?? "")).tag(Int?.some(d.pairing_id))
                }
                if target.via == "safari" { Text("Andere UDID …").tag(Int?.none) }
            }
            if target.pairingID == nil && target.via == "safari" {
                TextField("UDID des iPhones", text: $target.manualUDID)
                    .font(.body.monospaced()).textInputAutocapitalization(.characters).autocorrectionDisabled()
            }
            Picker("Weg", selection: $target.via) {
                Text("WLAN").tag("wifi")
                Text("USB").tag("usb")
                Text("Safari").tag("safari")
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Ziel")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        switch target.via {
        case "wifi": return "Der Server installiert per WLAN. Das iPhone muss entsperrt und im selben Netz sein."
        case "usb": return "Das iPhone hängt per USB am Server."
        default: return "Der Server signiert nur. Danach öffnet sich die Installation per Safari (OTA, braucht HTTPS)."
        }
    }
}
