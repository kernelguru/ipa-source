// ipas-pair — pairing-file helper for ipa-source.
//
// Small CLI around the MIT-licensed `idevice` crate. Every command prints
// progress as JSON lines ({"event": ...}) and finishes with exactly one
// result line ({"ok": true, ...} or {"ok": false, "error": "..."}).
// The Python side (app/pairing.py) only ever parses the last line.
//
// Commands:
//   lockdown  --udid U --out FILE [--no-wifi]      USB: lockdown pairing file (+ Wi-Fi debugging)
//   rppair    --udid U --host NAME --out FILE      USB: RPPairing file (iOS 17.4+)
//   apps      CONN                                 list user apps (bundle id, names)
//   uninstall CONN --bundle ID                    remove an app and its data
//   push      CONN --bundle ID --path REL --file FILE
//             CONN = --udid U | --ip IP --pairing FILE | --ip IP --port N --rp FILE --host NAME (RPPairing tunnel)
//   verify    --ip IP --pairing FILE               Wi-Fi: check a lockdown pairing file
//   rpverify  --ip IP --port N --rp FILE --host NAME   Wi-Fi: check an RPPairing file
//   wifiaccept --name NAME --out FILE [--port N] [--timeout S]
//             iOS 27+: advertise as pairable computer, the iPhone connects, we show the PIN
//   discover  [--timeout S]                        mDNS: _apple-mobdev2, _remotepairing, manual-pairing (Apple TV)
//   atvpair   --ip IP --port N --host NAME --out FILE --pin-file FILE [--timeout S]
//             Apple TV: client-initiated RPPairing, PIN shown on the TV
//   watches   CONN                                 Apple Watches paired with the iPhone (UDID, name, model, OS)
//   devinfo   CONN                                 device name, UDID, OS version, model
//   install   CONN --ipa FILE                      upload + install a (signed) IPA

use std::{
    collections::HashMap,
    io::Write,
    net::{IpAddr, SocketAddr, SocketAddrV6},
    str::FromStr,
    time::Duration,
};

mod rptunnel;

use idevice::{
    IdeviceService, RemoteXpcClient, RsdService,
    IdeviceError,
    afc::{AfcClient, opcode::AfcFopenMode},
    companion_proxy::CompanionProxy,
    core_device_proxy::CoreDeviceProxy,
    house_arrest::HouseArrestClient,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    pairing_file::PairingFile,
    provider::{IdeviceProvider, TcpProvider},
    remote_pairing::{
        PAIRABLE_HOST_SERVICE_TYPE, PairableHost, PairableHostInfo, RemotePairingClient,
        RemotePairingLockdownService, RpPairingFile, RpPairingSocket,
    },
    rsd::RsdHandshake,
    usbmuxd::UsbmuxdAddr,
};
use serde_json::{Value, json};

const LABEL: &str = "ipa-source";
const WIRELESS_DOMAIN: &str = "com.apple.mobile.wireless_lockdown";

type Res<T> = Result<T, String>;

fn emit(v: Value) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{v}");
    let _ = out.flush();
}

fn progress(msg: &str) {
    emit(json!({"event": "progress", "message": msg}));
}

struct Args {
    cmd: String,
    flags: HashMap<String, String>,
}

impl Args {
    fn parse() -> Res<Self> {
        let mut it = std::env::args().skip(1);
        let cmd = it.next().ok_or("no command given")?;
        let mut flags = HashMap::new();
        let rest: Vec<String> = it.collect();
        let mut i = 0;
        while i < rest.len() {
            let k = rest[i]
                .strip_prefix("--")
                .ok_or_else(|| format!("unexpected argument {}", rest[i]))?
                .to_string();
            if i + 1 < rest.len() && !rest[i + 1].starts_with("--") {
                flags.insert(k, rest[i + 1].clone());
                i += 2;
            } else {
                flags.insert(k, String::new());
                i += 1;
            }
        }
        Ok(Self { cmd, flags })
    }
    fn get(&self, k: &str) -> Option<&str> {
        self.flags.get(k).map(|s| s.as_str()).filter(|s| !s.is_empty())
    }
    fn req(&self, k: &str) -> Res<&str> {
        self.get(k).ok_or_else(|| format!("--{k} is required"))
    }
    fn has(&self, k: &str) -> bool {
        self.flags.contains_key(k)
    }
}

