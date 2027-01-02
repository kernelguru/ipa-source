// ipas-core — on-device core of the ipa-source iOS app (static library, C ABI).
//
// Same building blocks as helpers/ipas-pair (MIT-licensed `idevice` crate), but called in-process:
//   char *ipas_call(cmd, args_json, cb, ctx)  -> {"ok": true, ...} | {"ok": false, "error": "..."}
// Progress is reported through `cb` as JSON events ({"event": ...}).
//
// The iPhone talks to itself through the app's loopback VPN (packets to 10.7.0.1 are reflected back),
// so the device's own RemotePairing service looks like a computer on the network.
//
// Commands (args as JSON object):
//   accept      {job, name, timeout}            iOS 27+: listen as "pairable computer"; the app advertises
//                                               the service (event "advertise"), shows the PIN ("show_pin")
//   manualpair  {job, ip, port, host, timeout}  client-initiated RPPairing, PIN from the device (ipas_set_pin)
//   verify      CONN                            pair-verify with an RPPairing file
//   devinfo     CONN                            name, UDID, iOS version, model
//   apps        CONN                            user apps (bundle id, names, file sharing)
//   push        CONN + {bundle, path, data_b64} write a file into an app's Documents (house_arrest)
//   install     CONN + {job, ipa}               upload + install a signed IPA
//   sign        {ipa, out, key_der_b64, cert_der_b64, profile_b64, bundle_id?, options?}  sign with own certificate
//                                               (options: see helpers/ipas-tweak)
//   CONN = {ip, port, rp (path to RPPairing file), host}

use std::{
    collections::{HashMap, HashSet},
    ffi::{CStr, CString, c_char, c_void},
    path::PathBuf,
    sync::{Mutex, OnceLock},
    time::Duration,
};

mod rptunnel;
mod signing;

use base64::Engine;
use idevice::{
    RsdService,
    afc::{AfcClient, opcode::AfcFopenMode},
    house_arrest::HouseArrestClient,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    remote_pairing::{PairableHost, PairableHostInfo, RemotePairingClient, RpPairingFile, RpPairingSocket},
};
use serde_json::{Value, json};

const LABEL: &str = "ipa-source";
const HOUSE_ARREST_SHIM: &str = "com.apple.mobile.house_arrest.shim.remote";

type Res<T> = Result<T, String>;

// ------------------------------------------------------------------ plumbing

#[derive(Clone, Copy)]
struct Sink {
    cb: Option<extern "C" fn(*mut c_void, *const c_char)>,
    ctx: usize,
}

impl Sink {
    fn emit(&self, v: Value) {
        if let Some(cb) = self.cb {
            if let Ok(s) = CString::new(v.to_string()) {
                cb(self.ctx as *mut c_void, s.as_ptr());
            }
        }
    }
    fn progress(&self, msg: &str) {
        self.emit(json!({"event": "progress", "message": msg}));
    }
}

fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let _ = isideload::init();
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

fn pins() -> &'static Mutex<HashMap<String, String>> {
    static P: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    P.get_or_init(|| Mutex::new(HashMap::new()))
}

fn cancelled() -> &'static Mutex<HashSet<String>> {
    static C: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(HashSet::new()))
}

fn is_cancelled(job: &str) -> bool {
    !job.is_empty() && cancelled().lock().map(|s| s.contains(job)).unwrap_or(false)
}

