import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Teilen-Erweiterung: IPA aus Dateien hochladen oder einen Link (Safari) an ipa-source geben.
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        model.close = { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        model.load(items: extensionContext?.inputItems as? [NSExtensionItem] ?? [])
    }
}

@MainActor
final class ShareModel: ObservableObject {
    enum Payload { case file(URL), link(URL) }
    enum State: Equatable {
        case loading, needsLogin, ready, uploading(Double), processing, done(String), failed(String)
    }

    @Published var state: State = .loading
    @Published var payload: Payload?
    var close: () -> Void = {}
    private var task: Task<Void, Never>?

    var api: APIClient? { APIClient.shared() }

    var title: String {
        switch payload {
        case .file(let u): return u.lastPathComponent
        case .link(let u): return u.absoluteString
        case nil: return ""
        }
    }

    func load(items: [NSExtensionItem]) {
        let providers = items.flatMap { $0.attachments ?? [] }
        Task {
            if let p = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) || $0.hasItemConformingToTypeIdentifier("com.apple.itunes.ipa") || ($0.hasItemConformingToTypeIdentifier(UTType.data.identifier) && !$0.hasItemConformingToTypeIdentifier(UTType.url.identifier)) }) {
                if let url = await copyFile(p) { payload = .file(url) }
            } else if let p = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
                if let url = await loadURL(p) {
                    if !url.isFileURL {
                        payload = .link(url)
                    } else if let local = copyLocal(url) {
                        payload = .file(local)
                    }
                }
            }
            if payload == nil { state = .failed("Keine IPA-Datei und kein Link gefunden."); return }
            state = api == nil ? .needsLogin : .ready
            if state == .ready { start() }
        }
    }

    private func copyFile(_ p: NSItemProvider) async -> URL? {
        let type = p.registeredTypeIdentifiers.first(where: { $0 == "com.apple.itunes.ipa" }) ?? UTType.data.identifier
        let suggested = p.suggestedName
        return await withCheckedContinuation { cont in
            _ = p.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                // Datei gehört dem System nur bis zum Ende dieses Blocks – sofort kopieren
                cont.resume(returning: url.flatMap { Self.copy($0, name: suggested) })
            }
        }
    }

    private func loadURL(_ p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            p.loadItem(forTypeIdentifier: UTType.url.identifier) { item, _ in
                if let u = item as? URL { cont.resume(returning: u) }
                else if let d = item as? Data { cont.resume(returning: URL(dataRepresentation: d, relativeTo: nil)) }
                else if let s = item as? String { cont.resume(returning: URL(string: s)) }
                else { cont.resume(returning: nil) }
            }
        }
    }

    private func copyLocal(_ url: URL) -> URL? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return Self.copy(url, name: nil)
    }

    nonisolated private static func copy(_ src: URL, name: String?) -> URL? {
        var file = src.lastPathComponent
        if let name, !name.isEmpty { file = name.hasSuffix(".ipa") ? name : name + ".ipa" }
        if !file.lowercased().hasSuffix(".ipa") { file += ".ipa" }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(file)
        try? FileManager.default.removeItem(at: dest)
        do { try FileManager.default.copyItem(at: src, to: dest); return dest } catch { return nil }
    }

    func login(server: String, token: String) async throws {
        guard let url = APIClient.normalize(server) else { throw APIError.badURL }
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let me = try await APIClient(server: url, token: t).me()
        Keychain.save(.init(server: url.absoluteString, token: t, username: me.user.username))
        state = .ready
        start()
    }

    func start() {
        guard let api, let payload else { return }
        task?.cancel()
        task = Task {
            do {
                switch payload {
                case .link(let u):
                    state = .processing
                    let r = try await api.queueDownload(url: u.absoluteString)
                    state = .done(r.message ?? "Der Server lädt die IPA herunter.")
                case .file(let f):
                    state = .uploading(0)
                    let r = try await Uploader(api: api).upload(file: f) { phase in
                        Task { @MainActor in
                            switch phase {
                            case .uploading(let p): self.state = .uploading(p)
                            case .processing: self.state = .processing
                            }
                        }
                    }
                    try? FileManager.default.removeItem(at: f)
                    let name = r.app?.name ?? f.lastPathComponent
                    state = .done("\(name) \(r.build?.versionText ?? "") ist in der Bibliothek.")
                }
            } catch is CancellationError {
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
        if case .file(let f) = payload { try? FileManager.default.removeItem(at: f) }
        close()
    }
}

struct ShareView: View {
    @ObservedObject var model: ShareModel
    @State private var server = ""
    @State private var token = ""
    @State private var loginError: String?

    var body: some View {
        NavigationStack {
            Group {
                if model.state == .needsLogin {
                    loginForm
                } else {
                    progressView
                }
            }
            .navigationTitle("An ipa-source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !isFinal { Button("Abbrechen") { model.cancel() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isFinal { Button("Fertig") { model.close() } }
                }
            }
        }
    }

    private var isFinal: Bool {
        switch model.state { case .done, .failed: return true; default: return false }
    }

    private var progressView: some View {
        VStack(spacing: 18) {
            Spacer()
            switch model.state {
            case .done(let msg):
                Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
                Text(msg).multilineTextAlignment(.center)
            case .failed(let msg):
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 56)).foregroundStyle(.red)
                Text(msg).multilineTextAlignment(.center)
                if model.payload != nil && model.api != nil { Button("Erneut versuchen") { model.start() }.buttonStyle(.bordered) }
            case .uploading(let p):
                Image(systemName: "shippingbox.and.arrow.backward.fill").font(.system(size: 52)).foregroundStyle(.tint)
                Text(model.title).font(.headline).lineLimit(2).multilineTextAlignment(.center)
                ProgressView(value: p).padding(.horizontal, 30)
                Text("\(Int(p * 100)) %").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Text("Bitte geöffnet lassen, bis der Upload fertig ist.").font(.footnote).foregroundStyle(.secondary)
            case .processing:
                ProgressView()
                Text(model.title).font(.headline).lineLimit(2).multilineTextAlignment(.center)
                Text("Server verarbeitet …").foregroundStyle(.secondary)
            default:
                ProgressView()
            }
            Spacer()
        }
        .padding()
    }

    private var loginForm: some View {
        Form {
            Section {
                Text("Die Erweiterung braucht einmalig Server und API-Token (im Web-Admin unter Einstellungen › API-Tokens).")
                    .font(.callout)
            }
            Section("Server") {
                TextField("https://ipa.example.de", text: $server)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("API-Token", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            if let loginError { Section { Text(loginError).foregroundStyle(.red) } }
            Section {
                Button("Verbinden") {
                    Task {
                        do { try await model.login(server: server, token: token) }
                        catch { loginError = error.localizedDescription }
                    }
                }
                .disabled(server.isEmpty || token.isEmpty)
            }
        }
    }
}