/// Parses "1.2.3.4", "fe80::1", "fe80::1%5".
fn parse_ip(s: &str) -> Res<(IpAddr, Option<u32>)> {
    let (addr, scope) = match s.split_once('%') {
        Some((a, sc)) => (a, sc.parse::<u32>().ok()),
        None => (s, None),
    };
    let ip = IpAddr::from_str(addr).map_err(|e| format!("invalid IP {s}: {e}"))?;
    Ok((ip, scope))
}

fn sock_addr(ip: IpAddr, scope: Option<u32>, port: u16) -> SocketAddr {
    match ip {
        IpAddr::V6(v6) => SocketAddr::V6(SocketAddrV6::new(v6, port, 0, scope.unwrap_or(0))),
        v4 => SocketAddr::new(v4, port),
    }
}

async fn usb_provider(udid: &str) -> Res<Box<dyn IdeviceProvider>> {
    let addr = UsbmuxdAddr::from_env_var().map_err(|e| format!("bad USBMUXD_SOCKET_ADDRESS: {e}"))?;
    let mut mux = addr
        .connect(0)
        .await
        .map_err(|e| format!("usbmuxd not reachable: {e}"))?;
    let dev = mux
        .get_device(udid)
        .await
        .map_err(|e| format!("device {udid} not found: {e}"))?;
    Ok(Box::new(dev.to_provider(addr, LABEL)))
}

fn read_pairing(path: &str) -> Res<PairingFile> {
    PairingFile::read_from_file(path).map_err(|e| format!("cannot read pairing file: {e}"))
}

async fn provider_from(a: &Args) -> Res<Box<dyn IdeviceProvider>> {
    if let Some(udid) = a.get("udid") {
        return usb_provider(udid).await;
    }
    let (ip, scope) = parse_ip(a.req("ip")?)?;
    let pairing_file = read_pairing(a.req("pairing")?)?;
    Ok(Box::new(TcpProvider { addr: ip, scope_id: scope, pairing_file, label: LABEL.into() }))
}

async fn lockdown_info(ld: &mut LockdownClient) -> Value {
    let mut info = serde_json::Map::new();
    for key in ["DeviceName", "ProductVersion", "ProductType", "WiFiAddress", "UniqueDeviceID", "BuildVersion"] {
        if let Ok(v) = ld.get_value(Some(key), None).await {
            if let Some(s) = v.as_string() {
                info.insert(key.to_string(), json!(s));
            }
        }
    }
    Value::Object(info)
}

// ---------------------------------------------------------------- lockdown

async fn cmd_lockdown(a: &Args) -> Res<Value> {
    let udid = a.req("udid")?;
    let out = a.req("out")?;
    let addr = UsbmuxdAddr::from_env_var().map_err(|e| e.to_string())?;
    let mut mux = addr.connect(0).await.map_err(|e| format!("usbmuxd not reachable: {e}"))?;
    progress("Lese Pair-Record von usbmuxd");
    let mut pf = mux
        .get_pair_record(udid)
        .await
        .map_err(|e| format!("kein Pair-Record – iPhone erst koppeln (Vertrauen): {e}"))?;
    let provider = usb_provider(udid).await?;
    let mut ld = LockdownClient::connect(&*provider).await.map_err(|e| format!("lockdown: {e}"))?;
    ld.start_session(&pf).await.map_err(|e| format!("Pairing ungültig (start_session): {e}"))?;
    let info = lockdown_info(&mut ld).await;

    let mut wifi = Value::Null;
    if !a.has("no-wifi") {
        progress("Aktiviere WLAN-Debugging");
        wifi = match ld
            .set_value("EnableWifiDebugging", plist::Value::Boolean(true), Some(WIRELESS_DOMAIN))
            .await
        {
            Ok(()) => json!(true),
            Err(e) => json!(format!("{e}")),
        };
    }

    pf.udid = Some(udid.to_string());
    let bytes = pf.serialize().map_err(|e| format!("serialize: {e}"))?;
    tokio::fs::write(out, &bytes).await.map_err(|e| format!("write {out}: {e}"))?;
    Ok(json!({"device": info, "wifi_debugging": wifi, "bytes": bytes.len()}))
}