async fn wait_cancel(job: String) {
    loop {
        if is_cancelled(&job) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
}

struct Args(serde_json::Map<String, Value>);

impl Args {
    fn get(&self, k: &str) -> Option<String> {
        match self.0.get(k)? {
            Value::String(s) if !s.is_empty() => Some(s.clone()),
            Value::Number(n) => Some(n.to_string()),
            Value::Bool(b) => Some(b.to_string()),
            _ => None,
        }
    }
    fn req(&self, k: &str) -> Res<String> {
        self.get(k).ok_or_else(|| format!("{k} fehlt"))
    }
    fn num(&self, k: &str, default: u64) -> u64 {
        self.get(k).and_then(|s| s.parse().ok()).unwrap_or(default)
    }
    fn job(&self) -> String {
        self.get("job").unwrap_or_default()
    }
}

fn b64(data: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(data)
}

fn unb64(s: &str) -> Res<Vec<u8>> {
    base64::engine::general_purpose::STANDARD.decode(s.trim()).map_err(|e| format!("Base64: {e}"))
}

fn tmp_path(suffix: &str) -> PathBuf {
    let n = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    std::env::temp_dir().join(format!("ipas-{n}{suffix}"))
}

// ------------------------------------------------------------------ C ABI

/// # Safety
/// `cmd` and `args_json` must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipas_call(
    cmd: *const c_char,
    args_json: *const c_char,
    cb: Option<extern "C" fn(*mut c_void, *const c_char)>,
    ctx: *mut c_void,
) -> *mut c_char {
    let cmd = unsafe { CStr::from_ptr(cmd) }.to_string_lossy().to_string();
    let raw = if args_json.is_null() { "{}".into() } else { unsafe { CStr::from_ptr(args_json) }.to_string_lossy().to_string() };
    let sink = Sink { cb, ctx: ctx as usize };
    let result = match serde_json::from_str::<Value>(&raw) {
        Ok(Value::Object(m)) => {
            let args = Args(m);
            let job = args.job();
            let r = runtime().block_on(dispatch(&cmd, &args, sink));
            if !job.is_empty() {
                if let Ok(mut c) = cancelled().lock() {
                    c.remove(&job);
                }
                if let Ok(mut p) = pins().lock() {
                    p.remove(&job);
                }
            }
            r
        }
        _ => Err("Argumente müssen ein JSON-Objekt sein".into()),
    };
    let out = match result {
        Ok(mut v) => {
            v["ok"] = json!(true);
            v
        }
        Err(e) => json!({"ok": false, "error": e}),
    };
    CString::new(out.to_string()).unwrap_or_default().into_raw()
}

/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipas_set_pin(job: *const c_char, pin: *const c_char) {
    let job = unsafe { CStr::from_ptr(job) }.to_string_lossy().to_string();
    let pin = unsafe { CStr::from_ptr(pin) }.to_string_lossy().to_string();
    if let Ok(mut p) = pins().lock() {
        p.insert(job, pin);
    }
}

/// # Safety
/// `job` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipas_cancel(job: *const c_char) {
    let job = unsafe { CStr::from_ptr(job) }.to_string_lossy().to_string();
    if let Ok(mut c) = cancelled().lock() {
        c.insert(job);
    }
}

/// # Safety
/// `s` must come from `ipas_call`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ipas_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

async fn dispatch(cmd: &str, a: &Args, s: Sink) -> Res<Value> {
    match cmd {
        "accept" => cmd_accept(a, s).await,
        "manualpair" => cmd_manualpair(a, s).await,
        "verify" => cmd_verify(a).await,
        "devinfo" => cmd_devinfo(a, s).await,
        "apps" => cmd_apps(a, s).await,
        "push" => cmd_push(a, s).await,
        "install" => cmd_install(a, s).await,
        "sign" => {
            let a2 = Args(a.0.clone());
            tokio::task::spawn_blocking(move || signing::sign(&a2, s)).await.map_err(|e| e.to_string())?
        }
        "ipainfo" => ipa_info(&a.req("ipa")?),
        "version" => Ok(json!({"version": env!("CARGO_PKG_VERSION")})),
        other => Err(format!("unbekannter Befehl {other}")),
    }
}

// ------------------------------------------------------------------ pairing

