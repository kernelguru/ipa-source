import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// „Dieses iPhone“: Loopback-VPN, Pairing direkt auf dem Gerät, Pairing-Datei verteilen,
/// eigene Zertifikate und Installieren ohne Umweg über den Server.
struct OnDeviceView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var od = OnDevice.shared
    @ObservedObject private var vpn = VPN.shared
    @ObservedObject private var store = DeviceStore.shared
    @Environment(\.openURL) private var openURL

    @State private var pinInput = ""
    @State private var targets: [OnDevice.TargetApp] = []
    @State private var selected: Set<String> = []
    @State private var showTargets = false
    @State private var importIPA = false
    @State private var fileToInstall: URL?
    @State private var confirmDelete = false
    @State private var message: String?

    var body: some View {
        List {
            Group {
                vpnSection
                if let p = store.pairing { pairedSection(p) } else { pairSection }
                if let pin = od.pin {
                    Section("PIN") {
                        Text(pin).font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                            .frame(maxWidth: .infinity).textSelection(.enabled)
                        Text("Diese PIN am iPhone im Koppeln-Dialog eingeben. Sie kommt auch als Mitteilung.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if od.needPin {
                    Section("Code vom Gerät") {
                        HStack {
                            TextField("Code", text: $pinInput).keyboardType(.numberPad).font(.title3.monospacedDigit())
                            Button("Koppeln") { od.submitPin(pinInput.filter(\.isNumber)); pinInput = "" }
                                .buttonStyle(.borderedProminent).disabled(pinInput.filter(\.isNumber).count < 4)
                        }
                    }
                }
                Section {
                    NavigationLink { LocalCertsView() } label: {
                        LabeledContent { Text("\(store.certs.count)") } label: { Label("Zertifikate auf dem iPhone", systemImage: "signature") }
                    }
                    Button { importIPA = true } label: { Label("IPA aus Dateien installieren", systemImage: "square.and.arrow.down.on.square") }
                        .disabled(store.pairing == nil && store.certs.isEmpty)
                } header: { Text("Signieren & Installieren") } footer: {
                    Text("Apps aus der Bibliothek installierst du dort über „Installieren“.")
                }
                if let busy = od.busy {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(busy).font(.callout)
                            Spacer()
                            Button("Stopp") { od.cancel() }.font(.callout)
                        }
                        if let p = od.progress { ProgressView(value: p) }
                    }
                }
                if let e = od.lastError {
                    Section { Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.callout).textSelection(.enabled) }
                }
                if !od.log.isEmpty {
                    Section("Verlauf") {
                        ForEach(Array(od.log.enumerated()), id: \.offset) { _, l in
                            Text(l).font(.footnote.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .glassRows()
        }
        .glassForm()
        .navigationTitle("Dieses iPhone")
        .task { await vpn.load() }
        .sheet(isPresented: $showTargets) { targetSheet }
        .sheet(item: Binding(get: { fileToInstall.map(UploadItem.init) }, set: { fileToInstall = $0?.url })) { item in
            InstallFileSheet(file: item.url)
        }
        .fileImporter(isPresented: $importIPA, allowedContentTypes: [.ipa, .data]) { r in
            if case .success(let url) = r { fileToInstall = copyIn(url) }
        }
        .confirmationDialog("Pairing auf diesem iPhone löschen?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Löschen", role: .destructive) { store.clearPairing() }
        }
        .alert("Erledigt", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    // MARK: - Abschnitte

    private var vpnSection: some View {
        Section {
            HStack {
                Label("VPN", systemImage: vpn.isOn ? "lock.shield.fill" : "lock.shield")
                    .foregroundStyle(vpn.isOn ? Color.green : Color.primary)
                Spacer()
                Text(vpn.statusText).foregroundStyle(.secondary)
            }
            Button(vpn.isOn ? "VPN ausschalten" : "VPN einschalten") {
                Task { if vpn.isOn { vpn.stop() } else { await vpn.start() } }
            }
            if let e = vpn.error { Text(e).font(.caption).foregroundStyle(.red) }
        } footer: {
            Text("Lokales VPN wie LocalDevVPN: Es leitet nur Verbindungen an 10.7.0.1 zurück aufs iPhone, damit ipa-source mit den Diensten des iPhones sprechen kann. Kein Datenverkehr verlässt das Gerät. Braucht ein Zertifikat mit Network-Extension-Recht.")
        }
    }

    private var pairSection: some View {
        Section {
            Button { Task { await od.pairAsComputer() } } label: {
                Label("Als Computer koppeln (iOS 27)", systemImage: "link.badge.plus")
            }
            .disabled(od.busy != nil)
            Button { Task { await od.pairWithCode() } } label: {
                Label("Mit Code vom Gerät koppeln", systemImage: "number.square")
            }
            .disabled(od.busy != nil)
        } header: { Text("Pairing") } footer: {
            Text("ipa-source erscheint am iPhone als Computer zum Koppeln. Dort „ipa-source“ wählen und die PIN eingeben, die hier und als Mitteilung erscheint. Danach entsteht eine RPPairing-Datei, ganz ohne Computer.")
        }
    }

    private func pairedSection(_ p: DeviceStore.Pairing) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: "iphone").foregroundStyle(.tint)
                    Text(p.name.isEmpty ? "Dieses iPhone" : p.name).font(.headline)
                    Spacer()
                    Badge(text: "RPPairing", color: .purple)
                }
                if !p.udid.isEmpty {
                    Text(p.udid).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text([p.ios.isEmpty ? nil : "iOS \(p.ios)", p.model.isEmpty ? nil : p.model,
                      p.rpPort > 0 ? "Port \(p.rpPort)" : nil, "seit \(p.created.formatted(date: .abbreviated, time: .omitted))"]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                if p.uploadedPairingID != nil {
                    Label("Auch auf dem Server", systemImage: "checkmark.icloud").font(.caption).foregroundStyle(.green)
                }
            }
            Button { Task { await od.verify() } } label: { Label("Prüfen", systemImage: "checkmark.shield") }
            Button { Task { await loadTargets() } } label: {
                Label("In StikDebug, SideStore, LiveContainer … kopieren", systemImage: "doc.on.doc")
            }
            Button {
                Task {
                    guard let api = model.api else { return }
                    await od.upload(api: api)
                    if od.lastError == nil { message = "Pairing-Datei auf dem Server gespeichert."; await model.loadPairings() }
                }
            } label: { Label("Auf den Server laden", systemImage: "icloud.and.arrow.up") }
            .disabled(model.api == nil)
            if let data = store.pairingData, let url = try? temporaryFile(named: "\(p.udid.isEmpty ? "iPhone" : p.udid)-rppairing.plist", data: data) {
                ShareLink(item: url) { Label("Pairing-Datei teilen", systemImage: "square.and.arrow.up") }
            }
            Button("Neu koppeln") { Task { await od.pairAsComputer() } }.disabled(od.busy != nil)
            Button("Pairing löschen", role: .destructive) { confirmDelete = true }
        } header: { Text("Pairing") }
    }

    private var targetSheet: some View {
        NavigationStack {
            List {
                Group {
                    if targets.isEmpty {
                        Text("Keine passende App gefunden (StikDebug, SideStore, LiveContainer, Feather …).").foregroundStyle(.secondary)
                    }
                    ForEach(targets) { t in
                        Button {
                            if selected.contains(t.id) { selected.remove(t.id) } else { selected.insert(t.id) }
                        } label: {
                            HStack {
                                Image(systemName: selected.contains(t.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(.tint)
                                VStack(alignment: .leading) {
                                    Text(t.name).foregroundStyle(.primary)
                                    Text("\(t.bundleID) · Documents/\(t.path)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .glassRows()
            }
            .glassForm()
            .navigationTitle("Kopieren in …")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { showTargets = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Kopieren") {
                        let chosen = targets.filter { selected.contains($0.id) }
                        showTargets = false
                        Task {
                            let done = await od.push(to: chosen)
                            if !done.isEmpty { message = "Kopiert nach: \(done.joined(separator: ", ")). Die Apps neu starten." }
                        }
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }

    private func loadTargets() async {
        od.busy = "Suche Apps …"
        od.lastError = nil
        do {
            targets = try await od.findTargets()
            selected = Set(targets.map(\.id))
            od.busy = nil
            showTargets = true
        } catch {
            od.busy = nil
            od.lastError = error.localizedDescription
        }
    }

    private func copyIn(_ url: URL) -> URL? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        return (try? FileManager.default.copyItem(at: url, to: dest)) != nil ? dest : nil
    }
}

/// Zertifikate (.p12 + .mobileprovision) für das Signieren auf dem iPhone.
struct LocalCertsView: View {
    @ObservedObject private var store = DeviceStore.shared
    @State private var showAdd = false

    var body: some View {
        List {
            Group {
                if store.certs.isEmpty {
                    Text("Noch kein Zertifikat. Füge eine .p12-Datei mit Passwort und das passende .mobileprovision hinzu.")
                        .foregroundStyle(.secondary)
                }
                ForEach(store.certs) { c in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(c.name).font(.body.weight(.medium))
                        Text(c.team).font(.caption).foregroundStyle(.secondary)
                        Text("Profil „\(c.profileName)“ · \(c.appID)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        HStack(spacing: 6) {
                            if let e = c.profileExpires {
                                Badge(text: e < Date() ? "abgelaufen" : "bis \(e.formatted(date: .abbreviated, time: .omitted))",
                                      color: e < Date() ? .red : .green)
                            }
                            if c.hasNetworkExtension { Badge(text: "VPN-Recht", color: .purple) }
                        }
                    }
                    .swipeActions { Button(role: .destructive) { store.deleteCert(c) } label: { Label("Löschen", systemImage: "trash") } }
                }
            }
            .glassRows()
        }
        .glassForm()
        .navigationTitle("Zertifikate")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showAdd = true } label: { Image(systemName: "plus") } } }
        .sheet(isPresented: $showAdd) { AddLocalCertSheet() }
    }
}

struct AddLocalCertSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var p12: Picked?
    @State private var profile: Picked?
    @State private var password = ""
    @State private var picking = false
    @State private var target = Kind.p12
    @State private var error: String?

    enum Kind { case p12, profile }

    /// Gleich beim Auswählen gelesen, der Zugriff auf die Datei gilt nur kurz.
    struct Picked {
        let name: String
        let data: Data
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        Button { target = .p12; picking = true } label: {
                            LabeledContent("Zertifikat (.p12)", value: p12?.name ?? "auswählen")
                        }
                        SecureField("Passwort", text: $password)
                        Button { target = .profile; picking = true } label: {
                            LabeledContent("Profil (.mobileprovision)", value: profile?.name ?? "auswählen")
                        }
                    } footer: {
                        Text("Du kannst beide Dateien auf einmal auswählen. Das Passwort liegt im Schlüsselbund dieses iPhones.")
                    }
                    if let error { Section { Text(error).foregroundStyle(.red) } }
                }
                .glassRows()
            }
            .glassForm()
            .navigationTitle("Zertifikat hinzufügen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sichern") { save() }.disabled(p12 == nil || profile == nil)
                }
            }
            // „picking“ ist hier schon wieder false: Das gemeinte Feld steht deshalb getrennt in „target“.
            .fileImporter(isPresented: $picking, allowedContentTypes: [.data], allowsMultipleSelection: true) { r in
                error = nil
                do {
                    for url in try r.get() {
                        let file = Picked(name: url.lastPathComponent, data: try read(url))
                        switch kind(of: url) {
                        case .p12: p12 = file
                        case .profile: profile = file
                        }
                    }
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    /// Die Endung entscheidet, sonst das angetippte Feld.
    private func kind(of url: URL) -> Kind {
        switch url.pathExtension.lowercased() {
        case "p12", "pfx": .p12
        case "mobileprovision", "provisionprofile": .profile
        default: target
        }
    }

    private func read(_ url: URL) throws -> Data {
        let a = url.startAccessingSecurityScopedResource()
        defer { if a { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    private func save() {
        guard let p12, let profile else { return }
        do {
            _ = try DeviceStore.shared.importCert(p12: p12.data, password: password, profile: profile.data)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

/// IPA aus „Dateien“ auf diesem iPhone installieren.
struct InstallFileSheet: View {
    let file: URL
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var od = OnDevice.shared
    @ObservedObject private var store = DeviceStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var certID: String?
    @State private var delivery: OnDevice.Delivery = .direct
    @State private var done = false
    @State private var options = SignOptions()
    @State private var bundleID = ""
    @State private var icon: Data?

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section { LabeledContent("Datei", value: file.lastPathComponent) }
                    Section("Signieren") {
                        Picker("Zertifikat", selection: $certID) {
                            Text("Nicht signieren (schon signiert)").tag(String?.none)
                            ForEach(store.certs) { Text($0.name).tag(String?.some($0.id)) }
                        }
                    }
                    if certID != nil {
                        Section {
                            NavigationLink { FileOptions(options: $options, bundleID: $bundleID, icon: $icon) } label: {
                                LabeledContent("Optionen und Tweaks", value: model.signInfo?.summary(options) ?? "–")
                            }
                            .disabled(model.signInfo == nil)
                        }
                    }
                    DeliveryPicker(delivery: $delivery)
                    if let b = od.busy {
                        Section {
                            HStack { ProgressView(); Text(b) }
                            if let p = od.progress { ProgressView(value: p) }
                        }
                    }
                    if let e = od.lastError { Section { Text(e).foregroundStyle(.red) } }
                    if done { Section { Label("Fertig", systemImage: "checkmark.circle.fill").foregroundStyle(.green) } }
                }
                .glassRows()
            }
            .glassForm()
            .navigationTitle("Installieren")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(done ? "Fertig" : "Abbrechen") { od.cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        Task {
                            let s: OnDevice.Signing = store.certs.first { $0.id == certID }.map { OnDevice.Signing.local($0) } ?? OnDevice.Signing.unsigned
                            let r = OnDevice.Request(signing: s, delivery: delivery, options: options, bundleID: bundleID, icon: icon)
                            done = await od.install(file: file, request: r, api: model.api) { openURL($0) }
                        }
                    }
                    .disabled(od.busy != nil || (delivery == .direct && store.pairing == nil))
                }
            }
            .onAppear {
                certID = certID ?? store.certs.first?.id
                if options.values.isEmpty { options = model.signInfo?.defaults ?? SignOptions() }
            }
        }
    }
}

/// Optionen für eine einzelne Datei: ohne Bibliothekseintrag, aber mit Name, Icon und Tweaks.
private struct FileOptions: View {
    @Binding var options: SignOptions
    @Binding var bundleID: String
    @Binding var icon: Data?
    var body: some View {
        SignOptionsView(options: $options, bundleID: $bundleID, icon: $icon, single: true, allowIcon: true)
    }
}

struct DeliveryPicker: View {
    @Binding var delivery: OnDevice.Delivery
    @ObservedObject private var store = DeviceStore.shared

    var body: some View {
        Section {
            Picker("Installieren", selection: $delivery) {
                Text("Direkt (VPN)").tag(OnDevice.Delivery.direct)
                Text("Per Safari").tag(OnDevice.Delivery.safari)
            }
            .pickerStyle(.segmented)
        } header: { Text("Installieren") } footer: {
            Text(delivery == .direct
                 ? (store.pairing == nil ? "Braucht ein Pairing unter „Dieses iPhone“." : "Über das eingebaute VPN direkt an den Installationsdienst – schnell, auch für große Apps.")
                 : "ipa-source stellt die IPA lokal bereit, das Manifest kommt per HTTPS vom Server. ipa-source dabei geöffnet lassen.")
        }
    }
}