// ---------------------------------------------------------------- rppair

async fn rppair_lockdown(provider: &dyn IdeviceProvider, host: &str) -> Res<RpPairingFile> {
    let service = RemotePairingLockdownService::connect(provider)
        .await
        .map_err(|e| format!("remotepairing lockdown service: {e}"))?;
    let mut client = service.into_client(host).map_err(|e| format!("{e}"))?;
    let mut rpf = RpPairingFile::generate(host);
    client
        .connect(&mut rpf, || async { "000000".to_string() })
        .await
        .map_err(|e| format!("RPPairing (lockdown): {e:?}"))?;
    Ok(rpf)
}

async fn rppair_tunnel(provider: &dyn IdeviceProvider, host: &str) -> Res<RpPairingFile> {
    let proxy = CoreDeviceProxy::connect(provider).await.map_err(|e| format!("CoreDeviceProxy: {e}"))?;
    let rsd_port = proxy.tunnel_info().server_rsd_port;
    let adapter = proxy.create_software_tunnel().map_err(|e| format!("tunnel: {e}"))?;
    let mut adapter = adapter.to_async_handle();
    let rsd = adapter.connect(rsd_port).await.map_err(|e| format!("RSD connect: {e}"))?;
    let hs = RsdHandshake::new(rsd).await.map_err(|e| format!("RSD handshake: {e}"))?;
    let ts = hs
        .services
        .get("com.apple.internal.dt.coredevice.untrusted.tunnelservice")
        .ok_or("untrusted tunnel service missing")?;
    let stream = adapter.connect(ts.port).await.map_err(|e| format!("tunnel service: {e}"))?;
    let mut conn = RemoteXpcClient::new(stream).await.map_err(|e| format!("XPC: {e}"))?;
    conn.do_handshake().await.map_err(|e| format!("XPC handshake: {e}"))?;
    let _ = conn.recv_root().await;
    let mut rpf = RpPairingFile::generate(host);
    let mut rpc = RemotePairingClient::new(conn, host);
    rpc.connect(&mut rpf, || async { "000000".to_string() })
        .await
        .map_err(|e| format!("RPPairing (tunnel): {e:?}"))?;
    Ok(rpf)
}

async fn cmd_rppair(a: &Args) -> Res<Value> {
    let udid = a.req("udid")?;
    let host = a.req("host")?;
    let out = a.req("out")?;
    let provider = usb_provider(udid).await?;
    progress("RPPairing über lockdown");
    let (rpf, via) = match rppair_lockdown(&*provider, host).await {
        Ok(f) => (f, "lockdown"),
        Err(first) => {
            progress(&format!("{first} – versuche CoreDeviceProxy"));
            emit(json!({"event": "trust", "message": "Ggf. am iPhone auf „Vertrauen“ tippen"}));
            match rppair_tunnel(&*provider, host).await {
                Ok(f) => (f, "tunnel"),
                Err(second) => return Err(format!("{first}; {second}")),
            }
        }
    };
    rpf.write_to_file(out).await.map_err(|e| format!("write {out}: {e}"))?;
    Ok(json!({"via": via, "identifier": rpf.identifier}))
}

// ---------------------------------------------------------------- apps / push

async fn rp_tunnel(a: &Args) -> Res<rptunnel::RpTunnel> {
    let port: u16 = a.req("port")?.parse().map_err(|_| "invalid --port")?;
    progress("Baue WLAN-Tunnel auf (RPPairing)");
    rptunnel::open(rptunnel::sock(a.req("ip")?, port)?, a.req("rp")?, a.req("host")?).await
}

/// installation_proxy, directly or through the tunnel. The tunnel must outlive the client:
/// dropping it closes the control channel and with it the connection.
async fn inst_proxy(a: &Args) -> Res<(InstallationProxyClient, Option<rptunnel::RpTunnel>)> {
    if a.get("rp").is_some() {
        let mut t = rp_tunnel(a).await?;
        let ip = InstallationProxyClient::connect_rsd(&mut t.handle, &mut t.handshake)
            .await
            .map_err(|e| format!("installation_proxy (Tunnel): {e}"))?;
        return Ok((ip, Some(t)));
    }
    let provider = provider_from(a).await?;
    let ip = InstallationProxyClient::connect(&*provider)
        .await
        .map_err(|e| format!("installation_proxy: {e}"))?;
    Ok((ip, None))
}