/// iOS 27+: the iPhone pairs with a "computer" it finds via Bonjour. We are that computer: listen here,
/// the app advertises `_remotepairing-pairable-host._tcp` with the TXT records we hand out, the user
/// picks "ipa-source" on the iPhone and types the PIN we show.
async fn cmd_accept(a: &Args, s: Sink) -> Res<Value> {
    let name = a.get("name").unwrap_or_else(|| "ipa-source".into());
    let timeout = a.num("timeout", 300);
    let job = a.job();
    let listener = tokio::net::TcpListener::bind(("0.0.0.0", 0)).await.map_err(|e| format!("Port: {e}"))?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();

    let info = PairableHostInfo::generate(name.clone(), "Mac17,7");
    let mut rpf = RpPairingFile::generate(&name);
    let ident = rpf.identifier.clone();
    let txt: serde_json::Map<String, Value> =
        info.mdns_txt_records(&ident).into_iter().map(|(k, v)| (k.to_string(), json!(v))).collect();
    s.emit(json!({"event": "advertise", "port": port, "service": ident, "txt": txt,
                  "message": format!("Am iPhone „{name}“ zum Koppeln wählen")}));

    let accept = async {
        let (stream, peer) = listener.accept().await.map_err(|e| format!("accept: {e}"))?;
        s.progress(&format!("iPhone verbunden ({})", peer.ip()));
        let mut host = PairableHost::new(RpPairingSocket::new_device(stream), info.clone());
        let dev = host
            .accept(&mut rpf, |pin| async move {
                s.emit(json!({"event": "show_pin", "pin": pin, "message": "Diese PIN am iPhone eingeben"}));
            })
            .await
            .map_err(|e| format!("Kopplung: {e:?}"))?;
        Ok::<_, String>((dev, peer))
    };
    let (dev, peer) = tokio::select! {
        r = tokio::time::timeout(Duration::from_secs(timeout), accept) =>
            r.map_err(|_| "Zeitüberschreitung – das iPhone hat sich nicht verbunden".to_string())??,
        _ = wait_cancel(job) => return Err("abgebrochen".into()),
    };
    let path = tmp_path(".rppairing");
    rpf.write_to_file(&path).await.map_err(|e| format!("speichern: {e}"))?;
    let bytes = tokio::fs::read(&path).await.map_err(|e| e.to_string())?;
    let _ = tokio::fs::remove_file(&path).await;
    Ok(json!({
        "rp_b64": b64(&bytes), "identifier": rpf.identifier,
        "udid": dev.remotepairing_udid, "name": dev.name, "model": dev.model, "ip": peer.ip().to_string(),
    }))
}

async fn tcp(ip: &str, port: u16) -> Res<tokio::net::TcpStream> {
    let addr = rptunnel::sock(ip, port)?;
    tokio::time::timeout(Duration::from_secs(8), tokio::net::TcpStream::connect(addr))
        .await
        .map_err(|_| format!("Zeitüberschreitung ({addr}) – VPN in ipa-source an?"))?
        .map_err(|e| format!("connect {addr}: {e}"))
}

async fn wait_pin(job: String, timeout: u64, s: Sink) -> String {
    s.emit(json!({"event": "need_pin", "message": "PIN eingeben, die das Gerät zeigt"}));
    let deadline = tokio::time::Instant::now() + Duration::from_secs(timeout);
    while tokio::time::Instant::now() < deadline && !is_cancelled(&job) {
        if let Some(pin) = pins().lock().ok().and_then(|mut p| p.remove(&job)) {
            if !pin.trim().is_empty() {
                return pin.trim().to_string();
            }
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    "000000".into()
}

/// Client-initiated RPPairing (the device shows the PIN): Apple TV, or an iPhone offering manual pairing.
async fn cmd_manualpair(a: &Args, s: Sink) -> Res<Value> {
    let host = a.get("host").unwrap_or_else(|| LABEL.into());
    let job = a.job();
    let timeout = a.num("timeout", 180);
    let port: u16 = a.req("port")?.parse().map_err(|_| "port ungültig")?;
    let stream = tcp(&a.req("ip")?, port).await?;
    s.progress("Verbunden – das Gerät zeigt gleich eine PIN");
    let mut rpf = RpPairingFile::generate(&host);
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), &host);
    let (j, sk) = (job.clone(), s);
    let cb = move || wait_pin(j.clone(), timeout, sk);
    tokio::select! {
        r = client.connect(&mut rpf, cb) => r.map_err(|e| format!("Kopplung: {e:?}"))?,
        _ = wait_cancel(job) => return Err("abgebrochen".into()),
    }
    let path = tmp_path(".rppairing");
    rpf.write_to_file(&path).await.map_err(|e| format!("speichern: {e}"))?;
    let bytes = tokio::fs::read(&path).await.map_err(|e| e.to_string())?;
    let _ = tokio::fs::remove_file(&path).await;
    Ok(json!({"rp_b64": b64(&bytes), "identifier": rpf.identifier}))
}

