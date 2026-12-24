import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// Signier-Optionen einer App – oder, ohne App, die Standardwerte.
struct SignOptionsView: View {
    @Binding var options: SignOptions
    @Binding var bundleID: String
    @Binding var icon: Data?
    var app: AppItem?
    var build: Build?
    var single = false
    var appleID = false
    var allowIcon = false

    @EnvironmentObject private var model: AppModel
    @State private var photo: PhotosPickerItem?
    @State private var contents: BuildContents?
    @State private var message: String?

    private var info: SignOptionsInfo? { model.signInfo }
    private var perApp: Bool { app != nil || single }

    private var groups: [(String, [SignOptionInfo])] {
        var out: [(String, [SignOptionInfo])] = []
        for o in info?.options ?? [] where (perApp || o.per_app != true) && (!appleID || o.apple_id == true) && o.group != "App" {
            if let i = out.firstIndex(where: { $0.0 == o.group }) { out[i].1.append(o) } else { out.append((o.group, [o])) }
        }
        return out
    }

    var body: some View {
        Form {
            Group {
                if appleID {
                    Section { Text("Mit einer Apple-ID gehen nur die einfachen Schalter. Name, Bundle-ID und Tweaks brauchen ein eigenes Zertifikat.").font(.footnote) }
                }
                if perApp && !appleID { appSection }
                ForEach(groups, id: \.0) { g in
                    Section(g.0) {
                        if g.0 == "Tweaks" && perApp { tweaks }
                        ForEach(g.1) { OptionField(info: $0, options: $options) }
                    }
                }
                if perApp && !appleID, let c = contents, !(c.dylibs.isEmpty && c.files.isEmpty) { removal(c) }
                if perApp {
                    Section {
                        Button("Als Standard für alle Apps speichern") { saveDefaults() }
                        Button("Auf Standard zurücksetzen") { options = info?.defaults ?? SignOptions(); bundleID = ""; icon = nil }
                    } footer: { Text("Name, Version, Tweaks und Entferntes gelten immer nur für diese App.") }
                }
            }
            .glassRows()
        }
        .glassForm()
        .navigationTitle(perApp ? "Optionen" : "Standard-Optionen")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let b = build, contents == nil, !appleID { contents = try? await model.api?.contents(build: b.id) }
        }
        .onChange(of: photo) { _, p in
            Task { if let d = try? await p?.loadTransferable(type: Data.self) { icon = Self.square(d) } }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("OK", role: .cancel) {} }
    }

    private var appSection: some View {
        Section {
            if allowIcon {
                PhotosPicker(selection: $photo, matching: .images) {
                    LabeledContent("Icon") {
                        if let icon, let img = UIImage(data: icon) {
                            Image(uiImage: img).resizable().frame(width: 34, height: 34).clipShape(.rect(cornerRadius: 8))
                        } else { Text("Unverändert") }
                    }
                }
                if icon != nil { Button("Eigenes Icon verwerfen", role: .destructive) { icon = nil; photo = nil } }
            }
            field("Name", app?.name ?? "", $options.textBinding("app_name"))
            field("Version", build?.version ?? "", $options.textBinding("app_version"))
            field("Bundle-ID", app?.bundle_id ?? "", $bundleID)
        } header: { Text("App") } footer: {
            Text("Leer lassen für unverändert. Eine andere Bundle-ID installiert die App zusätzlich, statt sie zu ersetzen.")
        }
    }

    private func field(_ title: String, _ prompt: String, _ text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt))
                .multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled()
        }
    }

    @ViewBuilder private var tweaks: some View {
        ForEach(info?.tweaks ?? []) { t in
            Toggle(isOn: Binding(get: { options.ids("tweaks").contains(t.id) }, set: { on in
                options.set("tweaks", (options.ids("tweaks").filter { $0 != t.id } + (on ? [t.id] : [])).sorted())
            })) {
                VStack(alignment: .leading) {
                    Text(t.name)
                    Text(t.filename).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        NavigationLink { TweaksView() } label: { Label("Tweaks verwalten", systemImage: "puzzlepiece.extension") }
    }

    private func removal(_ c: BuildContents) -> some View {
        Section {
            ForEach(c.dylibs.filter { !$0.contains(".framework/") }, id: \.self) { removeToggle($0, "remove_dylibs") }
            ForEach(c.files, id: \.self) { removeToggle($0, "remove_files") }
        } header: { Text("Aus der App entfernen") } footer: {
            Text("Nur entfernen, was die App nicht braucht. Fehlt ein benötigtes Framework, startet sie nicht.")
        }
    }

    private func removeToggle(_ item: String, _ key: String) -> some View {
        Toggle(isOn: Binding(get: { options.list(key).contains(item) }, set: { on in
            options.set(key, (options.list(key).filter { $0 != item } + (on ? [item] : [])).sorted())
        })) { Text(item.split(separator: "/").last.map(String.init) ?? item).lineLimit(1).truncationMode(.middle) }
        .tint(.red)
    }

    private func saveDefaults() {
        Task {
            do {
                model.signInfo = try await model.api?.setDefaults(options)
                message = "Als Standard gespeichert."
            } catch { message = error.localizedDescription }
        }
    }

    /// Mittiges Quadrat, 180 px, als PNG ohne Transparenz.
    static func square(_ d: Data) -> Data? {
        guard let img = UIImage(data: d) else { return nil }
        let side: CGFloat = 180
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1
        f.opaque = true
        let k = side / min(img.size.width, img.size.height)
        let s = CGSize(width: img.size.width * k, height: img.size.height * k)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: f).pngData { _ in
            img.draw(in: CGRect(x: (side - s.width) / 2, y: (side - s.height) / 2, width: s.width, height: s.height))
        }
    }
}

extension Binding where Value == SignOptions {
    func textBinding(_ key: String) -> Binding<String> {
        Binding<String>(get: { wrappedValue.text(key) }, set: { wrappedValue.set(key, $0) })
    }
}

private struct OptionField: View {
    let info: SignOptionInfo
    @Binding var options: SignOptions

    var body: some View {
        if info.kind == "bool" {
            Toggle(isOn: Binding(get: { options.bool(info.key) }, set: { options.set(info.key, $0) })) { label }
        } else if info.kind == "choice" {
            Picker(selection: $options.textBinding(info.key)) {
                Text("Unverändert").tag("")
                ForEach(info.choices ?? [], id: \.value) { Text($0.label).tag($0.value) }
            } label: { label }
        }
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(info.label)
            if !info.description.isEmpty { Text(info.description).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// Tweak-Bibliothek auf dem Server. Beim Signieren auf dem iPhone lädt die App die Dateien von dort.
struct TweaksView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var runner = ActionRunner()
    @State private var importing = false

    var body: some View {
        Form {
            Group {
                Section {
                    if model.signInfo?.tweaks.isEmpty != false {
                        Text("Noch keine Tweaks. Füge eine .dylib- oder .deb-Datei hinzu.").foregroundStyle(.secondary)
                    }
                    ForEach(model.signInfo?.tweaks ?? []) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.name)
                            Text([t.filename, t.size.map { $0.byteString }].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .swipeActions {
                            Button("Löschen", systemImage: "trash", role: .destructive) {
                                runner.run("Lösche …") {
                                    try await model.api?.deleteTweak(t.id)
                                    await model.loadSignInfo()
                                }
                            }
                        }
                    }
                } footer: {
                    Text("Tweaks liegen auf deinem Server und stehen überall zur Auswahl. Braucht ein Tweak Substrate, baut ipa-source ElleKit mit ein. Nur Tweaks aus Quellen verwenden, denen du vertraust: Sie laufen mit allen Rechten der App.")
                }
            }
            .glassRows()
        }
        .glassForm()
        .navigationTitle("Tweaks")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Hinzufügen", systemImage: "plus") { importing = true } } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true) { r in
            guard case .success(let urls) = r else { return }
            runner.run("Lade hoch …") {
                guard let api = model.api else { throw APIError.notConfigured }
                for u in urls {
                    let access = u.startAccessingSecurityScopedResource()
                    defer { if access { u.stopAccessingSecurityScopedResource() } }
                    _ = try await api.addTweak(filename: u.lastPathComponent, data: try Data(contentsOf: u))
                }
                await model.loadSignInfo()
            }
        }
        .actionRunner(runner)
    }
}

/// Standardwerte, die für jede App gelten, bis man dort etwas anderes wählt.
struct DefaultOptionsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var options = SignOptions()
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        SignOptionsView(options: $options, bundleID: .constant(""), icon: .constant(nil))
            .onAppear { if !loaded { options = model.signInfo?.defaults ?? SignOptions(); loaded = true } }
            .onChange(of: options) { _, o in
                guard loaded, o != model.signInfo?.defaults else { return }
                Task {
                    do { model.signInfo = try await model.api?.setDefaults(o) } catch { self.error = error.localizedDescription }
                }
            }
            .alert("Nicht gespeichert", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
    }
}