/// The iPhone keeps a registry of its paired watches. Only the UDID is certain; the other values
/// are asked for one by one and left out if the iPhone doesn't give them.
async fn cmd_watches(a: &Args) -> Res<Value> {
    let mut _tunnel = None;
    let mut cp = if a.get("rp").is_some() {
        let t = _tunnel.insert(rp_tunnel(a).await?);
        CompanionProxy::connect_rsd(&mut t.handle, &mut t.handshake).await
    } else {
        let provider = provider_from(a).await?;
        CompanionProxy::connect(&*provider).await
    }
    .map_err(|e| format!("companion_proxy: {e}"))?;
    let limit = Duration::from_secs(6);
    let udids = match tokio::time::timeout(limit, cp.get_device_registry()).await {
        Ok(Ok(l)) => l,
        // the iPhone answered, but without a list: no watch paired
        Ok(Err(IdeviceError::UnexpectedResponse(_))) => vec![],
        Ok(Err(e)) => return Err(format!("Uhren abfragen: {e}")),
        Err(_) => return Err("Uhren abfragen: Zeitüberschreitung".into()),
    };
    let mut out = Vec::new();
    let mut usable = true;
    for udid in udids {
        let mut w = json!({"udid": udid});
        for (key, field) in [("DeviceName", "name"), ("ProductType", "model"), ("ProductVersion", "os")] {
            if !usable {
                break;
            }
            match tokio::time::timeout(limit, cp.get_value(udid.clone(), key)).await {
                Ok(Ok(v)) => {
                    if let Some(s) = v.as_string() {
                        w[field] = json!(s);
                    }
                }
                Ok(Err(IdeviceError::NotFound)) => {}
                // connection gone or a late answer pending: keep the UDIDs, stop asking
                _ => usable = false,
            }
        }
        out.push(w);
    }
    Ok(json!({"watches": out}))
}

async fn cmd_uninstall(a: &Args) -> Res<Value> {
    let bundle = a.req("bundle")?.to_string();
    let (mut ip, _tunnel) = inst_proxy(a).await?;
    ip.uninstall(bundle, None).await.map_err(|e| format!("Deinstallieren: {e}"))?;
    Ok(json!({"uninstalled": true}))
}

async fn cmd_apps(a: &Args) -> Res<Value> {
    let (mut ip, _tunnel) = inst_proxy(a).await?;
    let apps = ip.get_apps(Some("User"), None).await.map_err(|e| format!("Lookup: {e}"))?;
    let s = |d: &plist::Dictionary, k: &str| d.get(k).and_then(|v| v.as_string()).unwrap_or("").to_string();
    let mut list = Vec::new();
    for (bid, v) in apps {
        if let Some(d) = v.as_dictionary() {
            list.push(json!({
                "bundle_id": bid,
                "name": s(d, "CFBundleDisplayName"),
                "bundle_name": s(d, "CFBundleName"),
                "version": s(d, "CFBundleShortVersionString"),
                "build": s(d, "CFBundleVersion"),
                "file_sharing": d.get("UIFileSharingEnabled").and_then(|v| v.as_boolean()).unwrap_or(false),
            }));
        }
    }
    Ok(json!({"apps": list}))
}

async fn afc_write(afc: &mut AfcClient, path: &str, bytes: &[u8]) -> Res<()> {
    // create parent directories, ignore "exists" errors
    let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
    let mut cur = String::new();
    for p in &parts[..parts.len().saturating_sub(1)] {
        cur.push('/');
        cur.push_str(p);
        let _ = afc.mk_dir(cur.clone()).await;
    }
    let mut f = afc
        .open(path.to_string(), AfcFopenMode::WrOnly)
        .await
        .map_err(|e| format!("open {path}: {e}"))?;
    f.write_entire(bytes).await.map_err(|e| format!("write {path}: {e}"))?;
    f.close().await.map_err(|e| format!("close: {e}"))?;
    Ok(())
}