// ------------------------------------------------------------------ tunnel services

struct Conn {
    ip: String,
    port: u16,
    rp: String,
    host: String,
}

fn conn(a: &Args) -> Res<Conn> {
    Ok(Conn {
        ip: a.get("ip").unwrap_or_else(|| "10.7.0.1".into()),
        port: a.req("port")?.parse().map_err(|_| "port ungültig")?,
        rp: a.req("rp")?,
        host: a.get("host").unwrap_or_else(|| LABEL.into()),
    })
}

async fn tunnel(c: &Conn, s: Sink) -> Res<rptunnel::RpTunnel> {
    s.progress("Verbinde mit dem iPhone (Tunnel)");
    rptunnel::open(rptunnel::sock(&c.ip, c.port)?, &c.rp, &c.host).await
}

async fn cmd_verify(a: &Args) -> Res<Value> {
    let c = conn(a)?;
    let mut rpf = RpPairingFile::read_from_file(&c.rp).await.map_err(|e| format!("RPPairing-Datei: {e}"))?;
    let stream = tcp(&c.ip, c.port).await?;
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), &c.host);
    client.attempt_pair_verify().await.map_err(|e| format!("Handshake: {e}"))?;
    client.validate_pairing(&mut rpf).await.map_err(|e| format!("Pair-Verify: {e:?}"))?;
    Ok(json!({"valid": true}))
}

async fn cmd_devinfo(a: &Args, s: Sink) -> Res<Value> {
    let mut t = tunnel(&conn(a)?, s).await?;
    let mut ld = LockdownClient::connect_rsd(&mut t.handle, &mut t.handshake)
        .await
        .map_err(|e| format!("lockdown (Tunnel): {e}"))?;
    let mut info = serde_json::Map::new();
    for key in ["DeviceName", "ProductVersion", "ProductType", "UniqueDeviceID", "BuildVersion"] {
        if let Ok(v) = ld.get_value(Some(key), None).await {
            if let Some(st) = v.as_string() {
                info.insert(key.into(), json!(st));
            }
        }
    }
    Ok(json!({"device": info}))
}

async fn cmd_apps(a: &Args, s: Sink) -> Res<Value> {
    let mut t = tunnel(&conn(a)?, s).await?;
    let mut ip = InstallationProxyClient::connect_rsd(&mut t.handle, &mut t.handshake)
        .await
        .map_err(|e| format!("installation_proxy (Tunnel): {e}"))?;
    let apps = ip.get_apps(Some("User"), None).await.map_err(|e| format!("App-Liste: {e}"))?;
    let st = |d: &plist::Dictionary, k: &str| d.get(k).and_then(|v| v.as_string()).unwrap_or("").to_string();
    let list: Vec<Value> = apps
        .into_iter()
        .filter_map(|(bid, v)| {
            v.as_dictionary().map(|d| {
                json!({
                    "bundle_id": bid, "name": st(d, "CFBundleDisplayName"), "bundle_name": st(d, "CFBundleName"),
                    "version": st(d, "CFBundleShortVersionString"), "build": st(d, "CFBundleVersion"),
                    "file_sharing": d.get("UIFileSharingEnabled").and_then(|v| v.as_boolean()).unwrap_or(false),
                })
            })
        })
        .collect();
    Ok(json!({"apps": list}))
}

