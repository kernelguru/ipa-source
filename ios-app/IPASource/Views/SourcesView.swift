import SwiftUI
import UIKit

/// Quellen (GitHub, Gitea/Forgejo, Codeberg): anzeigen, hinzufügen, bearbeiten, aktualisieren.
struct SourcesView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var runner = ActionRunner()
    @State private var showAdd = false
    @State private var confirmDelete: Source?

    var body: some View {
        List {
            Group {
                if model.syncing {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            VStack(alignment: .leading) {
                                Text(model.worker?.running.map { "Aktualisiere \($0) …" } ?? "Aktualisierung wartet …")
                                if let q = model.worker?.queued, q > 0 {
                                    Text("\(q) weitere in der Warteschlange").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section {
                    Button { syncAll() } label: { Label("Alle Quellen aktualisieren", systemImage: "arrow.triangle.2.circlepath") }
                        .disabled(model.sources.isEmpty)
                } footer: {
                    if let last = APIDate.parse(model.worker?.last_full_sync) {
                        Text("Zuletzt komplett aktualisiert: \(last.shortText)")
                    }
                }
                Section("\(model.sources.count) Quellen") {
                    ForEach(model.sources) { s in
                        NavigationLink(value: s) { SourceRow(source: s, running: model.worker?.running == s.repo) }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { confirmDelete = s } label: { Label("Löschen", systemImage: "trash") }
                                Button { sync(s) } label: { Label("Aktualisieren", systemImage: "arrow.clockwise") }.tint(.accentColor)
                            }
                            .swipeActions(edge: .leading) {
                                Button { toggle(s) } label: {
                                    Label(s.enabled ? "Pausieren" : "Aktivieren", systemImage: s.enabled ? "pause" : "play")
                                }
                                .tint(s.enabled ? .orange : .green)
                            }
                    }
                }
            }
            .glassRows()
        }
        .glassForm()
        .navigationTitle("Quellen")
        .navigationDestination(for: Source.self) { SourceDetailView(sourceID: $0.id) }
        .overlay {
            if model.sources.isEmpty && !model.loading {
                ContentUnavailableView {
                    Label("Keine Quellen", systemImage: "shippingbox")
                } description: {
                    Text("Füge ein GitHub-, Gitea/Forgejo- oder Codeberg-Repo hinzu. ipa-source holt dann neue IPAs aus Releases und Actions-Artefakten.")
                } actions: {
                    Button("Quelle hinzufügen") { showAdd = true }.buttonStyle(.borderedProminent)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showAdd = true } label: { Image(systemName: "plus") }
            }
        }
        .refreshable {
            await model.loadSources()
            if let api = model.api { await model.loadInfo(api) }
        }
        .sheet(isPresented: $showAdd) { AddSourceSheet() }
        .confirmationDialog("Quelle löschen?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { s in
            Button("Nur Quelle löschen", role: .destructive) { delete(s, builds: false) }
            Button("Quelle und \(s.build_count ?? 0) Builds löschen", role: .destructive) { delete(s, builds: true) }
        } message: { s in Text(s.repo) }
        .actionRunner(runner)
        .task { await model.loadSources() }
    }

    private func sync(_ s: Source) {
        runner.run("Starte …") {
            try await model.api?.syncSource(s.id)
            model.watchSync()
        }
    }

    private func syncAll() {
        runner.run("Starte …") {
            try await model.api?.syncAll()
            model.watchSync()
        }
    }

    private func toggle(_ s: Source) {
        runner.run("Speichere …") {
            _ = try await model.api?.updateSource(s.id, ["enabled": !s.enabled])
            await model.loadSources()
        }
    }

    private func delete(_ s: Source, builds: Bool) {
        runner.run("Lösche …") {
            try await model.api?.deleteSource(s.id, deleteBuilds: builds)
            await model.loadSources()
            await model.loadApps()
        }
    }
}

struct SourceRow: View {
    let source: Source
    var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: source.isGitHub ? "chevron.left.forwardslash.chevron.right" : "cup.and.saucer")
                    .font(.caption).foregroundStyle(.tint)
                Text(source.title).font(.body.weight(.medium)).lineLimit(1)
                if !source.enabled { Badge(text: "pausiert", color: .orange) }
                Spacer()
                if running { ProgressView().controlSize(.small) }
            }
            if source.title != source.repo {
                Text(source.repo).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if let e = source.last_error, !e.isEmpty {
                Text(e).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        var parts: [String] = [source.provider ?? source.kind]
        var what: [String] = []
        if source.use_releases { what.append("Releases") }
        if source.use_artifacts { what.append("Artefakte") }
        if !what.isEmpty { parts.append(what.joined(separator: " + ")) }
        parts.append("\(source.build_count ?? 0) Builds")
        if let d = APIDate.parse(source.last_sync_at) { parts.append(d.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Bearbeiten

/// Einstellungen einer Quelle (für Neu und Bearbeiten).
struct SourceSettings {
    var label = ""
    var useReleases = true
    var includePrereleases = false
    var assetPattern = "*.ipa"
    var useArtifacts = false
    var artifactName = "*"
    var artifactBranch = ""
    var keepReleases = 5
    var keepArtifacts = 3
    var enabled = true

    init() {}
    init(_ s: Source) {
        label = s.label ?? ""
        useReleases = s.use_releases
        includePrereleases = s.include_prereleases
        assetPattern = s.asset_pattern ?? "*.ipa"
        useArtifacts = s.use_artifacts
        artifactName = s.artifact_name ?? "*"
        artifactBranch = s.artifact_branch ?? ""
        keepReleases = s.keep_releases ?? 5
        keepArtifacts = s.keep_artifacts ?? 3
        enabled = s.enabled
    }

    var json: [String: Any] {
        ["label": label, "use_releases": useReleases, "include_prereleases": includePrereleases,
         "asset_pattern": assetPattern, "use_artifacts": useArtifacts, "artifact_name": artifactName,
         "artifact_branch": artifactBranch, "keep_releases": keepReleases, "keep_artifacts": keepArtifacts,
         "enabled": enabled]
    }
}

struct SourceSettingsForm: View {
    @Binding var settings: SourceSettings
    var github: Bool
    var artifactSuggestions: [String] = []

    var body: some View {
        Section {
            TextField("Anzeigename (optional)", text: $settings.label)
            Toggle("Aktiv", isOn: $settings.enabled)
        }
        Section {
            Toggle("Releases", isOn: $settings.useReleases)
            if settings.useReleases {
                Toggle("Vorabversionen", isOn: $settings.includePrereleases)
                LabeledContent("Dateimuster") {
                    TextField("*.ipa", text: $settings.assetPattern)
                        .multilineTextAlignment(.trailing).font(.body.monospaced())
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Stepper("Behalten: \(settings.keepReleases)", value: $settings.keepReleases, in: 1...50)
            }
        } header: { Text("Releases") }

        if github {
            Section {
                Toggle("Actions-Artefakte", isOn: $settings.useArtifacts)
                if settings.useArtifacts {
                    LabeledContent("Artefakt-Name") {
                        TextField("*", text: $settings.artifactName)
                            .multilineTextAlignment(.trailing).font(.body.monospaced())
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    if !artifactSuggestions.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(artifactSuggestions, id: \.self) { n in
                                    Button(n) { settings.artifactName = n }
                                        .buttonStyle(.bordered).controlSize(.small)
                                }
                            }
                        }
                    }
                    LabeledContent("Branch") {
                        TextField("alle", text: $settings.artifactBranch)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    Stepper("Behalten: \(settings.keepArtifacts)", value: $settings.keepArtifacts, in: 1...50)
                }
            } header: { Text("GitHub Actions") } footer: {
                Text("Artefakte von GitHub Actions brauchen ein verbundenes GitHub-Konto auf dem Server.")
            }
        }
    }
}

struct SourceDetailView: View {
    let sourceID: Int
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var runner = ActionRunner()
    @State private var settings = SourceSettings()
    @State private var loaded = false
    @State private var confirmDelete = false

    private var source: Source? { model.sources.first { $0.id == sourceID } }

    var body: some View {
        Form {
            Group {
                if let s = source {
                    Section {
                        LabeledContent("Repo", value: s.repo)
                        LabeledContent("Anbieter", value: s.provider ?? s.kind)
                        LabeledContent("Builds", value: "\(s.build_count ?? 0)")
                        if let d = APIDate.parse(s.last_sync_at) { LabeledContent("Zuletzt geprüft", value: d.shortText) }
                        if let st = s.last_status, !st.isEmpty { LabeledContent("Status", value: st) }
                        if let e = s.last_error, !e.isEmpty { Text(e).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                        if let w = s.web_url, let url = URL(string: w) {
                            Link(destination: url) { Label("Repo öffnen", systemImage: "safari") }
                        }
                    }
                    Section {
                        Button {
                            runner.run("Starte …") {
                                try await model.api?.syncSource(s.id)
                                model.watchSync()
                            }
                        } label: {
                            HStack {
                                Label("Jetzt aktualisieren", systemImage: "arrow.clockwise")
                                Spacer()
                                if model.worker?.running == s.repo { ProgressView() }
                            }
                        }
                    }
                    SourceSettingsForm(settings: $settings, github: s.isGitHub)
                    Section {
                        Button("Quelle löschen", role: .destructive) { confirmDelete = true }
                    }
                } else {
                    ProgressView()
                }
            }
            .glassRows()
        }
        .glassForm()
        .navigationTitle(source?.title ?? "Quelle")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Sichern") {
                    runner.run("Speichere …", success: "Gespeichert.") {
                        _ = try await model.api?.updateSource(sourceID, settings.json)
                        await model.loadSources()
                    }
                }
                .disabled(source == nil)
            }
        }
        .onAppear {
            if !loaded, let s = source { settings = SourceSettings(s); loaded = true }
        }
        .onChange(of: source) { _, s in
            if !loaded, let s { settings = SourceSettings(s); loaded = true }
        }
        .confirmationDialog("Quelle löschen?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Nur Quelle löschen", role: .destructive) { delete(false) }
            Button("Quelle und Builds löschen", role: .destructive) { delete(true) }
        }
        .actionRunner(runner)
    }

    private func delete(_ builds: Bool) {
        runner.run("Lösche …") {
            try await model.api?.deleteSource(sourceID, deleteBuilds: builds)
            await model.loadSources()
            await model.loadApps()
            dismiss()
        }
    }
}

// MARK: - Hinzufügen

struct AddSourceSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum Mode: String { case github, manual }
    @State private var mode: Mode = .github
    @State private var gh: GitHubStatus?
    @State private var repos: [GitHubRepo] = []
    @State private var loadingRepos = false
    @State private var search = ""
    @State private var picked: String?
    @State private var manual = ""
    @State private var token = ""
    @State private var scan: RepoScan?
    @State private var scanning = false
    @State private var settings = SourceSettings()
    @State private var busy = false
    @State private var error: String?

    private var repoName: String { mode == .github ? (picked ?? "") : manual.trimmingCharacters(in: .whitespaces) }
    private var isGitHubRepo: Bool {
        mode == .github || !(manual.contains("://") && !manual.contains("github.com"))
    }
    private var filtered: [GitHubRepo] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return repos.filter { !($0.archived ?? false) && (q.isEmpty || $0.full_name.localizedCaseInsensitiveContains(q)) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        Picker("Art", selection: $mode) {
                            Text("Aus GitHub").tag(Mode.github)
                            Text("Adresse").tag(Mode.manual)
                        }
                        .pickerStyle(.segmented)
                    }

                    if mode == .github {
                        githubSection
                    } else {
                        Section {
                            TextField("owner/repo oder https://codeberg.org/…", text: $manual)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            SecureField("Token (optional, für private Repos)", text: $token)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        } header: { Text("Repo") } footer: {
                            Text("GitHub als „owner/repo“, Gitea, Forgejo oder Codeberg als vollständige Adresse.")
                        }
                    }

                    if !repoName.isEmpty {
                        if let scan {
                            Section("Gefunden in \(scan.repo ?? repoName)") {
                                LabeledContent("Releases mit IPA", value: "\(scan.releases_with_ipa ?? 0)")
                                if let r = scan.latest_release { LabeledContent("Neuestes Release", value: r) }
                                if let a = scan.artifact_names, !a.isEmpty {
                                    LabeledContent("Artefakte", value: a.map(\.name).joined(separator: ", ")).lineLimit(2)
                                }
                                if let e = scan.error, !e.isEmpty { Text(e).font(.caption).foregroundStyle(.orange) }
                            }
                        } else if scanning {
                            Section { HStack { ProgressView(); Text("Prüfe Repo …") } }
                        }
                        SourceSettingsForm(settings: $settings, github: isGitHubRepo,
                                           artifactSuggestions: Array(Set(scan?.artifact_names?.filter { $0.ipa_like ?? true }
                                               .map { $0.pattern ?? $0.name } ?? [])).sorted())
                    }

                    if let error { Section { Text(error).foregroundStyle(.red) } }
                }
                .glassRows()
            }
            .glassForm()
            .navigationTitle("Quelle hinzufügen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() } else {
                        Button("Hinzufügen") { Task { await add() } }.disabled(repoName.isEmpty || (!settings.useReleases && !settings.useArtifacts))
                    }
                }
            }
            .task { await loadGitHub() }
        }
    }

    @ViewBuilder private var githubSection: some View {
        if let gh, !gh.connected {
            Section {
                Label(gh.error ?? "Der Server ist nicht mit GitHub verbunden. Verbinde GitHub im Web-Admin oder gib die Adresse von Hand ein.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                Button("Adresse eingeben") { mode = .manual }
            }
        } else if let picked {
            Section("Repo") {
                HStack {
                    Text(picked).font(.body.monospaced())
                    Spacer()
                    Button("Ändern") { self.picked = nil; scan = nil }
                }
            }
        } else {
            Section {
                TextField("Suchen", text: $search).textInputAutocapitalization(.never).autocorrectionDisabled()
                if loadingRepos { HStack { ProgressView(); Text("Lade Repos …") } }
                ForEach(filtered.prefix(80)) { r in
                    Button { choose(r.full_name) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(r.full_name).foregroundStyle(.primary)
                                    if r.private == true { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) }
                                }
                                if let d = r.description, !d.isEmpty {
                                    Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer()
                            if r.source_id != nil { Badge(text: "schon da", color: .green) }
                        }
                    }
                    .disabled(r.source_id != nil)
                }
            } header: {
                Text(gh?.user.map { "Repos von \($0)" } ?? "Repos")
            }
        }
    }

    private func loadGitHub() async {
        guard let api = model.api, gh == nil else { return }
        loadingRepos = true
        defer { loadingRepos = false }
        do {
            let st = try await api.githubStatus()
            gh = st
            if !st.connected { return }
            repos = try await api.githubRepos().sorted { ($0.pushed_at ?? "") > ($1.pushed_at ?? "") }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func choose(_ name: String) {
        picked = name
        scan = nil
        guard let api = model.api else { return }
        scanning = true
        Task {
            defer { scanning = false }
            guard let r = try? await api.scanRepo(name), picked == name else { return }
            scan = r
            // Vorschlag: was es im Repo gibt
            settings.useReleases = (r.releases_with_ipa ?? 0) > 0 || (r.artifact_names ?? []).isEmpty
            let ipaLike = (r.artifact_names ?? []).filter {
                $0.ipa_like ?? ($0.name.localizedCaseInsensitiveContains("ipa") || $0.name.localizedCaseInsensitiveContains("ios"))
            }
            settings.useArtifacts = !ipaLike.isEmpty
            // Muster statt exaktem Namen – Version und Build-Nummer ändern sich bei jedem Lauf
            let patterns = Array(Set(ipaLike.map { $0.pattern ?? $0.name }))
            if patterns.count == 1 { settings.artifactName = patterns[0] }
        }
    }

    private func add() async {
        guard let api = model.api else { return }
        busy = true
        error = nil
        defer { busy = false }
        var body = settings.json
        body["repo"] = repoName
        if mode == .manual && !token.isEmpty { body["token"] = token }
        if !isGitHubRepo { body["use_artifacts"] = false }
        do {
            _ = try await api.addSource(body)
            await model.loadSources()
            model.watchSync()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
