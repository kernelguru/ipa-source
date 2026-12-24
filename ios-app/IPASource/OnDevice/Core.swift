import Foundation

/// Swift-Hülle um die Rust-Bibliothek ipas-core (C-Schnittstelle, siehe Core/ipascore.h).
enum Core {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Hält den Event-Handler, solange der Aufruf läuft.
    private final class Box {
        let handler: ([String: Any]) -> Void
        init(_ h: @escaping ([String: Any]) -> Void) { handler = h }
    }

    /// Ruft einen Befehl auf (blockiert einen Hintergrund-Thread, nicht den Main-Thread).
    /// Events kommen auf dem Main-Thread an.
    static func call(_ cmd: String, _ args: [String: Any] = [:],
                     onEvent: @escaping ([String: Any]) -> Void = { _ in }) async throws -> [String: Any] {
        let json = String(data: try JSONSerialization.data(withJSONObject: args), encoding: .utf8) ?? "{}"
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let box = Unmanaged.passRetained(Box { ev in DispatchQueue.main.async { onEvent(ev) } })
                let cb: ipas_event_cb = { ctx, text in
                    guard let ctx, let text else { return }
                    let box = Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue()
                    if let data = String(cString: text).data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        box.handler(obj)
                    }
                }
                let raw = cmd.withCString { c in json.withCString { j in ipas_call(c, j, cb, box.toOpaque()) } }
                box.release()
                guard let raw else { cont.resume(throwing: Failure(message: "Keine Antwort vom Kern")); return }
                let text = String(cString: raw)
                ipas_free(raw)
                guard let data = text.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    cont.resume(throwing: Failure(message: "Ungültige Antwort vom Kern")); return
                }
                if obj["ok"] as? Bool == true { cont.resume(returning: obj) }
                else { cont.resume(throwing: Failure(message: obj["error"] as? String ?? "Unbekannter Fehler")) }
            }
        }
    }

    static func setPin(job: String, pin: String) {
        job.withCString { j in pin.withCString { p in ipas_set_pin(j, p) } }
    }

    static func cancel(job: String) {
        job.withCString { ipas_cancel($0) }
    }

    static var version: String {
        get async { (try? await call("version"))?["version"] as? String ?? "?" }
    }
}
