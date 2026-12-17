import SwiftUI
import UIKit

/// Führt Aktionen aus, zeigt Fortschritt als Kapsel und Fehler/Erfolg als Alert.
@MainActor
final class ActionRunner: ObservableObject {
    @Published var busy: String?
    @Published var error: String?
    @Published var message: String?

    func run(_ title: String, success: String? = nil, _ op: @escaping @MainActor () async throws -> Void) {
        guard busy == nil else { return }
        busy = title
        Task {
            do {
                try await op()
                if let success { message = success }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
            busy = nil
        }
    }
}

extension View {
    func actionRunner(_ runner: ActionRunner) -> some View { modifier(ActionRunnerModifier(runner: runner)) }
}

private struct ActionRunnerModifier: ViewModifier {
    @ObservedObject var runner: ActionRunner

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let busy = runner.busy {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(busy).font(.callout.weight(.medium))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 4)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: runner.busy)
            .alert("Fehler", isPresented: Binding(get: { runner.error != nil }, set: { if !$0 { runner.error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(runner.error ?? "") }
            .alert("Erledigt", isPresented: Binding(get: { runner.message != nil }, set: { if !$0 { runner.message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(runner.message ?? "") }
    }
}

/// App-Icon vom Server mit abgerundeten Ecken.
struct AppIconView: View {
    let url: URL?
    var size: CGFloat = 48
    var tv = false

    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    if let img = phase.image { img.resizable().scaledToFill() } else { placeholder }
                }
            } else { placeholder }
        }
        .frame(width: tv ? size * 1.6 : size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).strokeBorder(.quaternary, lineWidth: 0.5))
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [.accentColor.opacity(0.85), Color(red: 0.61, green: 0.42, blue: 0.94)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: tv ? "appletv" : "app.dashed").foregroundStyle(.white).font(.system(size: size * 0.4))
        }
    }
}

struct Badge: View {
    let text: String
    var color: Color = .accentColor
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.14), in: Capsule())
    }
}

/// „noch 3 Tage“, „noch 5 Std.“, „abgelaufen“ – mit Farbe nach Dringlichkeit.
struct ExpiryLabel: View {
    let date: Date?

    var body: some View {
        if let date {
            let left = date.timeIntervalSinceNow
            Text(Self.text(left))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(left <= 0 ? Color.red : left < 24 * 3600 ? Color.orange : left < 72 * 3600 ? Color.yellow : Color.green)
        } else {
            Text("unbekannt").font(.caption).foregroundStyle(.secondary)
        }
    }

    static func text(_ left: TimeInterval) -> String {
        if left <= 0 { return "abgelaufen" }
        let h = Int(left / 3600)
        if h < 1 { return "noch \(max(1, Int(left / 60))) Min." }
        if h < 48 { return "noch \(h) Std." }
        return "noch \(h / 24) Tage"
    }
}

/// Fortschritt der Gültigkeit (7 Tage bei kostenlosem Account).
struct ExpiryBar: View {
    let installed: Date?
    let expires: Date?

    var fraction: Double {
        guard let expires else { return 0 }
        let start = installed ?? expires.addingTimeInterval(-7 * 86400)
        let total = max(1, expires.timeIntervalSince(start))
        return max(0, min(1, expires.timeIntervalSinceNow / total))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.tertiarySystemFill))
                Capsule().fill(fraction < 0.15 ? Color.orange : Color.accentColor)
                    .frame(width: fraction * geo.size.width)
            }
        }
        .frame(height: 5)
    }
}

extension Int64 {
    var byteString: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}

extension Date {
    var shortText: String { formatted(date: .abbreviated, time: .shortened) }
}

/// Datei für ShareLink (z. B. Pairing-Datei) in einen Temp-Ordner schreiben.
func temporaryFile(named name: String, data: Data) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: url)
    try data.write(to: url)
    return url
}
