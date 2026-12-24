import Foundation
import NetworkExtension

/// Steuert das eingebaute Loopback-VPN (Erweiterung IPASourceTunnel).
@MainActor
final class VPN: ObservableObject {
    static let shared = VPN()
    static let tunnelBundleID = "com.kernelguru.ipasource.tunnel"
    static let address = "10.7.0.1"

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published var error: String?
    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    var isOn: Bool { status == .connected }

    var statusText: String {
        switch status {
        case .connected: return "Verbunden"
        case .connecting: return "Verbindet …"
        case .disconnecting: return "Trennt …"
        case .reasserting: return "Verbindet neu …"
        case .disconnected: return "Aus"
        default: return "Nicht eingerichtet"
        }
    }

    private init() {
        observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] n in
            guard let conn = n.object as? NEVPNConnection else { return }
            Task { @MainActor in self?.status = conn.status }
        }
        Task { await load() }
    }

    func load() async {
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = all.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.tunnelBundleID }
            status = manager?.connection.status ?? .invalid
        } catch { self.error = error.localizedDescription }
    }

    private func ensureManager() async throws -> NETunnelProviderManager {
        if let manager { return manager }
        let m = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.tunnelBundleID
        proto.serverAddress = "ipa-source (lokal)"
        m.protocolConfiguration = proto
        m.localizedDescription = "ipa-source"
        m.isEnabled = true
        try await m.saveToPreferences()          // fragt beim ersten Mal nach der VPN-Erlaubnis
        try await m.loadFromPreferences()
        manager = m
        return m
    }

    func start() async {
        error = nil
        do {
            let m = try await ensureManager()
            if !m.isEnabled {
                m.isEnabled = true
                try await m.saveToPreferences()
                try await m.loadFromPreferences()
            }
            try m.connection.startVPNTunnel()
            // kurz auf "verbunden" warten
            for _ in 0..<30 where m.connection.status != .connected {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            status = m.connection.status
        } catch {
            self.error = "VPN: \(error.localizedDescription)"
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
    }

    /// Startet das VPN bei Bedarf und wirft, wenn es nicht hochkommt.
    func require() async throws {
        if isOn { return }
        await start()
        guard isOn else { throw Core.Failure(message: error ?? "Das VPN von ipa-source ist nicht verbunden.") }
    }
}
