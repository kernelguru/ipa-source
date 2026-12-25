import SwiftUI
import UIKit

/// Einen Build installieren: Ziel wählen, Signatur wählen, los.
struct InstallSheet: View {
    let app: AppItem
    let build: Build
    /// Vorgewähltes Apple TV
    var tvPairing: Int?

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject private var od = OnDevice.shared
    @ObservedObject private var store = DeviceStore.shared

    enum Target: String { case direct, safari, server, tv }

    @State private var target: Target = .direct
    @State private var identity = ""            // "local:…", "server:3", "apple:1"
    @State private var devicePairing: Int?
    @State private var usb = false
    @State private var autoRefresh = true
    @State private var options = SignOptions()
    @State private var bundleID = ""
    @State private var icon: Data?
    @State private var busy = false
    @State private var error: String?
    @State private var job: JobHandle?
    @State private var prepared = false

    private var isTV: Bool { build.isTV || app.isTV }
    private var isApple: Bool { identity.hasPrefix("apple:") }
    private var serverCerts: [Cert] {
        model.certs.filter { !($0.expired ?? false) && (isTV ? $0.supportsTV : $0.supportsIOS) }
    }
    private var localCerts: [DeviceStore.LocalCert] { store.certs.filter { ($0.profileExpires ?? .distantFuture) > Date() } }

    /// Womit sich für das gewählte Ziel signieren lässt.
    private var identities: [(key: String, symbol: String, title: String, subtitle: String)] {
        var out: [(String, String, String, String)] = []
        if target == .direct || target == .safari {
            out += localCerts.map { ("local:\($0.id)", "iphone", $0.name, "Zertifikat auf dem iPhone") }
        }
        if target != .server { out += serverCerts.map { ("server:\($0.id)", "server.rack", $0.name, "Zertifikat auf dem Server") } }
        if target != .direct { out += model.accounts.map { ("apple:\($0.id)", "apple.logo", $0.email, "Apple-ID · 7 Tage gültig") } }
        return out
    }

