import SwiftUI

struct OverviewView: View {
    @Binding var tab: RootView.Tab
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var installed = InstalledStore.shared
    @ObservedObject private var store = DeviceStore.shared
    @StateObject private var runner = ActionRunner()
    @State private var job: JobHandle?

    private var expiring: [Sideload] {
        model.sideloads.sorted { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }
    }
    private var brokenSources: [Source] { model.sources.filter { $0.enabled && $0.last_error?.isEmpty == false } }
    private var failedRenewals: [Sideload] { model.sideloads.filter { $0.last_error?.isEmpty == false } }
    private var hasProblems: Bool { model.lastError != nil || !brokenSources.isEmpty || !failedRenewals.isEmpty }

    var body: some View {
        NavigationStack {
            GlassScreen {
                tiles
                if !installed.updates.isEmpty { updates }
                if hasProblems { problems }
                if !expiring.isEmpty { expiry }
                GlassHeader("Zuletzt hinzugefügt", "clock")
                recent
            }
            .navigationTitle("Übersicht")
            .navigationSubtitle(subtitle)
            .refreshable { await model.reload() }
            .overlay { if model.loading && model.apps.isEmpty { ProgressView() } }
            .navigationDestination(for: AppItem.self) { AppDetailView(appID: $0.id, initial: $0) }
            .sheet(item: $job) { h in JobSheet(handle: h) { _ in Task { await model.loadApple() } } }
            .actionRunner(runner)
        }
    }

    private var subtitle: String {
        [model.credentials.flatMap { URL(string: $0.server)?.host }, model.serverVersion.map { "Server \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var tiles: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
            Button { tab = .library } label: {
                StatTile(title: "Bibliothek", symbol: "square.stack.3d.up", value: "\(model.counts?.apps ?? model.apps.count)",
                         caption: "\(model.counts?.builds ?? 0) Builds", color: .blue)
            }
            Button { tab = .installed } label: {
                StatTile(title: "Updates", symbol: "arrow.down.app", value: installed.checked == nil ? "–" : "\(installed.updates.count)",
                         caption: installed.checked == nil ? "noch nicht geprüft" : "für \(installed.apps.filter { $0.app_id != nil }.count) Apps",
                         color: installed.updates.isEmpty ? .green : .orange)
            }
            Button { tab = .installed } label: {
                StatTile(title: "Ablauf", symbol: "hourglass", value: expiryValue, caption: model.nextExpiry?.title ?? "keine Apple-ID-Apps",
                         color: expiryColor)
            }
            Button { tab = .devices } label: {
                StatTile(title: "Geräte", symbol: "iphone.and.arrow.forward", value: "\(model.devices.count)",
                         caption: store.pairing == nil ? "iPhone nicht gekoppelt" : "iPhone gekoppelt", color: .purple)
            }
        }
        .buttonStyle(.plain)
    }

    private var expiryValue: String {
        guard let e = model.nextExpiry?.expiry else { return "–" }
        let h = Int(e.timeIntervalSinceNow / 3600)
        return h < 0 ? "abgelaufen" : h < 48 ? "\(h) Std." : "\(h / 24) Tage"
    }
    private var expiryColor: Color {
        guard let e = model.nextExpiry?.expiry else { return .teal }
        return e.timeIntervalSinceNow < 24 * 3600 ? .red : e.timeIntervalSinceNow < 72 * 3600 ? .orange : .teal
    }

    @ViewBuilder private var updates: some View {
        GlassHeader(title: "Updates", symbol: "arrow.down.app") {
            Button("Alle zeigen") { tab = .installed }
        }
        ForEach(installed.updates.prefix(3)) { a in InstalledRow(item: a) }
    }

    @ViewBuilder private var problems: some View {
        GlassHeader("Probleme", "exclamationmark.triangle")
        if let e = model.lastError {
            GlassCard { GlassRow(symbol: "wifi.exclamationmark", title: "Server", subtitle: e, color: .orange, chevron: false) }
        }
        ForEach(brokenSources, id: \.rowID) { s in
            NavigationLink { SourceDetailView(sourceID: s.id) } label: {
                GlassCard { GlassRow(symbol: "shippingbox", title: s.title, subtitle: s.last_error, color: .red) }
            }
            .buttonStyle(.plain)
        }
        ForEach(failedRenewals, id: \.rowID) { s in
            Button { tab = .installed } label: {
                GlassCard { GlassRow(symbol: "arrow.clockwise", title: "\(s.title) nicht erneuert", subtitle: s.last_error, color: .red) }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var expiry: some View {
        GlassHeader(title: "Läuft bald ab", symbol: "hourglass") {
            if model.sideloads.contains(where: { $0.via != "safari" }) { Button("Alle erneuern") { refreshAll() } }
        }
        GlassCard {
            VStack(spacing: 14) {
                ForEach(expiring.prefix(4), id: \.rowID) { SideloadRow(sideload: $0, compact: true) }
            }
        }
    }

    @ViewBuilder private var recent: some View {
        let items = model.apps.filter { $0.latest != nil }.sorted { ($0.latest?.date ?? "") > ($1.latest?.date ?? "") }.prefix(5)
        if items.isEmpty {
            GlassEmpty(title: "Bibliothek ist leer", symbol: "square.stack.3d.up", text: "Füge eine Quelle hinzu oder lade eine IPA hoch.") {
                Button("Zur Bibliothek") { tab = .library }.buttonStyle(.glassProminent)
            }
        }
        ForEach(items, id: \.rowID) { app in
            NavigationLink(value: app) { AppRow(app: app, showDate: true) }.buttonStyle(.plain)
        }
    }

    private func refreshAll() {
        runner.run("Starte Erneuerung …") {
            guard let api = model.api else { throw APIError.notConfigured }
            job = JobHandle(id: try await api.refreshAll(), kind: .apple, title: "Alle erneuern")
        }
    }
}
