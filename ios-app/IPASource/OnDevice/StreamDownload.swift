import Foundation

/// Lädt eine große Datei in Stücken und schreibt sie in eine Pipe, aus der ipas-core liest.
/// So liegt nie mehr als etwas davon im Speicher, und ein Aussetzer kostet nur das aktuelle Stück.
final class StreamDownload: @unchecked Sendable {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let size: Int64
    private let request: URLRequest
    private let etag: String?
    private let session: URLSession
    private let chunk: Int64
    private let delays: [Double]
    private let lock = NSLock()
    private var failed: Error?

    /// Warum der Download scheiterte. Steht fest, bevor die Pipe schließt.
    var failure: Error? { lock.withLock { failed } }

    private init(request: URLRequest, size: Int64, etag: String?, session: URLSession, chunk: Int64, delays: [Double]) {
        self.request = request
        self.size = size
        self.etag = etag
        self.session = session
        self.chunk = chunk
        self.delays = delays
    }

    /// nil, wenn der Server (oder ein Proxy davor) keine Teilstücke liefert.
    static func open(_ request: URLRequest, chunk: Int64 = 16 << 20, delays: [Double] = [1, 2, 4, 8, 15]) async throws -> StreamDownload? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: cfg)
        var req = request
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        var probe = req
        probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        // bytes(for:) statt data(for:): Ohne Teilstücke käme sonst gleich die ganze Datei.
        let (bytes, resp) = try await session.bytes(for: probe)
        bytes.task.cancel()
        guard let h = resp as? HTTPURLResponse else { return nil }
        if h.statusCode >= 400 { throw Failure(message: "Download fehlgeschlagen (HTTP \(h.statusCode))") }
        guard h.statusCode == 206, let (_, total) = range(h), total > 0 else { return nil }
        return StreamDownload(request: req, size: total, etag: h.value(forHTTPHeaderField: "ETag"), session: session,
                              chunk: chunk, delays: delays)
    }

    /// Schreibt die ganze Datei nach `fd` und schließt ihn am Ende, auch bei einem Fehler.
    func run(into fd: Int32) async {
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)      // sonst beendet ein Abbruch auf der Leseseite die App
        do {
            var offset: Int64 = 0
            var data = try await piece(at: 0)
            while true {
                offset += Int64(data.count)
                if offset >= size { try await Self.write(data, to: fd); break }
                // schon das nächste Stück laden, während dieses geschrieben wird
                async let next = piece(at: offset)
                try await Self.write(data, to: fd)
                data = try await next
            }
        } catch {
            lock.withLock { failed = error }
        }
        close(fd)
        session.finishTasksAndInvalidate()
    }

    private func piece(at offset: Int64) async throws -> Data {
        let end = min(offset + chunk, size) - 1
        var req = request
        req.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        var attempt = 0
        while true {
            do {
                let (data, resp) = try await session.data(for: req)
                guard let h = resp as? HTTPURLResponse else { throw Failure(message: "Download fehlgeschlagen") }
                if h.statusCode >= 500 { throw URLError(.badServerResponse) }
                guard h.statusCode == 206 else { throw Failure(message: "Download fehlgeschlagen (HTTP \(h.statusCode))") }
                guard let (start, total) = Self.range(h), start == offset, total == size,
                      h.value(forHTTPHeaderField: "ETag") == etag else {
                    throw Failure(message: "Die IPA auf dem Server hat sich während des Ladens geändert. Bitte noch einmal starten.")
                }
                guard Int64(data.count) == end - offset + 1 else { throw URLError(.networkConnectionLost) }
                return data
            } catch let e as URLError where e.code != .cancelled && attempt < delays.count {
                try await Task.sleep(nanoseconds: UInt64(delays[attempt] * 1_000_000_000))
                attempt += 1
            }
        }
    }

    /// „bytes 0-99/1234“ → (0, 1234)
    private static func range(_ h: HTTPURLResponse) -> (Int64, Int64)? {
        guard let v = h.value(forHTTPHeaderField: "Content-Range"), v.hasPrefix("bytes ") else { return nil }
        let parts = v.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let start = Int64(parts[0].split(separator: "-").first ?? ""), let total = Int64(parts[1]) else { return nil }
        return (start, total)
    }

    private static func write(_ data: Data, to fd: Int32) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let err: Int32 = data.withUnsafeBytes { buf in
                    var done = 0
                    while done < buf.count {
                        let n = Darwin.write(fd, buf.baseAddress! + done, buf.count - done)
                        if n < 0 {
                            if errno == EINTR { continue }
                            return errno
                        }
                        done += n
                    }
                    return 0
                }
                // EPIPE: Die Leseseite hat aufgehört, ihr Fehler ist der interessante.
                if err == 0 { c.resume() } else if err == EPIPE { c.resume(throwing: CancellationError()) }
                else { c.resume(throwing: POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)) }
            }
        }
    }
}