async fn afc_write(afc: &mut AfcClient, path: &str, bytes: &[u8]) -> Res<()> {
    let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
    let mut cur = String::new();
    for p in &parts[..parts.len().saturating_sub(1)] {
        cur.push('/');
        cur.push_str(p);
        let _ = afc.mk_dir(cur.clone()).await;
    }
    let mut f = afc.open(path.to_string(), AfcFopenMode::WrOnly).await.map_err(|e| format!("open {path}: {e}"))?;
    f.write_entire(bytes).await.map_err(|e| format!("write {path}: {e}"))?;
    f.close().await.map_err(|e| format!("close: {e}"))?;
    Ok(())
}

async fn cmd_push(a: &Args, s: Sink) -> Res<Value> {
    let bundle = a.req("bundle")?;
    let rel = a.req("path")?.trim_start_matches('/').to_string();
    let bytes = unb64(&a.req("data_b64")?)?;
    let target = format!("/Documents/{rel}");
    let mut t = tunnel(&conn(a)?, s).await?;
    s.progress("Öffne Documents der App");
    let ha = HouseArrestClient::new(t.shim(HOUSE_ARREST_SHIM, LABEL).await?);
    let first = match ha.vend_documents(bundle.clone()).await {
        Ok(mut afc) => match afc_write(&mut afc, &target, &bytes).await {
            Ok(()) => return Ok(json!({"path": target, "via": "documents"})),
            Err(e) => e,
        },
        Err(e) => format!("VendDocuments: {e}"),
    };
    let ha = HouseArrestClient::new(t.shim(HOUSE_ARREST_SHIM, LABEL).await?);
    let mut afc = ha.vend_container(bundle).await.map_err(|e| format!("{first}; VendContainer: {e}"))?;
    afc_write(&mut afc, &target, &bytes).await.map_err(|e| format!("{first}; {e}"))?;
    Ok(json!({"path": target, "via": "container"}))
}

/// Where the IPA comes from: a file, or a pipe the app fills while it downloads.
struct IpaSource {
    file: tokio::fs::File,
    total: u64,
    done: u64,
    live: bool,
}

impl IpaSource {
    /// Takes ownership of `fd`, so it is closed on every way out.
    async fn open(a: &Args) -> Res<Self> {
        if let Some(fd) = a.get("fd") {
            use std::os::fd::FromRawFd;
            let fd: i32 = fd.parse().ok().filter(|f| *f > 2).ok_or("fd ungültig")?;
            let file = unsafe { std::fs::File::from_raw_fd(fd) };
            let total = a.num("size", 0);
            if total == 0 {
                return Err("size fehlt".into());
            }
            return Ok(Self { file: tokio::fs::File::from_std(file), total, done: 0, live: true });
        }
        let file = tokio::fs::File::open(a.req("ipa")?).await.map_err(|e| format!("IPA: {e}"))?;
        let total = file.metadata().await.map_err(|e| format!("IPA: {e}"))?.len();
        Ok(Self { file, total, done: 0, live: false })
    }

    /// Fills `buf` (a pipe only gives some KB at a time, and every AFC write waits for an answer).
    /// Returns less only at the end, then 0. An IPA that ends early is an error: it must never be installed.
    async fn next(&mut self, buf: &mut [u8], job: &str) -> Res<usize> {
        use tokio::io::AsyncReadExt;
        let file = &mut self.file;
        let fill = async {
            let mut n = 0;
            while n < buf.len() {
                match file.read(&mut buf[n..]).await.map_err(|e| format!("IPA lesen: {e}"))? {
                    0 => break,
                    k => n += k,
                }
            }
            Ok::<usize, String>(n)
        };
        let n = tokio::select! {
            r = fill => r?,
            _ = wait_cancel(job.to_string()) => return Err("abgebrochen".into()),
        };
        self.done += n as u64;
        if (n == 0 && self.done < self.total) || self.done > self.total {
            return Err(format!("Die IPA ist unvollständig angekommen ({} von {} Bytes)", self.done, self.total));
        }
        Ok(n)
    }
}

