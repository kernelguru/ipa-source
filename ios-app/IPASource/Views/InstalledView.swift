import SwiftUI

/// Was auf diesem iPhone installiert ist, was Updates hat und welche Apple-ID-Apps wann ablaufen.
struct InstalledView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = InstalledStore.shared
    @ObservedObject private var device = DeviceStore.shared
    @ObservedObject private var od = OnDevice.shared
    @ObservedObject private var tv = TVStore.shared
    @State private var page = Page.start
    @State private var showOthers = false
    @State private var failed: [String] = []
    @State private var updating = false

    enum Page: String {
        case iphone, tv, appleID
        static var start: Page {
            #if DEBUG
            if let p = Demo.value("demoPage").flatMap(Page.init(rawValue:)) { return p }
            #endif
            return .iphone
        }
    }

    var body: some View {
        NavigationStack {
            GlassScreen {
                Picker("Ansicht", selection: $page) {
                    Text("iPhone").tag(Page.iphone)
                    if !model.appleTVs.isEmpty { Text("Apple TV").tag(Page.tv) }
                    Text("Apple-ID").tag(Page.appleID)
                }
                .pickerStyle(.segmented)
                .padding(.top, 4)
                switch page {
                case .iphone: iphone
                case .tv: TVSection()
                case .appleID: SideloadsSection()
                }
            }
            .navigationTitle("Installiert")
            .navigationDestination(for: AppItem.self) { AppDetailView(appID: $0.id, initial: $0) }
            .toolbar {
                if page == .iphone {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { check() } label: {
                            if store.loading { ProgressView() } else { Label("Prüfen", systemImage: "arrow.clockwise") }
                        }
                        .disabled(store.loading || device.pairing == nil || od.busy != nil)
                    }
                } else if page == .tv, let id = tv.current(model)?.pairing_id {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { Task { await tv.read(id, api: model.api) } } label: {
                            if tv.loading { ProgressView() } else { Label("Prüfen", systemImage: "arrow.clockwise") }
                        }
                        .disabled(tv.loading || tv.removing != nil)
                    }
                }
            }
            .refreshable {
                if page == .appleID { await model.loadApple() }
                else if page == .tv { if let id = tv.current(model)?.pairing_id { await tv.read(id, api: model.api) } }
                else if let api = model.api, device.pairing != nil { await store.refresh(api: api) }
            }
            .onChange(of: model.appleTVs.isEmpty) { if page == .tv, model.appleTVs.isEmpty, model.apple != nil { page = .iphone } }
            .alert("Nicht aktualisiert", isPresented: Binding(get: { !failed.isEmpty }, set: { if !$0 { failed = [] } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failed.joined(separator: "\n")) }
        }
    }

    private func check() {
        guard let api = model.api else { return }
        Task { await store.refresh(api: api) }
    }

    @ViewBuilder private var iphone: some View {
        if device.pairing == nil {
            GlassEmpty(title: "iPhone noch nicht gekoppelt", symbol: "link.badge.plus",
                       text: "Zum Lesen der installierten Apps braucht ipa-source einmal ein Pairing mit diesem iPhone.") {
                NavigationLink("Jetzt koppeln") { OnDeviceView() }.buttonStyle(.glassProminent)
            }
        } else if store.checked == nil {
            GlassEmpty(title: "Noch nicht geprüft", symbol: "arrow.down.app",
                       text: "ipa-source liest die installierten Apps über das eingebaute VPN und vergleicht sie mit deiner Bibliothek.") {
                Button("Apps prüfen") { check() }.buttonStyle(.glassProminent).disabled(store.loading)
            }
        }
        if let e = store.error {
            GlassCard(tint: .red) { Label(e, systemImage: "exclamationmark.triangle").font(.callout) }
        }
        if let busy = od.busy, updating {
            GlassCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) { ProgressView(); Text(busy).font(.callout) }
                    if let p = od.progress { ProgressView(value: p) }
                }
            }
        }
        if !store.updates.isEmpty {
            GlassHeader(title: "\(store.updates.count) \(store.updates.count == 1 ? "Update" : "Updates")", symbol: "arrow.down.app") {
                if quick.count > 1 { Button("Alle aktualisieren") { updateAll() }.disabled(od.busy != nil) }
            }
            ForEach(store.updates) { InstalledRow(item: $0) }
        }
        if !store.current.isEmpty {
            GlassHeader("Aktuell", "checkmark.circle")
            ForEach(store.current) { InstalledRow(item: $0) }
        }
        if !store.others.isEmpty {
            Button { withAnimation(.snappy) { showOthers.toggle() } } label: {
                GlassHeader(title: "\(store.others.count) andere Apps", symbol: "app.dashed") {
                    Image(systemName: showOthers ? "chevron.down" : "chevron.right")
                }
            }
            .buttonStyle(.plain)
            if showOthers {
                GlassCard {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(store.others) { a in
                            HStack {
                                Text(a.name).lineLimit(1)
                                Spacer()
                                Text(a.version).foregroundStyle(.secondary).monospacedDigit()
                            }
                            .font(.subheadline)
                        }
                    }
                }
            }
        }
        if let d = store.checked {
            Text("Geprüft \(d.formatted(.relative(presentation: .named))). Apps innerhalb von LiveContainer sieht iOS nicht, sie fehlen hier.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 8)
        }
    }

    /// Updates, die ohne Rückfrage gehen (ipa-source hat die App selbst direkt installiert).
    private var quick: [InstalledApp] { store.updates.filter { od.updateRequest(for: $0) != nil } }

    private func updateAll() {
        updating = true
        Task {
            failed = await od.update(quick, model: model)
            updating = false
        }
    }
}

/// Installierte App mit Version und „Aktualisieren“.
struct InstalledRow: View {
    let item: InstalledApp
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var od = OnDevice.shared
    @State private var installBuild: Build?
    @State private var running = false
    @State private var error: String?

    private var app: AppItem? { model.apps.first { $0.id == item.app_id } }

    var body: some View {
        GlassCard {
            HStack(spacing: 14) {
                NavigationLink(value: app) {
                    HStack(spacing: 14) {
                        AppIconView(url: model.resolve(app?.icon), size: 46)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.body.weight(.semibold)).lineLimit(1)
                            if item.update {
                                Text("\(item.versionText) → \(item.latestText)").font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            } else {
                                Text(item.versionText).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(app == nil)
                if item.update {
                    if running {
                        ProgressView(value: od.progress).progressViewStyle(.circular)
                    } else {
                        Button("Laden") { update() }
                            .buttonStyle(.glassProminent).buttonBorderShape(.capsule)
                            .disabled(app?.latest == nil || od.busy != nil)
                            .accessibilityLabel("\(item.name) aktualisieren")
                    }
                }
            }
        }
        .sheet(item: $installBuild) { b in if let app { InstallSheet(app: app, build: b) } }
        .alert("Nicht aktualisiert", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("Andere Einstellungen …") { installBuild = app?.latest }
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    /// Schon einmal direkt installiert: gleiche Einstellungen, ohne Rückfrage. Sonst erst fragen.
    private func update() {
        guard od.updateRequest(for: item) != nil else { installBuild = app?.latest; return }
        running = true
        Task {
            if await !od.update([item], model: model).isEmpty { error = od.lastError ?? "Unbekannter Fehler" }
            running = false
        }
    }
}
