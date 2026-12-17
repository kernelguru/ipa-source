import SwiftUI
import UIKit

/// IPA hochladen (aus „Öffnen in“, Dateien-Auswahl oder Teilen).
struct UploadSheet: View {
    let file: URL
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var progress: Double = 0
    @State private var processing = false
    @State private var result: UploadSession?
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    @State private var installBuild: Build?

    private var size: Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                Spacer()
                if let app = result?.app {
                    AppIconView(url: model.resolve(app.icon), size: 84, tv: app.isTV)
                    Text(app.name).font(.title2.bold())
                    Text(result?.build?.versionText ?? "").foregroundStyle(.secondary)
                    Label("In der Bibliothek", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    if let b = result?.build {
                        Button {
                            installBuild = b
                        } label: {
                            Label("Jetzt installieren", systemImage: "arrow.down.circle.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large).padding(.horizontal, 40)
                    }
                } else if let error {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 52)).foregroundStyle(.red)
                    Text(error).multilineTextAlignment(.center).padding(.horizontal)
                    Button("Erneut versuchen") { start() }.buttonStyle(.bordered)
                } else {
                    Image(systemName: "shippingbox.and.arrow.backward.fill")
                        .font(.system(size: 56)).foregroundStyle(.tint)
                        .symbolEffect(.pulse, isActive: true)
                    Text(file.lastPathComponent).font(.headline).lineLimit(2).multilineTextAlignment(.center)
                    if processing {
                        ProgressView("Server liest die IPA …")
                    } else {
                        ProgressView(value: progress).padding(.horizontal, 40)
                        Text("\(Int(progress * 100)) % von \(size.byteString)")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Hochladen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if result == nil && error == nil {
                        Button("Abbrechen") { task?.cancel(); dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if result != nil || error != nil { Button("Fertig") { dismiss() } }
                }
            }
            .interactiveDismissDisabled(result == nil && error == nil)
            .onAppear { if task == nil { start() } }
            .sheet(item: $installBuild) { b in
                if let app = result?.app { InstallSheet(app: app, build: b) }
            }
        }
    }

    private func start() {
        guard let api = model.api else { error = APIError.notConfigured.localizedDescription; return }
        error = nil
        progress = 0
        processing = false
        task = Task {
            do {
                let r = try await Uploader(api: api).upload(file: file) { phase in
                    Task { @MainActor in
                        switch phase {
                        case .uploading(let p): progress = p
                        case .processing: processing = true
                        }
                    }
                }
                result = r
                try? FileManager.default.removeItem(at: file)
                await model.loadApps()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