async fn copy_ipa(src: &mut IpaSource, afc: &mut AfcClient, remote: &str, job: &str, s: Sink) -> Res<String> {
    let mut f = afc.open(remote.to_string(), AfcFopenMode::WrOnly).await.map_err(|e| format!("AFC open: {e}"))?;
    let mut buf = vec![0u8; 1 << 20];
    let mut last = 101u64;
    let start = std::time::Instant::now();
    let (mut reading, mut writing) = (Duration::ZERO, Duration::ZERO);
    let rate = |t: Duration, n: u64| n as f64 / 1e6 / t.as_secs_f64().max(0.001);
    loop {
        let t = std::time::Instant::now();
        let n = match src.next(&mut buf, job).await {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) => {
                let _ = f.close().await;
                return Err(e);
            }
        };
        reading += t.elapsed();
        let t = std::time::Instant::now();
        f.write_entire(&buf[..n]).await.map_err(|e| format!("Übertragen: {e}"))?;
        writing += t.elapsed();
        let pct = src.done * 100 / src.total;
        if pct != last {
            last = pct;
            let what = if src.live { "Lade direkt in den Installationsordner" } else { "Übertrage" };
            s.emit(json!({"event": "progress", "phase": "upload", "progress": pct, "message": format!("{what} ({pct} %, {:.0} MB/s)", rate(start.elapsed(), src.done))}));
        }
    }
    f.close().await.map_err(|e| format!("AFC close: {e}"))?;
    // which side was slow: waiting for the download, or writing through the tunnel?
    Ok(format!("{:.0} MB mit {:.0} MB/s übertragen ({} {:.0} s, Schreiben {:.0} s)", src.done as f64 / 1e6,
               rate(start.elapsed(), src.done), if src.live { "Warten auf Download" } else { "Lesen" },
               reading.as_secs_f64(), writing.as_secs_f64()))
}

async fn cmd_install(a: &Args, s: Sink) -> Res<Value> {
    let mut src = IpaSource::open(a).await?;      // first: owns the pipe from here on
    let job = a.job();
    let mut t = tunnel(&conn(a)?, s).await?;
    let mut afc = AfcClient::connect_rsd(&mut t.handle, &mut t.handshake)
        .await
        .map_err(|e| format!("AFC (Tunnel): {e}"))?;
    let mut ip = InstallationProxyClient::connect_rsd(&mut t.handle, &mut t.handshake)
        .await
        .map_err(|e| format!("installation_proxy (Tunnel): {e}"))?;

    let _ = afc.mk_dir("/PublicStaging".to_string()).await;
    let remote = "/PublicStaging/ipa-source-app.ipa".to_string();
    let stats = match copy_ipa(&mut src, &mut afc, &remote, &job, s).await {
        Ok(t) => t,
        Err(e) => {
            drop(src);
            let _ = afc.remove(remote).await;
            return Err(e);
        }
    };
    s.progress("Installiere");
    let res = ip
        .install_with_callback(
            remote.clone(),
            None,
            |(pct, _)| async move {
                s.emit(json!({"event": "progress", "phase": "install", "progress": pct,
                              "message": format!("Installiere ({pct} %)")}));
            },
            (),
        )
        .await
        .map_err(|e| format!("Installation: {e}"));
    let _ = afc.remove(remote).await;
    res.map(|_| json!({"installed": true, "stats": stats}))
}

// helpers for signing.rs
pub(crate) fn args_req(a: &Args, k: &str) -> Res<String> {
    a.req(k)
}
pub(crate) fn args_json(a: &Args, k: &str) -> Value {
    a.0.get(k).cloned().unwrap_or(Value::Null)
}
pub(crate) fn args_get(a: &Args, k: &str) -> Option<String> {
    a.get(k)
}
pub(crate) fn decode_b64(s: &str) -> Res<Vec<u8>> {
    unb64(s)
}
pub(crate) fn temp(suffix: &str) -> PathBuf {
    tmp_path(suffix)
}