async fn cmd_push(a: &Args) -> Res<Value> {
    let bundle = a.req("bundle")?.to_string();
    let rel = a.req("path")?.trim_start_matches('/').to_string();
    let bytes = tokio::fs::read(a.req("file")?).await.map_err(|e| format!("read: {e}"))?;
    let target = format!("/Documents/{rel}");
    if a.get("rp").is_some() {
        return push_rp(a, bundle, target, bytes).await;
    }
    let provider = provider_from(a).await?;

    progress("Öffne Documents der App (house_arrest)");
    let ha = HouseArrestClient::connect(&*provider).await.map_err(|e| format!("house_arrest: {e}"))?;
    let first = match ha.vend_documents(bundle.clone()).await {
        Ok(mut afc) => match afc_write(&mut afc, &target, &bytes).await {
            Ok(()) => return Ok(json!({"path": target, "via": "documents"})),
            Err(e) => e,
        },
        Err(e) => format!("VendDocuments: {e}"),
    };
    progress(&format!("{first} – versuche VendContainer"));
    let ha = HouseArrestClient::connect(&*provider).await.map_err(|e| format!("house_arrest: {e}"))?;
    let mut afc = ha
        .vend_container(bundle)
        .await
        .map_err(|e| format!("{first}; VendContainer: {e}"))?;
    afc_write(&mut afc, &target, &bytes).await.map_err(|e| format!("{first}; {e}"))?;
    Ok(json!({"path": target, "via": "container"}))
}

const HOUSE_ARREST_SHIM: &str = "com.apple.mobile.house_arrest.shim.remote";

async fn push_rp(a: &Args, bundle: String, target: String, bytes: Vec<u8>) -> Res<Value> {
    let mut t = rp_tunnel(a).await?;
    progress("Öffne Documents der App (house_arrest, Tunnel)");
    let ha = HouseArrestClient::new(t.shim(HOUSE_ARREST_SHIM, LABEL).await?);
    let first = match ha.vend_documents(bundle.clone()).await {
        Ok(mut afc) => match afc_write(&mut afc, &target, &bytes).await {
            Ok(()) => return Ok(json!({"path": target, "via": "documents"})),
            Err(e) => e,
        },
        Err(e) => format!("VendDocuments: {e}"),
    };
    progress(&format!("{first} – versuche VendContainer"));
    let ha = HouseArrestClient::new(t.shim(HOUSE_ARREST_SHIM, LABEL).await?);
    let mut afc = ha
        .vend_container(bundle)
        .await
        .map_err(|e| format!("{first}; VendContainer: {e}"))?;
    afc_write(&mut afc, &target, &bytes).await.map_err(|e| format!("{first}; {e}"))?;
    Ok(json!({"path": target, "via": "container"}))
}

// ---------------------------------------------------------------- Wi-Fi

async fn cmd_verify(a: &Args) -> Res<Value> {
    let (ip, scope) = parse_ip(a.req("ip")?)?;
    let pf = read_pairing(a.req("pairing")?)?;
    let provider = TcpProvider { addr: ip, scope_id: scope, pairing_file: pf.clone(), label: LABEL.into() };
    let mut ld = tokio::time::timeout(Duration::from_secs(8), LockdownClient::connect(&provider))
        .await
        .map_err(|_| "Zeitüberschreitung – iPhone im WLAN nicht erreichbar (entsperrt? gleiches Netz?)".to_string())?
        .map_err(|e| format!("lockdown: {e}"))?;
    ld.start_session(&pf).await.map_err(|e| format!("Pairing abgelehnt: {e}"))?;
    let info = lockdown_info(&mut ld).await;
    Ok(json!({"device": info}))
}

async fn tcp(a: &Args) -> Res<tokio::net::TcpStream> {
    let (ip, scope) = parse_ip(a.req("ip")?)?;
    let port: u16 = a.req("port")?.parse().map_err(|_| "invalid --port")?;
    tokio::time::timeout(Duration::from_secs(8), tokio::net::TcpStream::connect(sock_addr(ip, scope, port)))
        .await
        .map_err(|_| "Zeitüberschreitung beim Verbinden".to_string())?
        .map_err(|e| format!("connect: {e}"))
}

