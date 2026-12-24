import Foundation
import Network

/// Mini-HTTP-Server auf 127.0.0.1 für die Installation per Safari (wie Feather „Semi-Local“):
/// iOS lädt die IPA von hier, das Manifest kommt per HTTPS vom ipa-source-Server.
final class LocalServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ipa-source.localserver")
    private var file: URL?
    private(set) var port: UInt16 = 0
    var onRequest: ((String) -> Void)?

    func start(serving file: URL) async throws -> UInt16 {
        self.file = file
        if let l = listener, l.state == .ready, port != 0 { return port }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        listener = l
        l.newConnectionHandler = { [weak self] c in self?.handle(c) }
        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            l.stateUpdateHandler = { [weak self] st in
                guard !resumed else { return }
                switch st {
                case .ready:
                    resumed = true
                    self?.port = l.port?.rawValue ?? 0
                    cont.resume(returning: self?.port ?? 0)
                case .failed(let e):
                    resumed = true
                    cont.resume(throwing: e)
                default: break
                }
            }
            l.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        readHeader(c, buffer: Data())
    }

    private func readHeader(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: buf[..<r.lowerBound], encoding: .utf8) ?? ""
                self.respond(c, head: head)
            } else if done || err != nil || buf.count > 65536 {
                c.cancel()
            } else {
                self.readHeader(c, buffer: buf)
            }
        }
    }

    private func respond(_ c: NWConnection, head: String) {
        let line = head.components(separatedBy: "\r\n").first ?? ""
        let parts = line.split(separator: " ")
        let method = parts.first.map(String.init) ?? "GET"
        let path = parts.count > 1 ? String(parts[1]) : "/"
        onRequest?("\(method) \(path)")
        guard let file, path.hasPrefix("/app.ipa"),
              let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
              let fh = try? FileHandle(forReadingFrom: file) else {
            send(c, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), close: true)
            return
        }
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size.int64Value)\r\nConnection: close\r\n\r\n"
        send(c, Data(header.utf8), close: method == "HEAD") { [weak self] in
            guard method != "HEAD" else { return }
            self?.stream(c, fh)
        }
    }

    private func stream(_ c: NWConnection, _ fh: FileHandle) {
        let chunk = fh.readData(ofLength: 1 << 20)
        if chunk.isEmpty {
            try? fh.close()
            c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            return
        }
        c.send(content: chunk, completion: .contentProcessed { [weak self] err in
            if err != nil { try? fh.close(); c.cancel(); return }
            self?.stream(c, fh)
        })
    }

    private func send(_ c: NWConnection, _ data: Data, close: Bool, then: (() -> Void)? = nil) {
        c.send(content: data, completion: .contentProcessed { err in
            if close || err != nil { c.cancel() } else { then?() }
        })
    }
}
