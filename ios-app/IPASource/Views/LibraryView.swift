import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var runner = ActionRunner()
    @State private var search = ""
    @State private var platform = "all"
    @State private var importing = false
    @State private var askLink = false
    @State private var link = ""

    private var filtered: [AppItem] {
        model.apps.filter { a in
            if platform == "ios" && a.isTV { return false }
            if platform == "tvos" && !a.isTV { return false }
            let q = search.trimmingCharacters(in: .whitespaces)
            return q.isEmpty || a.name.localizedCaseInsensitiveContains(q) || a.bundle_id.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(filtered) { app in
                        NavigationLink(value: app) { AppRow(app: app) }
                    }
                } header: {
                    if !model.apps.isEmpty { Text("\(filtered.count) Apps") }
                }
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .top, spacing: 0) {
                Picker("Plattform", selection: $platform) {
                    Text("Alle").tag("all")
                    Text("iPhone").tag("ios")
                    Text("Apple TV").tag("tvos")
                }
                .pickerStyle(.segmented)
                .padding(.horizontal).padding(.vertical, 8)
                .background(.bar)
            }
            .overlay {
                if model.apps.isEmpty {
                    if model.loading { ProgressView("Lade Bibliothek …") }
                    else {
                        ContentUnavailableView {
                            Label("Keine Apps", systemImage: "square.stack.3d.up.slash")
                        } description: {
                            Text("Lade eine IPA hoch oder verbinde im Web-Admin GitHub-Quellen.")
                        } actions: {
                            Button("IPA hochladen") { importing = true }.buttonStyle(.borderedProminent)
                        }
                    }
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .navigationTitle("Bibliothek")
            .navigationDestination(for: AppItem.self) { AppDetailView(appID: $0.id, initial: $0) }
            .searchable(text: $search, prompt: "App oder Bundle-ID")
            .refreshable { await model.loadApps() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { importing = true } label: { Label("IPA hochladen", systemImage: "square.and.arrow.up") }
                        Button { askLink = true } label: { Label("Von Link laden", systemImage: "link") }
                        Button {
                            runner.run("Synchronisiere …", success: "Quellen werden im Hintergrund abgeglichen.") {
                                try await model.api?.syncAll()
                            }
                        } label: { Label("Quellen synchronisieren", systemImage: "arrow.triangle.2.circlepath") }
                    } label: { Image(systemName: "plus.circle") }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.ipa, .data]) { result in
                if case .success(let url) = result { model.handleOpen(url) }
            }
            .alert("Von Link laden", isPresented: $askLink) {
                TextField("https://…/App.ipa", text: $link).keyboardType(.URL).textInputAutocapitalization(.never)
                Button("Laden") {
                    let u = link
                    link = ""
                    runner.run("Übergebe Link …", success: "Der Server lädt die IPA. Sie erscheint gleich in der Bibliothek.") {
                        _ = try await model.api?.queueDownload(url: u)
                    }
                }
                Button("Abbrechen", role: .cancel) { link = "" }
            } message: {
                Text("Direktlink zu einer IPA, GitHub-Release oder Actions-Artefakt.")
            }
            .actionRunner(runner)
        }
    }
}

extension UTType {
    static let ipa = UTType(importedAs: "com.apple.itunes.ipa", conformingTo: .data)
}

struct AppRow: View {
    let app: AppItem
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            AppIconView(url: model.resolve(app.icon), size: 46, tv: app.isTV)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(app.name).font(.body.weight(.medium)).lineLimit(1)
                    if app.isTV { Badge(text: "tvOS", color: .purple) }
                }
                Text(app.latest.map { $0.versionText } ?? app.bundle_id)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let s = app.subtitle, !s.isEmpty {
                    Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct AppDetailView: View {
    let appID: Int
    let initial: AppItem
    @EnvironmentObject private var model: AppModel
    @State private var app: AppItem?
    @State private var installBuild: Build?
    @State private var error: String?

    private var current: AppItem { app ?? initial }

    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    AppIconView(url: model.resolve(current.icon), size: 76, tv: current.isTV)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(current.name).font(.title2.bold())
                        Text(current.bundle_id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        if let d = current.developer, !d.isEmpty { Text(d).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .padding(.vertical, 6)
                if let latest = current.latest ?? current.builds?.first {
                    Button {
                        installBuild = latest
                    } label: {
                        Label(current.isTV ? "Aufs Apple TV installieren" : "Installieren", systemImage: current.isTV ? "appletv" : "arrow.down.circle.fill")
                            .font(.headline).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }

            if let desc = current.description ?? current.subtitle, !desc.isEmpty {
                Section("Beschreibung") { Text(desc).font(.callout) }
            }

            Section("Builds") {
                if let builds = current.builds {
                    ForEach(builds) { b in
                        Button { installBuild = b } label: { BuildRow(build: b) }
                            .foregroundStyle(.primary)
                    }
                } else {
                    ProgressView()
                }
            }
            if let error { Section { Text(error).foregroundStyle(.red) } }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $installBuild) { b in InstallSheet(app: current, build: b) }
    }

    private func load() async {
        do { app = try await model.api?.app(appID) } catch { self.error = error.localizedDescription }
    }
}

struct BuildRow: View {
    let build: Build
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(build.versionText).font(.body.monospacedDigit())
                Text([APIDate.parse(build.date)?.shortText, build.size.map { $0.byteString }, build.repo ?? build.origin]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let n = build.notes, !n.isEmpty {
                    Text(n).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            Image(systemName: "arrow.down.circle").foregroundStyle(.tint)
        }
    }
}
