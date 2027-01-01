// Prüft StreamDownload auf dem Mac gegen server.py (Starlette wie der echte Server).
import CryptoKit
import Foundation

let base = CommandLine.arguments[1]

func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok   \(what)" : "  FAIL \(what)")
    if !ok { exit(1) }
}

/// Liest wie ipas-core aus der Pipe; hört nach `limit` Bytes auf.
func load(_ path: String, limit: Int = .max) async throws -> (sha: String, bytes: Int, error: Error?)? {
    guard let d = try await StreamDownload.open(URLRequest(url: URL(string: base + path)!), chunk: 1 << 20, delays: [0.1, 0.1]) else { return nil }
    var fds: [Int32] = [0, 0]
    pipe(&fds)
    let (r, w) = (fds[0], fds[1])
    async let feed: Void = d.run(into: w)
    let result: (String, Int) = await withCheckedContinuation { c in
        DispatchQueue.global().async {
            var sha = SHA256(), total = 0
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            while total < limit {
                let n = read(r, &buf, buf.count)
                if n <= 0 { break }
                sha.update(data: buf[0..<n]); total += n
            }
            close(r)
            c.resume(returning: (sha.finalize().map { String(format: "%02x", $0) }.joined(), total))
        }
    }
    await feed
    return (result.0, result.1, d.failure)
}

let want = try await String(data: URLSession.shared.data(from: URL(string: base + "/sha")!).0, encoding: .utf8)!
let full = try await load("/file")
check(full?.sha == want && full?.error == nil, "ganze Datei unverändert (\(full?.bytes ?? 0) Bytes)")
let flaky = try await load("/flaky")
check(flaky?.sha == want && flaky?.error == nil, "Aussetzer werden wiederholt")
let broken = try await load("/broken")
check(broken?.error != nil && broken!.bytes < full!.bytes, "dauerhafter Ausfall wird gemeldet (\(broken?.error?.localizedDescription ?? "-"))")
let changed = try await load("/changed")
check(changed?.error is StreamDownload.Failure, "geänderte Datei wird erkannt")
let stopped = try await load("/file", limit: 3 << 20)
check(stopped?.error is CancellationError, "Abbruch beim Lesen beendet den Download ohne Absturz")
let plain = try await load("/plain")
check(plain == nil, "Server ohne Teilstücke → alter Weg")
do { _ = try await load("/missing"); check(false, "404") } catch { check(error.localizedDescription.contains("404"), "404 wird gemeldet") }
print("ALL OK")