/// Bundle-ID, Version und Name aus Payload/*.app/Info.plist.
fn ipa_info(path: &str) -> Res<Value> {
    use std::io::Read;
    let f = std::fs::File::open(path).map_err(|e| format!("IPA: {e}"))?;
    let mut z = zip::ZipArchive::new(f).map_err(|e| format!("IPA: {e}"))?;
    let name = (0..z.len())
        .filter_map(|i| z.by_index(i).ok().map(|e| e.name().to_string()))
        .find(|n| {
            let p: Vec<&str> = n.split('/').collect();
            p.len() == 3 && p[0] == "Payload" && p[1].ends_with(".app") && p[2] == "Info.plist"
        })
        .ok_or("keine App in der IPA")?;
    let mut buf = Vec::new();
    z.by_name(&name).map_err(|e| e.to_string())?.read_to_end(&mut buf).map_err(|e| e.to_string())?;
    let d = plist::Value::from_reader(std::io::Cursor::new(buf))
        .map_err(|e| format!("Info.plist: {e}"))?
        .into_dictionary()
        .ok_or("Info.plist ist kein Dictionary")?;
    let g = |k: &str| d.get(k).and_then(|v| v.as_string()).unwrap_or("").to_string();
    Ok(json!({"bundle_id": g("CFBundleIdentifier"), "version": g("CFBundleShortVersionString"),
              "name": if g("CFBundleDisplayName").is_empty() { g("CFBundleName") } else { g("CFBundleDisplayName") }}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::os::fd::IntoRawFd;

    fn piped(size: usize, send: usize, job: &str) -> Res<Vec<u8>> {
        let (r, mut w) = std::io::pipe().unwrap();
        let a = Args(json!({"fd": r.into_raw_fd(), "size": size}).as_object().unwrap().clone());
        let t = std::thread::spawn(move || {
            let data: Vec<u8> = (0..send).map(|i| (i * 7 % 251) as u8).collect();
            let _ = w.write_all(&data);
        });
        let out = runtime().block_on(async {
            let mut src = IpaSource::open(&a).await?;
            let (mut buf, mut out) = (vec![0u8; 1 << 16], vec![]);
            loop {
                match src.next(&mut buf, job).await? {
                    0 => return Ok(out),
                    n => out.extend_from_slice(&buf[..n]),
                }
            }
        });
        t.join().unwrap();
        out
    }

    #[test]
    fn pipe_source() {
        let want: Vec<u8> = (0..3_000_000).map(|i| (i * 7 % 251) as u8).collect();
        assert!(piped(3_000_000, 3_000_000, "") == Ok(want));
        // full buffers, however small the pieces in the pipe are
        let (r, w) = std::io::pipe().unwrap();
        let a = Args(json!({"fd": r.into_raw_fd(), "size": 1_500_000}).as_object().unwrap().clone());
        let t = std::thread::spawn(move || (0..1500).for_each(|_| { let _ = (&w).write_all(&[1; 1000]); }));
        runtime().block_on(async {
            let (mut src, mut buf) = (IpaSource::open(&a).await.unwrap(), vec![0u8; 1 << 20]);
            assert_eq!(src.next(&mut buf, "").await, Ok(1 << 20));
            assert_eq!(src.next(&mut buf, "").await, Ok(1_500_000 - (1 << 20)));
            assert_eq!(src.next(&mut buf, "").await, Ok(0));
        });
        t.join().unwrap();
        assert!(piped(3_000_000, 2_999_999, "").unwrap_err().contains("unvollständig"));
        assert!(piped(1000, 2000, "").unwrap_err().contains("unvollständig"));
    }

    #[test]
    fn pipe_cancel_while_waiting() {
        let (r, w) = std::io::pipe().unwrap();
        let a = Args(json!({"fd": r.into_raw_fd(), "size": 10}).as_object().unwrap().clone());
        cancelled().lock().unwrap().insert("stop".into());
        let t = std::time::Instant::now();
        let e = runtime().block_on(async { IpaSource::open(&a).await?.next(&mut [0u8; 8], "stop").await });
        assert_eq!(e, Err("abgebrochen".into()));
        assert!(t.elapsed().as_secs() < 3);
        drop(w);
    }
}
