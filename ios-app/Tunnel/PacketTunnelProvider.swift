import NetworkExtension

/// Loopback-VPN: Pakete an 10.7.0.1 werden mit vertauschter Quell- und Zieladresse zurückgeschickt.
/// So erreicht ipa-source die Dienste des eigenen iPhones (RemotePairing, Installation) so, als käme
/// die Verbindung von einem Computer im Netz. Es verlässt kein Paket das Gerät.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    static let deviceAddress = "10.7.0.0"
    static let fakeAddress = "10.7.0.1"

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Self.fakeAddress)
        let v4 = NEIPv4Settings(addresses: [Self.deviceAddress], subnetMasks: ["255.255.255.0"])
        v4.includedRoutes = [NEIPv4Route(destinationAddress: Self.fakeAddress, subnetMask: "255.255.255.255")]
        v4.excludedRoutes = []
        settings.ipv4Settings = v4
        settings.mtu = 16000
        setTunnelNetworkSettings(settings) { [weak self] error in
            completionHandler(error)
            if error == nil { self?.pump() }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        completionHandler?(Data("ok".utf8))
    }

    private func pump() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            var out = [Data]()
            out.reserveCapacity(packets.count)
            for p in packets {
                var b = p
                // IPv4: Quelle (12..15) und Ziel (16..19) tauschen – Prüfsummen bleiben gültig
                if b.count >= 20, (b[b.startIndex] >> 4) == 4 {
                    b.withUnsafeMutableBytes { raw in
                        let ptr = raw.bindMemory(to: UInt8.self)
                        for i in 0..<4 { ptr.swapAt(12 + i, 16 + i) }
                    }
                }
                out.append(b)
            }
            self.packetFlow.writePackets(out, withProtocols: protocols)
            self.pump()
        }
    }
}
