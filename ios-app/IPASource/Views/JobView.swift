import SwiftUI
import UIKit

/// Ein laufender Server-Auftrag, der im Sheet verfolgt wird.
struct JobHandle: Identifiable, Equatable {
    enum Kind { case apple, pairing }
    let id: String
    let kind: Kind
    let title: String
    /// Nach Erfolg per Safari installieren (Apple-ID „per Safari“).
    var openOTA = false
}

/// Live-Fortschritt eines Auftrags mit 2FA- und PIN-Eingabe.
struct JobSheet: View {
    let handle: JobHandle
    var onFinish: (Job) -> Void = { _ in }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var job: Job?
    @State private var code = ""
    @State private var pin = ""
    @State private var sending = false
    @State private var pollError: String?
    @State private var finished = false

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Section {
                        HStack(spacing: 14) {
                            statusIcon
                            VStack(alignment: .leading, spacing: 4) {
                                Text(headline).font(.headline)
                                if let msg = job?.message, !msg.isEmpty, job?.running == true {
                                    Text(msg).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        if let p = job?.progress?.value, job?.running == true {
                            ProgressView(value: min(100, max(0, p)), total: 100)
                        } else if job?.running ?? true {
                            ProgressView().frame(maxWidth: .infinity)
                        }
                    }

                    if let t = job?.need_2fa, handle.kind == .apple {
                        twoFactorSection(t)
                    }

                    if handle.kind == .pairing, job?.need_pin == true {
                        pinSection
                    }
                    if let shown = job?.pin, !shown.isEmpty, job?.running == true {
                        Section("PIN") {
                            Text(shown).font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                                .frame(maxWidth: .infinity)
                            Text("Diese PIN auf dem Gerät eingeben.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }

                    if let err = job?.error, !err.isEmpty {
                        Section("Fehler") {
                            Text(err).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        }
                    }
                    if let pollError {
                        Section { Label(pollError, systemImage: "wifi.exclamationmark").foregroundStyle(.orange) }
                    }

                    if let log = job?.log, !log.isEmpty {
                        Section("Verlauf") {
                            ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.footnote.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .glassRows()
            }
            .glassForm()
            .navigationTitle(handle.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if job?.running ?? true {
                        Button("Abbrechen", role: .destructive) { Task { await cancel() } }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(job?.running ?? true ? "Ausblenden" : "Fertig") { dismiss() }
                }
            }
            .task { await poll() }
            .interactiveDismissDisabled(job?.need_2fa != nil || job?.need_pin == true)
        }
    }

    private var headline: String {
        guard let job else { return "Starte …" }
        switch job.status {
        case "läuft": return job.need_2fa != nil ? "Code eingeben" : job.need_pin == true ? "PIN eingeben" : "Läuft …"
        case "fertig": return "Fertig"
        case "abgebrochen": return "Abgebrochen"
        default: return "Fehlgeschlagen"
        }
    }

    @ViewBuilder private var statusIcon: some View {
        let s = job?.status ?? "läuft"
        Image(systemName: s == "fertig" ? "checkmark.circle.fill" : s == "läuft" ? "arrow.triangle.2.circlepath.circle.fill"
              : s == "abgebrochen" ? "stop.circle.fill" : "exclamationmark.triangle.fill")
            .font(.system(size: 34))
            .foregroundStyle(s == "fertig" ? Color.green : s == "läuft" ? Color.accentColor : s == "abgebrochen" ? Color.gray : Color.red)
            .symbolEffect(.pulse, isActive: s == "läuft")
    }

    @ViewBuilder private func twoFactorSection(_ t: TwoFactor) -> some View {
        Section {
            if let m = t.message, !m.isEmpty { Text(m).font(.callout) }
            if let e = t.last_error, !e.isEmpty { Label(e, systemImage: "exclamationmark.circle").foregroundStyle(.red).font(.callout) }
            HStack {
                TextField("6-stelliger Code", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.title3.monospacedDigit())
                Button("Senden") { Task { await answer(code) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(code.filter(\.isNumber).count < 6 || sending)
            }
            Button("An Apple-Geräte senden") { Task { await answer("devices") } }
            ForEach(t.numbers ?? [], id: \.self) { n in
                Button("SMS an \(n.number ?? n.id.description)") { Task { await answer("sms:\(n.id.description)") } }
            }
            if t.unknown != true {
                Button("Code neu senden") { Task { await answer("resend") } }
            }
        } header: { Text("Zwei-Faktor-Code") }
    }

    private var pinSection: some View {
        Section {
            Text("Auf dem Apple TV wird eine PIN angezeigt.").font(.callout)
            HStack {
                TextField("PIN", text: $pin).keyboardType(.numberPad).font(.title3.monospacedDigit())
                Button("Koppeln") { Task { await sendPin() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(pin.filter(\.isNumber).count < 4 || sending)
            }
        } header: { Text("PIN vom Fernseher") }
    }

    // MARK: - Aktionen

    private func fetch() async throws -> Job {
        guard let api = model.api else { throw APIError.notConfigured }
        return handle.kind == .apple ? try await api.appleJob(handle.id) : try await api.pairingJob(handle.id)
    }

    private func poll() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                let j = try await fetch()
                job = j
                pollError = nil
                failures = 0
                if !j.running {
                    if !finished {
                        finished = true
                        await finish(j)
                    }
                    return
                }
            } catch {
                failures += 1
                pollError = error.localizedDescription
                if failures > 20 { return }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func finish(_ j: Job) async {
        if j.succeeded {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            if handle.openOTA, let path = j.result?.ota_url, !path.isEmpty, let url = model.api?.itmsURL(forInstallPath: path) {
                openURL(url)
            }
        } else if j.status == "fehler" {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
        onFinish(j)
    }

    private func answer(_ r: String) async {
        guard let api = model.api else { return }
        sending = true
        defer { sending = false }
        do {
            try await api.appleAnswer(handle.id, r)
            code = ""
        } catch { pollError = error.localizedDescription }
    }

    private func sendPin() async {
        guard let api = model.api else { return }
        sending = true
        defer { sending = false }
        do {
            try await api.sendPin(handle.id, pin.filter(\.isNumber))
            pin = ""
        } catch { pollError = error.localizedDescription }
    }

    private func cancel() async {
        guard let api = model.api else { return }
        do {
            if handle.kind == .apple { try await api.appleCancel(handle.id) } else { try await api.cancelPairingJob(handle.id) }
        } catch { pollError = error.localizedDescription }
    }
}
