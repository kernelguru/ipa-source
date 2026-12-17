import Foundation

/// Lädt eine IPA in Stücken hoch (Upload-Sitzungen der API) – auch mehrere GB ohne alles in den
/// Speicher zu laden. Wird von App und Teilen-Erweiterung benutzt.
final class Uploader {
    let api: APIClient
    init(api: APIClient) { self.api = api }

    enum Phase { case uploading(Double), processing }

    /// Gibt die importierte App zurück (sofern der Server sie liefert).
    func upload(file: URL, progress: @escaping (Phase) -> Void) async throws -> UploadSession {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw APIError.server(400, "Datei ist leer") }

        var session: UploadSession = try await api.send("POST", "/uploads/sessions",
                                                         json: ["filename": file.lastPathComponent, "size": size])
        let chunk = Int64(session.chunk_size ?? 16 * 1024 * 1024)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }

        var offset: Int64 = 0
        progress(.uploading(0))
        while offset < size {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(offset))
            let data = handle.readData(ofLength: Int(min(chunk, size - offset)))
            var req = URLRequest(url: api.url("/api/v1/uploads/sessions/\(session.id)?offset=\(offset)"))
            req.httpMethod = "PUT"
            req.setValue("Bearer \(api.token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 300
            let (body, resp) = try await URLSession.shared.upload(for: req, from: data)
            if let http = resp as? HTTPURLResponse, http.statusCode == 409,
               let r = try? JSONDecoder().decode(UploadChunkResponse.self, from: body), let rec = r.received {
                offset = rec          // Server hat einen anderen Stand – dort weitermachen
                continue
            }
            try APIClient.check(body, resp)
            let r = try? JSONDecoder().decode(UploadChunkResponse.self, from: body)
            offset = r?.received ?? (offset + Int64(data.count))
            progress(.uploading(Double(offset) / Double(size)))
        }

        progress(.processing)
        session = try await api.send("POST", "/uploads/sessions/\(session.id)/complete", json: [String: Any]())
        for _ in 0..<600 {
            if session.status == "done" { return session }
            if session.status == "error" { throw APIError.server(400, session.error ?? "Import fehlgeschlagen") }
            try await Task.sleep(nanoseconds: 1_000_000_000)
            session = try await api.send("GET", "/uploads/sessions/\(session.id)")
        }
        throw APIError.server(504, "Import dauert zu lange – später in der Bibliothek nachsehen")
    }
}
