import Foundation

/// Bonjour über das System (mDNSResponder) – eigene Multicast-Sockets bräuchten ein Sonderrecht.
enum Bonjour {
    struct Found: Hashable {
        let name: String
        let type: String
        let port: Int
        let addresses: [String]
        let txt: [String: String]
    }

    /// Kündigt einen Dienst an, bis `stop()` aufgerufen wird.
    final class Advertiser: NSObject, NetServiceDelegate {
        private let service: NetService
        private(set) var error: String?

        init(type: String, name: String, port: Int, txt: [String: String]) {
            service = NetService(domain: "local.", type: type, name: name, port: Int32(port))
            super.init()
            service.delegate = self
            service.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
            service.includesPeerToPeer = false
            service.publish()
        }

        func stop() { service.stop() }

        func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
            error = "Bonjour-Anmeldung fehlgeschlagen: \(errorDict)"
        }
    }

    /// Sucht Dienste eines Typs und löst Port, Adressen und TXT auf.
    @MainActor
    static func browse(type: String, seconds: Double = 4) async -> [Found] {
        let b = Browser(type: type)
        return await b.run(seconds: seconds)
    }

    @MainActor
    private final class Browser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
        let type: String
        let browser = NetServiceBrowser()
        var pending: [NetService] = []
        var found: [Found] = []

        init(type: String) { self.type = type }

        func run(seconds: Double) async -> [Found] {
            browser.delegate = self
            browser.searchForServices(ofType: type, inDomain: "local.")
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            browser.stop()
            pending.forEach { $0.stop() }
            return found
        }

        nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
            MainActor.assumeIsolated {
                service.delegate = self
                pending.append(service)
                service.resolve(withTimeout: 3)
            }
        }

        nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
            MainActor.assumeIsolated {
                var txt: [String: String] = [:]
                if let d = sender.txtRecordData() {
                    for (k, v) in NetService.dictionary(fromTXTRecord: d) { txt[k] = String(data: v, encoding: .utf8) ?? "" }
                }
                let addrs = (sender.addresses ?? []).compactMap(Self.ip)
                let f = Found(name: sender.name, type: type, port: sender.port, addresses: addrs, txt: txt)
                if !found.contains(f) { found.append(f) }
            }
        }

        private static func ip(_ data: Data) -> String? {
            data.withUnsafeBytes { raw -> String? in
                guard let sa = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(sa, socklen_t(data.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
                else { return nil }
                return String(cString: host)
            }
        }
    }
}
