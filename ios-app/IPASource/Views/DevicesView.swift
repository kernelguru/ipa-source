import SwiftUI
import UIKit

struct DevicesView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var runner = ActionRunner()
    @State private var job: JobHandle?
    @State private var showPairTV = false
    @State private var shareFile: URL?
    @State private var confirmDelete: Pairing?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { OnDeviceView() } label: { ThisDeviceRow() }
                } footer: {
                    Text("Koppeln, Pairing-Datei verteilen, signieren und installieren direkt auf diesem iPhone.")
                }
                if model.pairings.isEmpty && !model.loading {
                    Section {
                        Text("Noch keine Pairing-Dateien. iPhones koppelst du im Web-Admin per USB oder WLAN, ein Apple TV direkt hier.")
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(model.pairings) { p in
                    Section {
                        PairingRow(pairing: p)
                        Button { verify(p) } label: { Label("WLAN prüfen", systemImage: "wifi") }
                        Button { share(p) } label: { Label("Pairing-Datei teilen", systemImage: "square.and.arrow.up") }
                        Button(role: .destructive) { confirmDelete = p } label: { Label("Löschen", systemImage: "trash") }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Geräte")
            .refreshable { await model.loadPairings(); await model.loadApple() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showPairTV = true } label: { Label("Apple TV koppeln", systemImage: "appletv.badge.plus") }
                }
            }
            .sheet(isPresented: $showPairTV) { AppleTVPairSheet { job = $0 } }
            .sheet(item: $job) { h in
                JobSheet(handle: h) { _ in Task { await model.loadPairings(); await model.loadApple() } }
            }
            .sheet(item: Binding(get: { shareFile.map(UploadItem.init) }, set: { shareFile = $0?.url })) { item in
                ShareSheet(items: [item.url]).presentationDetents([.medium, .large])
            }
            .confirmationDialog("Pairing-Datei löschen?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                                titleVisibility: .visible, presenting: confirmDelete) { p in
                Button("Löschen", role: .destructive) {
                    runner.run("Lösche …") {
                        try await model.api?.deletePairing(p.id)
                        await model.loadPairings()
                        await model.loadApple()
                    }
                }
            } message: { p in Text("\(p.title) (\(p.kindTitle)). Installationen per WLAN gehen danach erst nach neuer Kopplung.") }
            .actionRunner(runner)
        }
    }

    private func verify(_ p: Pairing) {
        runner.run("Prüfe \(p.title) …") {
            guard let api = model.api else { throw APIError.notConfigured }
            let r = try await api.verify(p.id)
            await model.loadPairings()
            await model.loadApple()
            runner.message = "\(p.title) ist per WLAN erreichbar\(r.ip.map { " (\($0))" } ?? "")."
        }
    }

    private func share(_ p: Pairing) {
        runner.run("Lade Datei …") {
            guard let api = model.api else { throw APIError.notConfigured }
            let data = try await api.pairingFile(p.id)
            shareFile = try temporaryFile(named: p.filename ?? "\(p.udid).plist", data: data)
        }
    }
}

struct PairingRow: View {
    let pairing: Pairing

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: pairing.isTV ? "appletv.fill" : "iphone").foregroundStyle(.tint)
                Text(pairing.title).font(.headline)
                Spacer()
                Badge(text: pairing.kindTitle, color: pairing.kind == "rp" ? .purple : .blue)
            }
            Text(pairing.udid)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text([pairing.osTitle, pairing.model, pairing.ip.map { "WLAN \($0)" },
                  APIDate.parse(pairing.verified_at).map { "geprüft \($0.shortText)" }]
                .compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            if pairing.udid.hasPrefix("appletv-") {
                Label("Vorläufige Kennung – „WLAN prüfen“ holt die echte UDID.", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let e = pairing.last_error, !e.isEmpty {
                Text(e).font(.caption).foregroundStyle(.red).lineLimit(4)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button { UIPasteboard.general.string = pairing.udid } label: { Label("UDID kopieren", systemImage: "doc.on.doc") }
        }
    }
}

/// Apple TV koppeln: im Netz suchen, auswählen, PIN vom Fernseher eingeben.
struct AppleTVPairSheet: View {
    var onStart: (JobHandle) -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var services: [DiscoveredService] = []
    @State private var searching = false
    @State private var error: String?
    @State private var manualIP = ""
    @State private var manualPort = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Auf dem Apple TV: Einstellungen › Fernbedienungen und Geräte › Remote App und Geräte. Diese Seite offen lassen.",
                          systemImage: "appletv")
                        .font(.callout)
                }
                Section {
                    if searching { HStack { ProgressView(); Text("Suche im Netz …") } }
                    ForEach(services) { s in
                        Button { start(ip: s.bestIP ?? "", port: s.port ?? 0) } label: {
                            VStack(alignment: .leading) {
                                Text(s.name ?? s.host ?? "Apple TV").foregroundStyle(.primary)
                                Text("\(s.bestIP ?? "?"):\(s.port ?? 0)").font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !searching && services.isEmpty {
                        Text("Kein Apple TV im Kopplungsmodus gefunden.").foregroundStyle(.secondary)
                    }
                } header: { Text("Gefunden") }

                Section("Von Hand") {
                    TextField("IP-Adresse", text: $manualIP).keyboardType(.decimalPad)
                    TextField("Port", text: $manualPort).keyboardType(.numberPad)
                    Button("Koppeln") { start(ip: manualIP, port: Int(manualPort) ?? 0) }
                        .disabled(manualIP.isEmpty || Int(manualPort) == nil)
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle("Apple TV koppeln")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await search() } } label: { Image(systemName: "arrow.clockwise") }.disabled(searching)
                }
            }
            .task { await search() }
        }
    }

    private func search() async {
        guard let api = model.api else { return }
        searching = true
        error = nil
        defer { searching = false }
        do {
            services = try await api.discover(timeout: 5).filter { $0.type == "remotepairing-manual-pairing" }
        } catch { self.error = error.localizedDescription }
    }

    private func start(ip: String, port: Int) {
        guard let api = model.api, !ip.isEmpty, port > 0 else { return }
        Task {
            do {
                let id = try await api.startAppleTVPairing(ip: ip, port: port)
                dismiss()
                onStart(JobHandle(id: id, kind: .pairing, title: "Apple TV koppeln"))
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// UIActivityViewController für Dateien.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct ThisDeviceRow: View {
    @ObservedObject private var store = DeviceStore.shared
    @ObservedObject private var vpn = VPN.shared

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "iphone.gen3").font(.title2).foregroundStyle(.tint).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Dieses iPhone").font(.headline)
                Text(store.pairing == nil ? "Nicht gekoppelt" : "Gekoppelt · VPN \(vpn.statusText.lowercased())")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
