import SwiftUI
import UIKit
import UserNotifications

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(Prefs.notifyEnabledKey) private var notifyEnabled = true
    @AppStorage(Prefs.notifyLeadKey) private var notifyLeadHours = 24
    @State private var permission: UNAuthorizationStatus = .notDetermined
    @State private var confirmLogout = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    LabeledContent("Adresse", value: model.credentials?.server ?? "–")
                    LabeledContent("Benutzer", value: model.credentials?.username ?? "–")
                    LabeledContent("Version", value: model.serverVersion ?? "–")
                    if let url = model.api?.server {
                        Link(destination: url) { Label("Web-Admin öffnen", systemImage: "safari") }
                    }
                }

                Section {
                    NavigationLink { SourcesView() } label: {
                        LabeledContent {
                            Text("\(model.sources.count)")
                        } label: { Label("Quellen", systemImage: "shippingbox") }
                    }
                }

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
                } header: { Text("Mitteilungen") } footer: {
                    Text("Lokale Erinnerungen vor dem Ablauf deiner Apple-ID-Apps, zusätzlich 3 Std. vorher. Ohne Push-Server: Die App gleicht im Hintergrund regelmäßig mit dem Server ab und meldet auch fehlgeschlagene Erneuerungen.")
                }

                Section {
                    Label("„Alle Apps in ipa-source erneuern“", systemImage: "arrow.clockwise.circle")
                    Label("„Ablauf in ipa-source“", systemImage: "clock")
                    Label("„Quellen in ipa-source aktualisieren“", systemImage: "shippingbox")
                    Label("„IPA-Link an ipa-source senden“", systemImage: "link")
                } header: { Text("Kurzbefehle") } footer: {
                    Text("Tipp: In der Kurzbefehle-App eine Automation „Wenn ich nach Hause komme“ oder „Wenn ich mich mit dem WLAN verbinde“ mit „Alle Apps erneuern“ anlegen. Dann ist das iPhone meist entsperrt und im Heimnetz.")
                }

                Section {
                    Button("Abmelden", role: .destructive) { confirmLogout = true }
                } footer: {
                    Text("ipa-source App \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))")
                }
            }
            .navigationTitle("Mehr")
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
            .confirmationDialog("Abmelden?", isPresented: $confirmLogout, titleVisibility: .visible) {
                Button("Abmelden", role: .destructive) { model.signOut() }
            } message: {
                Text("Das API-Token bleibt auf dem Server bestehen und kann im Web-Admin gelöscht werden.")
            }
        }
    }

    private func refreshPermission() async {
        permission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}
