import AppIntents
import Foundation

struct IntentError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func client() throws -> APIClient {
    guard let api = APIClient.shared() else {
        throw IntentError(message: "ipa-source ist nicht eingerichtet. Bitte die App öffnen und anmelden.")
    }
    return api
}

/// Alle Apple-ID-Apps erneuern – ideal als Automation „Wenn ich nach Hause komme“.
struct RefreshAllAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "Alle Apps erneuern"
    static var description = IntentDescription("Lässt ipa-source alle mit der Apple-ID installierten Apps neu signieren und installieren.")
    static var openAppWhenRun = false

    @Parameter(title: "Auf Abschluss warten", default: false)
    var wait: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Alle Apps erneuern") { \.$wait }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<Int> {
        let api = try client()
        let id: String
        do { id = try await api.refreshAll() } catch { throw IntentError(message: error.localizedDescription) }
        var job = try await api.appleJob(id)
        let total = job.total ?? 0
        if wait {
            // Kurzbefehle brechen lange Aktionen ab – höchstens gut 4 Minuten warten
            let deadline = Date().addingTimeInterval(250)
            while job.running && Date() < deadline {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                job = try await api.appleJob(id)
            }
            if job.running {
                return .result(value: job.done ?? 0, dialog: "Erneuerung läuft noch (\(job.done ?? 0) von \(total) fertig).")
            }
            if !job.succeeded {
                return .result(value: job.done ?? 0, dialog: IntentDialog(stringLiteral: job.error ?? "Erneuerung fehlgeschlagen."))
            }
            if let s = try? await api.appleStatus() {
                await Notifier.reschedule(s.sideloads, enabled: Prefs.notifyEnabled, leadHours: Prefs.notifyLeadHours)
            }
            return .result(value: job.done ?? total, dialog: "\(job.done ?? total) \(total == 1 ? "App" : "Apps") erneuert.")
        }
        return .result(value: 0, dialog: "Erneuerung für \(total) \(total == 1 ? "App" : "Apps") gestartet.")
    }
}

/// Wann läuft was ab?
struct ExpiryIntent: AppIntent {
    static var title: LocalizedStringResource = "Ablauf der Apps"
    static var description = IntentDescription("Zeigt, wann die Apple-ID-Apps ablaufen.")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let api = try client()
        let status: AppleStatus
        do { status = try await api.appleStatus() } catch { throw IntentError(message: error.localizedDescription) }
        let list = status.sideloads.sorted { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }
        guard !list.isEmpty else { return .result(value: "", dialog: "Keine Apple-ID-Apps installiert.") }
        let lines = list.map { s in
            "\(s.title): \(s.expiry.map { ExpiryText.text($0.timeIntervalSinceNow) } ?? "unbekannt")"
        }
        let text = lines.joined(separator: "\n")
        return .result(value: text, dialog: IntentDialog(stringLiteral: text))
    }
}

/// Link (IPA, GitHub-Release, Actions-Artefakt) an den Server geben – auch aus dem Teilen-Menü von Safari.
struct SendLinkIntent: AppIntent {
    static var title: LocalizedStringResource = "IPA-Link senden"
    static var description = IntentDescription("Übergibt einen Link an ipa-source; der Server lädt die IPA in die Bibliothek.")
    static var openAppWhenRun = false

    @Parameter(title: "Link")
    var url: URL

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let api = try client()
        do {
            let r = try await api.queueDownload(url: url.absoluteString)
            return .result(dialog: IntentDialog(stringLiteral: r.message ?? "Download gestartet."))
        } catch { throw IntentError(message: error.localizedDescription) }
    }
}

/// Alle Quellen (Repos) auf neue IPAs prüfen.
struct SyncSourcesIntent: AppIntent {
    static var title: LocalizedStringResource = "Quellen aktualisieren"
    static var description = IntentDescription("Lässt ipa-source alle Repos auf neue Releases und Artefakte prüfen.")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let api = try client()
        do { try await api.syncAll() } catch { throw IntentError(message: error.localizedDescription) }
        return .result(dialog: "Quellen werden aktualisiert.")
    }
}

struct IPASourceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RefreshAllAppsIntent(),
                    phrases: ["Alle Apps in \(.applicationName) erneuern",
                              "\(.applicationName) erneuern",
                              "Apps mit \(.applicationName) erneuern"],
                    shortTitle: "Alle erneuern",
                    systemImageName: "arrow.clockwise.circle")
        AppShortcut(intent: ExpiryIntent(),
                    phrases: ["Ablauf in \(.applicationName)",
                              "Wann laufen meine Apps in \(.applicationName) ab"],
                    shortTitle: "Ablauf",
                    systemImageName: "clock")
        AppShortcut(intent: SyncSourcesIntent(),
                    phrases: ["Quellen in \(.applicationName) aktualisieren"],
                    shortTitle: "Quellen",
                    systemImageName: "shippingbox")
        AppShortcut(intent: SendLinkIntent(),
                    phrases: ["IPA-Link an \(.applicationName) senden"],
                    shortTitle: "Link senden",
                    systemImageName: "link")
    }
}

enum ExpiryText {
    static func text(_ left: TimeInterval) -> String {
        if left <= 0 { return "abgelaufen" }
        let h = Int(left / 3600)
        if h < 1 { return "noch \(max(1, Int(left / 60))) Minuten" }
        if h < 48 { return "noch \(h) Stunden" }
        return "noch \(h / 24) Tage"
    }
}