async fn cmd_rpverify(a: &Args) -> Res<Value> {
    let host = a.req("host")?;
    let mut rpf = RpPairingFile::read_from_file(a.req("rp")?)
        .await
        .map_err(|e| format!("RPPairing-Datei: {e}"))?;
    let stream = tcp(a).await?;
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), host);
    client.attempt_pair_verify().await.map_err(|e| format!("handshake: {e}"))?;
    client.validate_pairing(&mut rpf).await.map_err(|e| format!("pair-verify: {e:?}"))?;
    Ok(json!({"valid": true}))
}

/// iOS 27+ device-initiated pairing: we advertise `_remotepairing-pairable-host._tcp`,
/// the iPhone offers "pair with <name>", connects to us and the user types the PIN we show.
async fn cmd_wifiaccept(a: &Args) -> Res<Value> {
    use mdns_sd::{ServiceDaemon, ServiceInfo};
    let name = a.req("name")?.to_string();
    let out = a.req("out")?;
    let port: u16 = a.get("port").and_then(|p| p.parse().ok()).unwrap_or(0);
    let timeout: u64 = a.get("timeout").and_then(|t| t.parse().ok()).unwrap_or(300);

    let listener = tokio::net::TcpListener::bind(("0.0.0.0", port))
        .await
        .map_err(|e| format!("Port {port}: {e}"))?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();

    let info = PairableHostInfo::generate(name.clone(), "Mac17,7");
    let mut rpf = RpPairingFile::generate(&name);
    let ident = rpf.identifier.clone();
    let txt = info.mdns_txt_records(&ident);
    let props: Vec<(&str, &str)> = txt.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();

    let daemon = ServiceDaemon::new().map_err(|e| format!("mDNS: {e}"))?;
    // "remotepairing-pairable-host" is longer than the RFC 6763 default of 15;
    // mdns-sd caps the limit at 30.
    daemon
        .set_service_name_len_max(30)
        .map_err(|e| format!("mDNS-Namenslänge: {e}"))?;
    let short: String = ident.chars().filter(|c| c.is_ascii_alphanumeric()).take(8).collect();
    let svc = ServiceInfo::new(
        PAIRABLE_HOST_SERVICE_TYPE,
        &ident,
        &format!("ipas-{short}.local."),
        "",
        port,
        &props[..],
    )
    .map_err(|e| format!("mDNS-Dienst: {e}"))?
    .enable_addr_auto();
    let fullname = svc.get_fullname().to_string();
    daemon.register(svc).map_err(|e| format!("mDNS-Anmeldung: {e}"))?;
    emit(json!({"event": "advertising", "port": port,
                "message": format!("Warte auf das iPhone – dort „{name}“ zum Koppeln wählen")}));

    let result = async {
        let (stream, peer_addr) = tokio::time::timeout(Duration::from_secs(timeout), listener.accept())
            .await
            .map_err(|_| "Zeitüberschreitung – kein iPhone hat sich verbunden".to_string())?
            .map_err(|e| format!("accept: {e}"))?;
        progress(&format!("iPhone verbunden ({})", peer_addr.ip()));
        let mut host = PairableHost::new(RpPairingSocket::new_device(stream), info.clone());
        let peer = host
            .accept(&mut rpf, |pin| async move {
                emit(json!({"event": "show_pin", "pin": pin,
                            "message": "PIN am iPhone eingeben"}));
            })
            .await
            .map_err(|e| format!("Kopplung: {e:?}"))?;
        rpf.write_to_file(out).await.map_err(|e| format!("write {out}: {e}"))?;
        Ok::<Value, String>(json!({
            "udid": peer.remotepairing_udid,
            "name": peer.name,
            "model": peer.model,
            "ip": peer_addr.ip().to_string(),
            "identifier": rpf.identifier,
        }))
    }
    .await;

    let _ = daemon.unregister(&fullname);
    tokio::time::sleep(Duration::from_millis(300)).await;
    let _ = daemon.shutdown();
    result
}

async fn wait_pin(path: String, timeout: u64) -> String {
    emit(json!({"event": "pin", "message": "PIN vom Apple TV eingeben"}));
    let deadline = tokio::time::Instant::now() + Duration::from_secs(timeout);
    while tokio::time::Instant::now() < deadline {
        if let Ok(s) = tokio::fs::read_to_string(&path).await {
            let pin = s.trim().to_string();
            if !pin.is_empty() {
                let _ = tokio::fs::remove_file(&path).await;
                return pin;
            }
        }
        tokio::time::sleep(Duration::from_millis(400)).await;
    }
    "000000".to_string()
}