    var body: some View {
        NavigationStack {
            GlassScreen {
                header
                GlassHeader("Ziel", "scope")
                targets
                GlassHeader("Signieren mit", "signature")
                signers
                NavigationLink {
                    SignOptionsView(options: $options, bundleID: $bundleID, icon: $icon, app: app, build: build,
                                    appleID: isApple, allowIcon: identity.hasPrefix("local:"))
                } label: {
                    GlassCard {
                        GlassRow(symbol: "slider.horizontal.3", title: "Optionen und Tweaks", subtitle: optionSummary)
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, 10)
                .disabled(model.signInfo == nil)
                if let e = error ?? (od.busy == nil ? od.lastError : nil) {
                    GlassCard(tint: .red) { Label(e, systemImage: "exclamationmark.triangle").font(.callout).textSelection(.enabled) }
                }
            }
            .navigationTitle("Installieren")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Schließen", systemImage: "xmark") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) { action }
            .onAppear(perform: prepare)
            .onChange(of: identities.map(\.key), initial: true) { pickIdentity() }
            .onChange(of: model.devices) {
                if devicePairing == nil { devicePairing = (isTV ? model.appleTVs : model.iPhones).first?.pairing_id }
            }
            .sheet(item: $job, onDismiss: { dismiss() }) { h in
                JobSheet(handle: h) { _ in Task { await model.loadApple() } }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            AppIconView(url: model.resolve(app.icon), size: 58, tv: isTV)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.title3.bold())
                Text([build.versionText, build.size.map { $0.byteString }].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 6)
    }

    private var targets: some View {
        GlassCard {
            VStack(spacing: 16) {
                if isTV {
                    if model.appleTVs.isEmpty {
                        Text("Kein Apple TV gekoppelt – unter „Geräte“ koppeln.").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(model.appleTVs) { d in
                        Button { devicePairing = d.pairing_id } label: {
                            ChoiceRow(symbol: "appletv", title: d.title, subtitle: "per WLAN, muss eingeschaltet sein", selected: devicePairing == d.pairing_id)
                        }
                    }
                } else {
                    Button { target = .direct } label: {
                        ChoiceRow(symbol: "iphone.gen3", title: "Dieses iPhone",
                                  subtitle: store.pairing == nil ? "erst unter „Geräte“ koppeln" : "direkt über das eingebaute VPN", selected: target == .direct)
                    }
                    .disabled(store.pairing == nil)
                    Button { target = .safari } label: {
                        ChoiceRow(symbol: "safari", title: "Per Safari", subtitle: "ohne Pairing, iOS fragt nach", selected: target == .safari)
                    }
                    if !model.accounts.isEmpty {
                        Button { target = .server } label: {
                            ChoiceRow(symbol: "server.rack", title: "Über den Server", subtitle: "Apple-ID per WLAN oder USB", selected: target == .server)
                        }
                    }
                    if needsDevice {
                        Divider()
                        Picker("Gerät", selection: $devicePairing) {
                            ForEach(model.iPhones) { Text($0.title).tag(Int?.some($0.pairing_id)) }
                        }
                        if target == .server {
                            Picker("Weg", selection: $usb) { Text("WLAN").tag(false); Text("USB").tag(true) }.pickerStyle(.segmented)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
        }
    }

    /// Apple-ID-Signaturen gelten für ein bestimmtes, dem Server bekanntes Gerät.
    private var needsDevice: Bool { isApple && !isTV }

    @ViewBuilder private var signers: some View {
        GlassCard {
            VStack(spacing: 16) {
                if identities.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(isTV ? "Weder Apple-ID noch Zertifikat mit tvOS-Profil hinterlegt."
                             : "Noch kein Zertifikat. Füge eins auf dem iPhone hinzu oder im Web-Admin unter „Signieren“.")
                            .foregroundStyle(.secondary)
                        if !isTV { NavigationLink("Zertifikat hinzufügen") { LocalCertsView() }.buttonStyle(.glass) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(identities, id: \.key) { i in
                    Button { identity = i.key } label: {
                        ChoiceRow(symbol: i.symbol, title: i.title, subtitle: i.subtitle, selected: identity == i.key)
                    }
                    .buttonStyle(.plain)
                }
                if isApple && target != .safari {
                    Divider()
                    Toggle("Automatisch erneuern", isOn: $autoRefresh)
                }
            }
        }
    }

    private var optionSummary: String {
        guard let info = model.signInfo else { return "Server ab Version 0.13 nötig" }
        var parts = [info.summary(options, appleID: isApple)]
        if !isApple, !bundleID.isEmpty { parts.append("eigene Bundle-ID") }
        if icon != nil, identity.hasPrefix("local:") { parts.append("eigenes Icon") }
        if parts.count > 1, parts[0] == "Keine" { parts.removeFirst() }
        return parts.joined(separator: ", ")
    }

    private var action: some View {
        VStack(spacing: 10) {
            if let b = od.busy {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(b).font(.callout).lineLimit(2)
                    Spacer()
                    if let p = od.progress { Text("\(Int(p * 100)) %").font(.callout.monospacedDigit()).foregroundStyle(.secondary) }
                }
                ProgressView(value: od.progress ?? 0).opacity(od.progress == nil ? 0 : 1)
            } else {
                Button { Task { await start() } } label: {
                    if busy { ProgressView() } else { Label("Installieren", systemImage: "arrow.down.circle.fill") }
                }
                .primaryAction()
                .disabled(busy || !canStart)
            }
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private var canStart: Bool {
        guard identities.contains(where: { $0.key == identity }) else { return false }
        if isTV || needsDevice { return devicePairing != nil }
        return target != .direct || store.pairing != nil
    }

    private func prepare() {
        guard !prepared else { return }
        prepared = true
        od.lastError = nil
        if isTV {
            target = .tv
            devicePairing = tvPairing ?? model.appleTVs.first?.pairing_id
        } else {
            let last = UserDefaults.standard.string(forKey: "installTarget").flatMap(Target.init(rawValue:)) ?? .direct
            target = last == .direct && store.pairing == nil ? .safari : last == .server && model.accounts.isEmpty ? .safari : last
            devicePairing = (model.iPhones.first { $0.udid == store.pairing?.udid } ?? model.iPhones.first)?.pairing_id
        }
        options = app.sign_options ?? model.signInfo?.defaults ?? SignOptions()
        // schon installiert: gleiche Bundle-ID vorschlagen, sonst entstünde eine zweite Kopie
        let inst = InstalledStore.shared
        bundleID = inst.apps.filter { $0.app_id == app.id }.compactMap { inst.records[$0.bundle_id]?.bundleID }.first ?? ""
        pickIdentity()
        if model.signInfo == nil {
            Task {
                await model.loadSignInfo()
                if app.sign_options == nil, options.values.isEmpty { options = model.signInfo?.defaults ?? SignOptions() }
            }
        }
    }

    private func pickIdentity() {
        let keys = identities.map(\.key)
        guard !keys.contains(identity) else { return }
        let last = UserDefaults.standard.string(forKey: "installIdentity") ?? ""
        identity = keys.contains(last) ? last : keys.first ?? ""
    }

    private var appleOptions: SignOptions {
        options.only(Set((model.signInfo?.options ?? []).filter { $0.apple_id == true }.map(\.key)))
    }

    private func start() async {
        guard let api = model.api else { return }
        busy = true
        error = nil
        defer { busy = false }
        if !isTV { UserDefaults.standard.set(target.rawValue, forKey: "installTarget") }
        UserDefaults.standard.set(identity, forKey: "installIdentity")
        let id = Int(identity.split(separator: ":").last ?? "") ?? 0
        do {
            if isTV {
                let j = try await api.appleTVInstall(build: build.id, pairingID: devicePairing ?? 0, account: isApple ? id : nil,
                                                     cert: isApple ? nil : id, autoRefresh: autoRefresh,
                                                     options: isApple ? appleOptions : options)
                job = JobHandle(id: j, kind: .apple, title: app.name)
            } else if isApple {
                let via = target == .safari ? "safari" : usb ? "usb" : "wifi"
                let j = try await api.appleInstall(account: id, pairingID: devicePairing ?? 0, udid: "",
                                                   source: SideloadSource(kind: "build", build_id: build.id), via: via,
                                                   autoRefresh: autoRefresh, options: appleOptions)
                job = JobHandle(id: j, kind: .apple, title: app.name, openOTA: via == "safari")
            } else if let signing = OnDevice.Signing.from(identity) {
                let r = OnDevice.Request(signing: signing, delivery: target == .direct ? .direct : .safari, options: options,
                                         bundleID: bundleID.trimmingCharacters(in: .whitespaces),
                                         icon: identity.hasPrefix("local:") ? icon : nil)
                let ok = await od.install(api: api, build: build, app: app, request: r) { openURL($0) }
                if ok && target == .direct {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}
