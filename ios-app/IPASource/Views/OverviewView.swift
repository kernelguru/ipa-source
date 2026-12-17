import SwiftUI
import UIKit

struct OverviewView: View {
    @Binding var tab: RootView.Tab
    @EnvironmentObject private var model: AppModel
    @StateObject private var runner = ActionRunner()
    @State private var job: JobHandle?

    private var expiring: [Sideload] {
        model.sideloads.sorted { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let err = model.lastError {
                    Section { Label(err, systemImage: "wifi.exclamationmark").foregroundStyle(.orange).font(.callout) }
                }

                Section { hero }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)

                Section {
                    if expiring.isEmpty {
                        Text("Noch keine Apps mit Apple-ID installiert.").foregroundStyle(.secondary)
                    }
                    ForEach(expiring.prefix(6)) { s in
                        SideloadRow(sideload: s, compact: true)
                    }
                    if !model.sideloads.filter({ $0.via != "safari" }).isEmpty {
                        Button {
                            refreshAll()
                        } label: {
                            Label("Alle Apps erneuern", systemImage: "arrow.clockwise.circle.fill")
                        }
                    }
                } header: {
                    HStack {
                        Text("Gültigkeit")
                        Spacer()
                        if model.sideloads.count > 6 { Button("Alle") { tab = .appleid }.font(.caption) }
                    }
                }

                Section("Schnellzugriff") {
                    Button { tab = .library } label: { Label("App installieren", systemImage: "arrow.down.app") }
                    Button { tab = .appleid } label: { Label("SideStore / LiveContainer", systemImage: "person.badge.key") }
                    Button { tab = .devices } label: { Label("Geräte & Pairing-Dateien", systemImage: "link.badge.plus") }
                }

                if !model.appleTVs.isEmpty || !model.iPhones.isEmpty {
                    Section("Geräte") {
                        ForEach(model.devices) { d in
                            HStack {
                                Image(systemName: d.isTV ? "appletv.fill" : "iphone").frame(width: 24).foregroundStyle(.tint)
                                VStack(alignment: .leading) {
                                    Text(d.title)
                                    if let os = d.ios, !os.isEmpty {
                                        Text((d.isTV ? "tvOS " : "iOS ") + os).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                let n = model.sideloads.filter { $0.udid == d.udid }.count
                                if n > 0 { Badge(text: "\(n) \(n == 1 ? "App" : "Apps")") }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Übersicht")
            .refreshable { await model.reload() }
            .overlay { if model.loading && model.apple == nil { ProgressView() } }
            .sheet(item: $job) { h in
                JobSheet(handle: h) { _ in Task { await model.loadApple() } }
            }
            .actionRunner(runner)
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.credentials.flatMap { URL(string: $0.server)?.host } ?? "ipa-source")
                        .font(.headline)
                    Text(model.serverVersion.map { "ipa-source \($0)" } ?? "verbinde …")
                        .font(.caption).foregroundStyle(.white.opacity(0.8))
                }
                Spacer()
                Image(systemName: model.lastError == nil ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.title2)
            }
            if let next = model.nextExpiry, let exp = next.expiry {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Läuft als Nächstes ab").font(.caption).foregroundStyle(.white.opacity(0.8))
                    HStack(alignment: .firstTextBaseline) {
                        Text(next.title).font(.title3.bold()).lineLimit(1)
                        Spacer()
                        Text(ExpiryLabel.text(exp.timeIntervalSinceNow)).font(.title3.bold().monospacedDigit())
                    }
                }
            }
            HStack(spacing: 0) {
                stat("\(model.counts?.apps ?? model.apps.count)", "Apps")
                stat("\(model.counts?.builds ?? 0)", "Builds")
                stat("\(model.sideloads.count)", "Apple-ID")
                stat("\(model.devices.count)", "Geräte")
            }
        }
        .foregroundStyle(.white)
        .padding(18)
        .background(
            LinearGradient(colors: [Color.accentColor, Color(red: 0.61, green: 0.42, blue: 0.94)],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title3.bold().monospacedDigit())
            Text(label).font(.caption2).foregroundStyle(.white.opacity(0.8))
        }
        .frame(maxWidth: .infinity)
    }

    private func refreshAll() {
        runner.run("Starte Erneuerung …") {
            guard let api = model.api else { throw APIError.notConfigured }
            let id = try await api.refreshAll()
            job = JobHandle(id: id, kind: .apple, title: "Alle erneuern")
        }
    }
}