/// Apple TV (Settings → Remotes and Devices → Remote App and Devices): the TV advertises
/// _remotepairing-manual-pairing._tcp and shows a PIN; we connect and pair (client side).
async fn cmd_atvpair(a: &Args) -> Res<Value> {
    let host = a.req("host")?.to_string();
    let out = a.req("out")?;
    let pin_file = a.req("pin-file")?.to_string();
    let timeout: u64 = a.get("timeout").and_then(|t| t.parse().ok()).unwrap_or(180);
    let stream = tcp(a).await?;
    progress("Verbunden – Apple TV zeigt gleich eine PIN");
    let mut rpf = RpPairingFile::generate(&host);
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), &host);
    let cb = move || wait_pin(pin_file.clone(), timeout);
    client.connect(&mut rpf, cb).await.map_err(|e| format!("Kopplung mit dem Apple TV: {e:?}"))?;
    rpf.write_to_file(out).await.map_err(|e| format!("write {out}: {e}"))?;
    Ok(json!({"identifier": rpf.identifier}))
}

async fn cmd_devinfo(a: &Args) -> Res<Value> {
    if a.get("rp").is_some() {
        let mut t = rp_tunnel(a).await?;
        let mut ld = LockdownClient::connect_rsd(&mut t.handle, &mut t.handshake)
            .await
            .map_err(|e| format!("lockdown (Tunnel): {e}"))?;
        return Ok(json!({"device": lockdown_info(&mut ld).await}));
    }
    let provider = provider_from(a).await?;
    let mut ld = LockdownClient::connect(&*provider).await.map_err(|e| format!("lockdown: {e}"))?;
    if let Ok(pf) = provider.get_pairing_file().await {
        let _ = ld.start_session(&pf).await;
    }
    Ok(json!({"device": lockdown_info(&mut ld).await}))
}

async fn upload_and_install(afc: &mut AfcClient, ip: &mut InstallationProxyClient, ipa: &str) -> Res<()> {
    use tokio::io::AsyncReadExt;
    let total = tokio::fs::metadata(ipa).await.map_err(|e| format!("IPA: {e}"))?.len().max(1);
    let _ = afc.mk_dir("/PublicStaging".to_string()).await;
    let remote = format!("/PublicStaging/ipa-source-{}.ipa", std::process::id());
    let mut f = afc
        .open(remote.clone(), AfcFopenMode::WrOnly)
        .await
        .map_err(|e| format!("AFC open: {e}"))?;
    let mut src = tokio::fs::File::open(ipa).await.map_err(|e| format!("IPA: {e}"))?;
    let mut buf = vec![0u8; 4 << 20];
    let (mut done, mut last) = (0u64, 101u64);
    loop {
        let n = src.read(&mut buf).await.map_err(|e| format!("IPA lesen: {e}"))?;
        if n == 0 {
            break;
        }
        f.write_entire(&buf[..n]).await.map_err(|e| format!("Übertragen: {e}"))?;
        done += n as u64;
        let pct = done * 100 / total;
        if pct != last {
            last = pct;
            emit(json!({"event": "progress", "phase": "upload", "progress": pct, "uploaded": done, "total": total,
                        "message": format!("Übertrage ({pct} %)")}));
        }
    }
    f.close().await.map_err(|e| format!("AFC close: {e}"))?;
    progress("Installiere");
    let res = ip
        .install_with_callback(
            remote.clone(),
            None,
            |(pct, _)| async move {
                emit(json!({"event": "progress", "phase": "install", "progress": pct,
                            "message": format!("Installiere ({pct} %)")}));
            },
            (),
        )
        .await
        .map_err(|e| format!("Installation: {e}"));
    let _ = afc.remove(remote).await;
    res
}

