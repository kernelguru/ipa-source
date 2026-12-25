import SwiftUI

/// Apps auf den gekoppelten Apple TVs. Gelesen und geändert wird über den Server, nicht über das VPN.
@MainActor
final class TVStore: ObservableObject {
    static let shared = TVStore()

    @Published private(set) var lists: [Int: TVApps] = [:]
    @Published private(set) var loading = false
    @Published private(set) var removing: String?
    @Published var error: String?
    @Published var selected: Int?

    func current(_ model: AppModel) -> AppleDevice? {
        model.appleTVs.first { $0.pairing_id == selected } ?? model.appleTVs.first
    }

    /// Letzte Liste vom Server, mit der Bibliothek abgeglichen – geht auch bei ausgeschaltetem Apple TV.
    func load(_ id: Int, api: APIClient?) async {
        guard let api else { return }
        do { lists[id] = try await api.tvApps(id) } catch { show(error) }
    }

    func read(_ id: Int, api: APIClient?) async {
        guard let api, !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do { lists[id] = try await api.readTVApps(id) } catch { show(error) }
    }

    func uninstall(_ app: InstalledApp, from id: Int, model: AppModel) async {
        guard let api = model.api, removing == nil else { return }
        removing = app.bundle_id
        error = nil
        defer { removing = nil }
        do {
            lists[id] = try await api.uninstallTVApp(id, bundleID: app.bundle_id)
            await model.loadApple()
        } catch { show(error) }
    }

    func show(_ e: Error) {
        if (e as? URLError)?.code == .cancelled || e is CancellationError { return }
        if case APIError.server(404, "Not Found") = e { error = "Dafür braucht der Server Version 0.14 oder neuer."; return }
        error = e.localizedDescription
    }
}

struct TVSection: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = TVStore.shared
    @State private var job: JobHandle?
    @State private var install: Install?
    @State private var remove: InstalledApp?

    struct Install: Identifiable {
        let app: AppItem
        let build: Build
        var id: Int { build.id }
    }

    private var device: AppleDevice? { store.current(model) }
    private var list: TVApps? { device.flatMap { store.lists[$0.pairing_id] } }

    var body: some View {
        Group {
            if model.appleTVs.count > 1 {
                GlassCard {
                    Picker("Apple TV", selection: Binding(get: { device?.pairing_id }, set: { store.selected = $0 })) {
                        ForEach(model.appleTVs) { Text($0.title).tag(Int?.some($0.pairing_id)) }
                    }
                }
            }
            if let e = store.error {
                GlassCard(tint: .red) { Label(e, systemImage: "exclamationmark.triangle").font(.callout).textSelection(.enabled) }
            }
            if let device, list?.checked == nil {
                GlassEmpty(title: "Noch nicht geprüft", symbol: "appletv",
                           text: "Der Server liest die installierten Apps über das WLAN. Das Apple TV muss dafür eingeschaltet sein.") {
                    Button("Apps prüfen") { Task { await store.read(device.pairing_id, api: model.api) } }
                        .buttonStyle(.glassProminent).disabled(store.loading)
                }
            }
            if let list {
                if !list.updates.isEmpty {
                    GlassHeader("\(list.updates.count) \(list.updates.count == 1 ? "Update" : "Updates")", "arrow.down.app")
                    ForEach(list.updates) { row($0) }
                }
                if !list.current.isEmpty {
                    GlassHeader("Aktuell", "checkmark.circle")
                    ForEach(list.current) { row($0) }
                }
                if !list.others.isEmpty {
                    GlassHeader("Andere Apps", "app.dashed")
                    ForEach(list.others) { row($0) }
                }
                if let d = list.checked {
                    Text("\(device?.title ?? "Apple TV") geprüft \(d.formatted(.relative(presentation: .named))). Vorinstallierte Apps von Apple fehlen hier.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 8)
                }
            }
        }
        .task(id: device?.pairing_id) { await reload() }
        .sheet(item: $job, onDismiss: { Task { await reload(); await model.loadApple() } }) { JobSheet(handle: $0) }
        .sheet(item: $install, onDismiss: { Task { await reload() } }) {
            InstallSheet(app: $0.app, build: $0.build, tvPairing: device?.pairing_id)
        }
        .alert("\(remove?.name ?? "App") deinstallieren?", isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
               presenting: remove) { a in
            Button("Deinstallieren", role: .destructive) {
                guard let id = device?.pairing_id else { return }
                Task { await store.uninstall(a, from: id, model: model) }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: { _ in
            Text("Die App wird von „\(device?.title ?? "Apple TV")“ entfernt, ihre Daten werden dabei gelöscht.")
        }
    }

    private func reload() async {
        if let id = device?.pairing_id { await store.load(id, api: model.api) }
    }

    private func row(_ a: InstalledApp) -> some View {
        TVAppRow(item: a, app: model.apps.first { $0.id == a.app_id }, removing: store.removing == a.bundle_id,
                 busy: store.removing != nil || store.loading, update: { update(a) }, remove: { remove = a })
    }

    /// Von ipa-source installiert: gleiches Konto oder Zertifikat. Sonst erst fragen, womit signiert wird.
    private func update(_ a: InstalledApp) {
        guard let api = model.api, let id = device?.pairing_id else { return }
        store.error = nil
        if a.origin == nil {
            guard let app = model.apps.first(where: { $0.id == a.app_id }), let b = app.latest else { return }
            install = Install(app: app, build: b)
            return
        }
        Task {
            do { job = JobHandle(id: try await api.updateTVApp(id, bundleID: a.bundle_id), kind: .apple, title: a.name) }
            catch { store.show(error) }
        }
    }
}

struct TVAppRow: View {
    let item: InstalledApp
    let app: AppItem?
    let removing: Bool
    let busy: Bool
    let update: () -> Void
    let remove: () -> Void

    var body: some View {
        GlassCard {
            HStack(spacing: 14) {
                if app != nil { AppIconView(url: icon, size: 46, tv: true) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.body.weight(.semibold)).lineLimit(1)
                    Text(item.update ? "\(item.versionText) → \(item.latestText)" : item.versionText)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                if removing {
                    ProgressView()
                } else {
                    if item.update {
                        Button("Laden", action: update)
                            .buttonStyle(.glassProminent).buttonBorderShape(.capsule).disabled(busy)
                            .accessibilityLabel("\(item.name) aktualisieren")
                    }
                    Menu {
                        if let o = item.origin {
                            Section(o.method == "cert" ? "Zertifikat \(o.label ?? "")" : "Apple-ID \(o.label ?? "")") { removeButton }
                        } else { removeButton }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 32, height: 32).contentShape(.rect)
                    }
                    .disabled(busy)
                    .accessibilityLabel("Mehr zu \(item.name)")
                }
            }
        }
    }

    @EnvironmentObject private var model: AppModel
    private var icon: URL? { model.resolve(app?.icon) }

    private var removeButton: some View {
        Button("Deinstallieren …", systemImage: "trash", role: .destructive, action: remove)
    }
}
