// ipa-source mac-anisette — Anisette data from a real macOS (VM or Mac mini).
//
// Apple no longer accepts anisette generated with Android libraries
// (anisette-v3-server). This tiny server asks macOS itself (AuthKit/AOSKit,
// private frameworks) and serves the result over HTTP in the format that
// ipa-source (isideload, anisette "v3" client) understands:
//
//   GET  /v3/client_info   {"client_info", "user_agent", "device_id", ...}
//   POST /v3/get_headers   {"result": "Headers", "X-Apple-I-MD", "X-Apple-I-MD-M", "X-Apple-I-MD-RINFO"}
//   GET  /                 all values (for debugging)
//
// No provisioning websocket: macOS is provisioned already; ipa-source seeds its
// client state with this Mac's device id (field "device_id").
//
// Build:  swiftc -O anisette-server.swift -o anisette-server
// Run:    ANISETTE_PORT=6969 ANISETTE_ALLOW=192.168.1.125 ./anisette-server
//         ANISETTE_ALLOW: comma-separated client IPs ("" = everyone; not recommended)
// Must run inside a logged-in user session (LaunchAgent), not as root daemon.

import Foundation
import Network

setvbuf(stdout, nil, _IOLBF, 0)
let env = ProcessInfo.processInfo.environment
let port = UInt16(env["ANISETTE_PORT"] ?? "6969") ?? 6969
let allow = Set((env["ANISETTE_ALLOW"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
let version = "1.0"

func log(_ s: String) { print("[\(ISO8601DateFormatter().string(from: Date()))] \(s)") }

// ------------------------------------------------------------------ AOSKit
for fw in ["/System/Library/PrivateFrameworks/AuthKit.framework/AuthKit",
           "/System/Library/PrivateFrameworks/AOSKit.framework/AOSKit"] {
    if dlopen(fw, RTLD_NOW) == nil { log("warning: cannot load \(fw): \(String(cString: dlerror()))") }
}

func call(_ target: AnyObject?, _ selector: String, _ arg: Any? = nil) -> AnyObject? {
    guard let target = target else { return nil }
    let sel = NSSelectorFromString(selector)
    guard target.responds(to: sel) else { return nil }
    let r = arg == nil ? target.perform(sel) : target.perform(sel, with: arg)
    return r?.takeUnretainedValue()
}

struct Anisette {
    var otp = "", machineID = "", deviceID = "", localUser = "", serial = "", description = ""
}

func anisette() throws -> Anisette {
    guard let aos = NSClassFromString("AOSUtilities"), let ak = NSClassFromString("AKDevice") else {
        throw NSError(domain: "anisette", code: 1, userInfo: [NSLocalizedDescriptionKey: "AOSKit/AuthKit not available"])
    }
    let device = call(ak as AnyObject, "currentDevice")
    guard let headers = call(aos as AnyObject, "retrieveOTPHeadersForDSID:", "-2") as? NSDictionary,
          let otp = headers["X-Apple-MD"] as? String, let mid = headers["X-Apple-MD-M"] as? String else {
        throw NSError(domain: "anisette", code: 2, userInfo: [NSLocalizedDescriptionKey: "retrieveOTPHeadersForDSID returned no data"])
    }
    var a = Anisette()
    a.otp = otp
    a.machineID = mid
    a.deviceID = (call(device, "uniqueDeviceIdentifier") as? String) ?? ""
    a.localUser = (call(device, "localUserUUID") as? String) ?? ""
    a.serial = (call(aos as AnyObject, "machineSerialNumber") as? String) ?? ""
    // outside akd the bundle id is missing: "<com.apple.AuthKit/1 ((null)/1.0)>" → like akd itself
    a.description = ((call(device, "serverFriendlyDescription") as? String) ?? "")
        .replacingOccurrences(of: "((null)/", with: "(com.apple.akd/")
    return a
}

func userAgent() -> String {
    var u = utsname()
    uname(&u)
    let darwin = withUnsafePointer(to: &u.release) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
    let cfn = Bundle(identifier: "com.apple.CFNetwork")?.infoDictionary?["CFBundleVersion"] as? String ?? "1.0"
    return "akd/1.0 CFNetwork/\(cfn) Darwin/\(darwin)"
}

// -------------------------------------------------------------------- HTTP
func respond(_ conn: NWConnection, _ status: Int, _ obj: Any) {
    let body = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    let reason = [200: "OK", 403: "Forbidden", 404: "Not Found", 500: "Internal Server Error"][status] ?? "OK"
    var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n"
    head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
    conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
}

func remoteIP(_ conn: NWConnection) -> String {
    if case let .hostPort(host, _) = conn.endpoint {
        var s = "\(host)"
        if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
        if s.hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }
        return s
    }
    return ""
}

func handle(_ conn: NWConnection, _ request: String) {
    let ip = remoteIP(conn)
    if !allow.isEmpty && !allow.contains(ip) && ip != "127.0.0.1" && ip != "::1" {
        log("denied \(ip)")
        return respond(conn, 403, ["error": "client \(ip) not allowed (ANISETTE_ALLOW)"])
    }
    let first = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
    let parts = first.split(separator: " ")
    let method = parts.count > 0 ? String(parts[0]) : ""
    let path = parts.count > 1 ? String(parts[1].split(separator: "?").first ?? "") : ""
    log("\(ip) \(method) \(path)")
    do {
        switch (method, path) {
        case ("GET", "/v3/client_info"):
            let a = try anisette()
            respond(conn, 200, ["client_info": a.description, "user_agent": userAgent(), "device_id": a.deviceID,
                                "server": "ipa-source-mac-anisette/\(version)"])
        case ("POST", "/v3/get_headers"), ("GET", "/v3/get_headers"):
            let a = try anisette()
            respond(conn, 200, ["result": "Headers", "X-Apple-I-MD": a.otp, "X-Apple-I-MD-M": a.machineID,
                                "X-Apple-I-MD-RINFO": "17106176"])
        case ("GET", "/"), ("GET", "/anisette"):
            let a = try anisette()
            respond(conn, 200, ["X-Apple-I-MD": a.otp, "X-Apple-I-MD-M": a.machineID, "X-Apple-I-MD-RINFO": "17106176",
                                "X-Mme-Device-Id": a.deviceID, "X-Apple-I-MD-LU": a.localUser,
                                "X-Apple-I-SRL-NO": a.serial, "X-MMe-Client-Info": a.description,
                                "X-Apple-I-Client-Time": ISO8601DateFormatter().string(from: Date()),
                                "X-Apple-Locale": Locale.current.identifier, "X-Apple-I-TimeZone": TimeZone.current.abbreviation() ?? "UTC",
                                "user_agent": userAgent()])
        default:
            respond(conn, 404, ["error": "not found"])
        }
    } catch {
        log("error: \(error.localizedDescription)")
        respond(conn, 500, ["result": "GetHeadersError", "message": error.localizedDescription])
    }
}

func receive(_ conn: NWConnection, _ buffer: Data = Data()) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, err in
        var buf = buffer
        if let d = data { buf.append(d) }
        if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
            let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
            let len = head.lowercased().split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            if buf.count - r.upperBound >= len || done { return handle(conn, head) }
        }
        if done || err != nil || buf.count > 1 << 20 { conn.cancel(); return }
        receive(conn, buf)
    }
}

if CommandLine.arguments.contains("--test") {
    do {
        let a = try anisette()
        print("ok device_id=\(a.deviceID) client_info=\(a.description) user_agent=\(userAgent()) otp=\(a.otp.prefix(8))…")
        exit(0)
    } catch {
        print("error: \(error.localizedDescription)")
        exit(1)
    }
}

do {
    let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
    listener.newConnectionHandler = { conn in
        conn.start(queue: .global())
        receive(conn)
    }
    listener.stateUpdateHandler = { state in
        if case .ready = state { log("ipa-source mac-anisette \(version) listening on :\(port)" + (allow.isEmpty ? " (all clients)" : " (allowed: \(allow.sorted().joined(separator: ", ")))")) }
        if case let .failed(e) = state { log("listener failed: \(e)"); exit(1) }
    }
    listener.start(queue: .main)
    dispatchMain()
} catch {
    log("cannot listen on \(port): \(error)")
    exit(1)
}