async fn cmd_install(a: &Args) -> Res<Value> {
    let ipa = a.req("ipa")?.to_string();
    if a.get("rp").is_some() {
        let mut t = rp_tunnel(a).await?;
        let mut afc = AfcClient::connect_rsd(&mut t.handle, &mut t.handshake)
            .await
            .map_err(|e| format!("AFC (Tunnel): {e}"))?;
        let mut ip = InstallationProxyClient::connect_rsd(&mut t.handle, &mut t.handshake)
            .await
            .map_err(|e| format!("installation_proxy (Tunnel): {e}"))?;
        upload_and_install(&mut afc, &mut ip, &ipa).await?;
    } else {
        let provider = provider_from(a).await?;
        let mut afc = AfcClient::connect(&*provider).await.map_err(|e| format!("AFC: {e}"))?;
        let mut ip = InstallationProxyClient::connect(&*provider)
            .await
            .map_err(|e| format!("installation_proxy: {e}"))?;
        upload_and_install(&mut afc, &mut ip, &ipa).await?;
    }
    Ok(json!({"installed": true}))
}

fn cmd_discover(a: &Args) -> Res<Value> {
    use mdns_sd::{ServiceDaemon, ServiceEvent};
    let secs: u64 = a.get("timeout").and_then(|t| t.parse().ok()).unwrap_or(4);
    let daemon = ServiceDaemon::new().map_err(|e| format!("mDNS: {e}"))?;
    let types = [
        "_apple-mobdev2._tcp.local.",
        "_remotepairing._tcp.local.",
        "_remotepairing-manual-pairing._tcp.local.",
    ];
    let receivers: Vec<_> = types
        .iter()
        .filter_map(|t| daemon.browse(t).ok().map(|r| (*t, r)))
        .collect();
    let deadline = std::time::Instant::now() + Duration::from_secs(secs);
    let mut found: HashMap<String, Value> = HashMap::new();
    while std::time::Instant::now() < deadline {
        for (ty, rx) in &receivers {
            while let Ok(ev) = rx.recv_timeout(Duration::from_millis(100)) {
                if let ServiceEvent::ServiceResolved(s) = ev {
                    let mut v4: Vec<String> = s.get_addresses_v4().iter().map(|a| a.to_string()).collect();
                    v4.sort();
                    let all: Vec<String> = s.get_addresses().iter().map(|a| a.to_ip_addr().to_string()).collect();
                    let mut txt = serde_json::Map::new();
                    for k in ["identifier", "name", "model", "ver", "minVer"] {
                        if let Some(val) = s.get_property_val_str(k) {
                            txt.insert(k.into(), json!(val));
                        }
                    }
                    found.insert(
                        s.get_fullname().to_string(),
                        json!({
                            "type": ty.trim_end_matches(".local.").trim_start_matches('_').split('.').next().unwrap_or(""),
                            "fullname": s.get_fullname(),
                            "host": s.get_hostname(),
                            "port": s.get_port(),
                            "ipv4": v4,
                            "addresses": all,
                            "txt": txt,
                        }),
                    );
                }
            }
        }
    }
    let _ = daemon.shutdown();
    Ok(json!({"services": found.into_values().collect::<Vec<_>>()}))
}

#[tokio::main]
async fn main() {
    let args = match Args::parse() {
        Ok(a) => a,
        Err(e) => {
            emit(json!({"ok": false, "error": e}));
            std::process::exit(2);
        }
    };
    let result = match args.cmd.as_str() {
        "lockdown" => cmd_lockdown(&args).await,
        "rppair" => cmd_rppair(&args).await,
        "apps" => cmd_apps(&args).await,
        "watches" => cmd_watches(&args).await,
        "uninstall" => cmd_uninstall(&args).await,
        "push" => cmd_push(&args).await,
        "verify" => cmd_verify(&args).await,
        "rpverify" => cmd_rpverify(&args).await,
        "wifiaccept" => cmd_wifiaccept(&args).await,
        "atvpair" => cmd_atvpair(&args).await,
        "devinfo" => cmd_devinfo(&args).await,
        "install" => cmd_install(&args).await,
        "discover" => tokio::task::spawn_blocking(move || cmd_discover(&args))
            .await
            .unwrap_or_else(|e| Err(e.to_string())),
        "version" => Ok(json!({"version": env!("CARGO_PKG_VERSION")})),
        other => Err(format!("unknown command {other}")),
    };
    match result {
        Ok(mut v) => {
            v["ok"] = json!(true);
            emit(v);
        }
        Err(e) => {
            emit(json!({"ok": false, "error": e}));
            std::process::exit(1);
        }
    }
}
