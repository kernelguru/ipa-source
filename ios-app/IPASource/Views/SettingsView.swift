import SwiftUI
import UIKit
import UserNotifications

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = DeviceStore.shared
    @State private var confirmLogout = false

    var body: some View {
        NavigationStack {
            GlassScreen {
                GlassHeader("Quellen und Signieren", "shippingbox")
                link("shippingbox", "Quellen", "Repos hinzufügen und aktualisieren", "\(model.sources.count)") { SourcesView() }
                link("signature", "Zertifikate auf dem iPhone", "für das Signieren ohne Server", "\(store.certs.count)") { LocalCertsView() }
                if model.signInfo != nil {
                    link("slider.horizontal.3", "Standard-Optionen", model.signInfo.map { $0.summary($0.defaults) }) { DefaultOptionsView() }
                    link("puzzlepiece.extension", "Tweaks", ".dylib und .deb", "\(model.signInfo?.tweaks.count ?? 0)") { TweaksView() }
                }
                GlassHeader("App", "gearshape")
                link("bell.badge", "Mitteilungen", "Erinnerung vor dem Ablauf") { NotificationSettingsView() }
                link("square.2.layers.3d", "Kurzbefehle", "z. B. automatisch zu Hause erneuern") { ShortcutsInfoView() }
                GlassHeader("Server", "server.rack")
                GlassCard {
                    VStack(spacing: 12) {
                        LabeledContent("Adresse", value: model.credentials.flatMap { URL(string: $0.server)?.host } ?? "–")
                        LabeledContent("Benutzer", value: model.credentials?.username ?? "–")
                        LabeledContent("Version", value: model.serverVersion ?? "–")
                    }
                }
                HStack(spacing: 12) {
                    if let url = model.api?.server { Link(destination: url) { Label("Web-Admin", systemImage: "safari") } }
                    Button("Abmelden", role: .destructive) { confirmLogout = true }
                }
                .buttonStyle(.glass).controlSize(.large).buttonSizing(.flexible)
                Text("ipa-source \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))")
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 6)
            }
            .navigationTitle("Mehr")
            .confirmationDialog("Abmelden?", isPresented: $confirmLogout, titleVisibility: .visible) {
                Button("Abmelden", role: .destructive) { model.signOut() }
            } message: { Text("Das API-Token bleibt auf dem Server bestehen und kann im Web-Admin gelöscht werden.") }
        }
    }

    private func link<D: View>(_ symbol: String, _ title: String, _ subtitle: String?, _ value: String? = nil,
                               @ViewBuilder to destination: @escaping () -> D) -> some View {
        NavigationLink { destination() } label: {
            GlassCard { GlassRow(symbol: symbol, title: title, subtitle: subtitle, value: value) }
        }
        .buttonStyle(.plain)
    }
}

struct NotificationSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(Prefs.notifyEnabledKey) private var notifyEnabled = true
    @AppStorage(Prefs.notifyLeadKey) private var notifyLeadHours = 24
    @State private var permission: UNAuthorizationStatus = .notDetermined

    var body: some View {
        Form {
            Group {
                Section {
                    Toggle("Vor Ablauf erinnern", isOn: $notifyEnabled)
                    if notifyEnabled {
                        Picker("Erste Erinnerung", selection: $notifyLeadHours) {
                            Text("12 Std. vorher").tag(12)
                            Text("1 Tag vorher").tag(24)
                            Text("2 Tage vorher").tag(48)
                        }
                    }
                    if permission == .denied {
                        Button("Mitteilungen in den Einstellungen erlauben") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                } footer: {
                    Text("Erinnert zusätzlich 3 Std. vorher und meldet, wenn eine Erneuerung fehlgeschlagen ist. Alles läuft auf dem iPhone, ohne Push-Server.")
                }
            }
            .glassRows()
        }
        .glassForm()
        .navigationTitle("Mitteilungen")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refreshPermission() }
        .onChange(of: notifyEnabled) { _, on in
            Task {
                if on { _ = await Notifier.requestPermission() }
                await refreshPermission()
                await Notifier.reschedule(model.sideloads, enabled: on, leadHours: notifyLeadHours)
            }
        }
        .onChange(of: notifyLeadHours) { _, h in
            Task { await Notifier.reschedule(model.sideloads, enabled: notifyEnabled, leadHours: h) }
        }
    }

    private func refreshPermission() async {
        permission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

struct ShortcutsInfoView: View {
    var body: some View {
        Form {
            Group {
                Section {
                    Label("Alle Apps erneuern", systemImage: "arrow.clockwise.circle")
                    Label("Ablauf der Apps", systemImage: "clock")
                    Label("Quellen aktualisieren", systemImage: "shippingbox")
                    Label("IPA-Link senden", systemImage: "link")
                } footer: {
                    Text("Diese Aktionen findest du in der Kurzbefehle-App unter „ipa-source“. Tipp: Eine Automation „Wenn ich nach Hause komme“ mit „Alle Apps erneuern“ trifft dein iPhone meist entsperrt und im Heimnetz.")
                }
            }
            .glassRows()
        }
        .glassForm()
        .navigationTitle("Kurzbefehle")
        .navigationBarTitleDisplayMode(.inline)
    }
}
