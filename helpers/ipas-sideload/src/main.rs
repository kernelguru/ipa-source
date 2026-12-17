// ipas-sideload — Apple-ID sideloading helper for ipa-source.
//
// Thin CLI around the MIT-licensed `isideload` crate: Apple-ID login (with
// 2FA), free developer account (certificate, device, App IDs, profiles),
// signing and installing over USB or Wi-Fi (lockdown pairing file).
//
// Protocol like ipas-pair: progress as JSON lines ({"event": ...}), exactly one
// final line ({"ok": true, ...} or {"ok": false, "error": "..."}).
// The Apple-ID password is read from the environment (IPAS_APPLE_PASSWORD).
// Interactive answers (2FA) are exchanged through a file (--answer-file):
// the helper emits {"event": "2fa", ...} and waits until the file appears.
//
// Commands:
//   login   --email E --anisette URL --state DIR --answer-file F
//   install --email E --anisette URL --state DIR --answer-file F --ipa PATH CONN
//           [--embed-pairing FILE] [--machine NAME] [--register-all]
//           CONN = --udid U                      USB (usbmuxd)
//                | --ip IP --pairing FILE         Wi-Fi, lockdown pairing file
//                | --ip IP --port N --rp FILE --host NAME --device-udid U [--device-name N]
//                                                 Wi-Fi tunnel with an RPPairing file
//   certs   --email E --anisette URL --state DIR --answer-file F      list development certificates
//   revoke  … --serial S[,S2]                                         revoke certificates
//   (all) [--platform tvos]                for an Apple TV
//   sign    --email E --anisette URL --state DIR --answer-file F --ipa PATH --out FILE.ipa
//           --device-udid U [--device-name N]    sign only (for installing via Safari)

mod rptunnel;

use std::{collections::HashMap, io::Write, net::IpAddr, path::{Path, PathBuf}, str::FromStr, time::Duration};

use idevice::{
    pairing_file::PairingFile,
    provider::{IdeviceProvider, TcpProvider},
    usbmuxd::UsbmuxdAddr,
};
use isideload::{
    anisette::{AnisetteClientInfo, remote_v3::RemoteV3AnisetteProvider},
    auth::apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
    dev::{
        certificates::{CertificatesApi, DevelopmentCertificate},
        developer_session::DeveloperSession,
        device_type::DeveloperDeviceType,
        devices::DevicesApi,
        teams::TeamsApi,
    },
    sideload::{
        SideloaderBuilder, TeamSelection,
        builder::{ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior},
    },
    util::{callbacks::ExtensionsBehaviorCallbackBox, device::IdeviceInfo, fs_storage::FsStorage},
};
use serde_json::{Value, json};

const LABEL: &str = "ipa-source";

// Apple has rejected the Android identity that anisette-v3-server reports since
// Oct 2026 (GrandSlam -80045 / 401 on finishMachineProvisioning). Present a Mac,
// like iloader/isideload do since Dec 2026. Overridable without a new build via
// IPAS_CLIENT_INFO / IPAS_USER_AGENT.
const MAC_CLIENT_INFO: &str = "<MacBookPro17,1> <Mac OS X;27.2.1;26B131> <com.apple.AuthKit/1 (com.apple.akd/1.0)>";
const MAC_USER_AGENT: &str = "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0";
// state provisioned with another identity must not be reused (Apple answers -22410)
const ANISETTE_STATE_DIR: &str = "anisette-mac";

type Res<T> = Result<T, String>;

fn emit(v: Value) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{v}");
    let _ = out.flush();
}

fn progress(msg: &str) {
    emit(json!({"event": "progress", "message": msg}));
}

fn err<E: std::fmt::Display>(ctx: &str) -> impl Fn(E) -> String + '_ {
    move |e| format!("{ctx}: {e}")
}

struct Args {
    cmd: String,
    flags: HashMap<String, String>,
}

impl Args {
    fn parse() -> Res<Self> {
        let mut it = std::env::args().skip(1);
        let cmd = it.next().ok_or("no command given")?;
        let rest: Vec<String> = it.collect();
        let mut flags = HashMap::new();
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
}

/// Waits for the answer file written by the web UI, returns its content and removes it.
async fn wait_answer(path: &str, timeout: u64) -> Option<String> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(timeout);
    while tokio::time::Instant::now() < deadline {
        if let Ok(s) = tokio::fs::read_to_string(path).await {
            let s = s.trim().to_string();
            if !s.is_empty() {
                let _ = tokio::fs::remove_file(path).await;
                return Some(s);
            }
        }
        tokio::time::sleep(Duration::from_millis(400)).await;
    }
    None
}

async fn login(a: &Args) -> Res<AppleAccount> {
    let email = a.req("email")?.to_string();
    let password = std::env::var("IPAS_APPLE_PASSWORD").map_err(|_| "IPAS_APPLE_PASSWORD not set".to_string())?;
    let url = a.req("anisette")?;
    let state = PathBuf::from(a.req("state")?);
    let answer = a.req("answer-file")?.to_string();

    let client_info = AnisetteClientInfo {
        client_info: std::env::var("IPAS_CLIENT_INFO").unwrap_or_else(|_| MAC_CLIENT_INFO.into()),
        user_agent: std::env::var("IPAS_USER_AGENT").unwrap_or_else(|_| MAC_USER_AGENT.into()),
    };
    let anisette = RemoteV3AnisetteProvider::new(
        url,
        Box::new(FsStorage::new(state.join(ANISETTE_STATE_DIR))),
        "0".into(),
    )
    .map_err(err("Anisette"))?
    .set_serial_number(LABEL.to_string())
    .set_client_info_override(Some(client_info));

    let tfa = move |p: TwoFactorCallbackParams| {
        let answer = answer.clone();
        async move {
            let numbers: Vec<Value> = p
                .numbers
                .iter()
                .map(|n| json!({"id": n.id, "number": n.number_with_dial_code}))
                .collect();
            emit(json!({
                "event": "2fa",
                "message": if p.sms { "Code per SMS eingeben" } else { "Code von deinen Apple-Geräten eingeben" },
                "sms": p.sms, "unknown": p.unknown, "last_error": p.last_error,
                "numbers": numbers, "selected": p.selected_number_id,
            }));
            let resp = match wait_answer(&answer, 600).await {
                None => TwoFactorCallbackResponse::Abort,
                Some(s) if s == "abort" => TwoFactorCallbackResponse::Abort,
                Some(s) if s == "devices" => TwoFactorCallbackResponse::SendToDevices,
                Some(s) if s == "resend" => TwoFactorCallbackResponse::ResendCode,
                Some(s) if s.starts_with("sms:") => {
                    TwoFactorCallbackResponse::SendSms(s[4..].trim().parse().unwrap_or(1))
                }
                Some(s) => TwoFactorCallbackResponse::SubmitCode(s.trim_start_matches("code:").trim().to_string()),
            };
            Ok::<TwoFactorCallbackResponse, rootcause::Report>(resp)
        }
    };

    progress("Melde bei Apple an");
    AppleAccount::builder(&email)
        .anisette_provider(anisette)
        .login(&password, tfa)
        .await
        .map_err(|e| format!("Anmeldung fehlgeschlagen: {e}"))
}

async fn cmd_login(a: &Args) -> Res<Value> {
    let mut account = login(a).await?;
    let name = account.get_name().map(|(f, l)| format!("{f} {l}")).unwrap_or_default();
    progress("Öffne Entwicklerkonto");
    let mut dev = DeveloperSession::from_account(&mut account)
        .await
        .map_err(err("Entwicklerkonto"))?;
    let teams = dev.list_teams().await.map_err(err("Teams"))?;
    let teams: Vec<Value> = teams
        .iter()
        .map(|t| json!({"id": t.team_id, "name": t.name, "type": t.r#type}))
        .collect();
    Ok(json!({"name": name.trim(), "teams": teams}))
}

async fn dev_and_team(a: &Args) -> Res<(DeveloperSession, isideload::dev::teams::DeveloperTeam)> {
    let mut account = login(a).await?;
    let mut dev = DeveloperSession::from_account(&mut account)
        .await
        .map_err(err("Entwicklerkonto"))?;
    let team = dev
        .list_teams()
        .await
        .map_err(err("Teams"))?
        .into_iter()
        .next()
        .ok_or("Kein Team im Entwicklerkonto")?;
    Ok((dev, team))
}

async fn cmd_certs(a: &Args) -> Res<Value> {
    let (mut dev, team) = dev_and_team(a).await?;
    let certs = dev
        .list_all_development_certs(&team, DeveloperDeviceType::Ios)
        .await
        .map_err(err("Zertifikate"))?;
    let list: Vec<Value> = certs
        .iter()
        .map(|c| {
            json!({
                "serial": c.serial_number, "name": c.name, "machine_name": c.machine_name,
                "machine_id": c.machine_id, "status": c.status,
                "expires": c.expiration_date.map(|d| d.to_xml_format()),
                "platform": c.certificate_platform,
            })
        })
        .collect();
    Ok(json!({"certs": list, "team_id": team.team_id}))
}

async fn cmd_revoke(a: &Args) -> Res<Value> {
    let serials: Vec<String> = a.req("serial")?.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
    let (mut dev, team) = dev_and_team(a).await?;
    for s in &serials {
        progress(&format!("Widerrufe Zertifikat {s}"));
        dev.revoke_development_cert(&team, s, DeveloperDeviceType::Ios)
            .await
            .map_err(|e| format!("Widerrufen von {s} fehlgeschlagen: {e}"))?;
    }
    Ok(json!({"revoked": serials}))
}

fn read_bundle_id(app_dir: &std::path::Path) -> String {
    plist::Value::from_file(app_dir.join("Info.plist"))
        .ok()
        .and_then(|v| {
            v.as_dictionary()
                .and_then(|d| d.get("CFBundleIdentifier"))
                .and_then(|v| v.as_string())
                .map(|s| s.to_string())
        })
        .unwrap_or_default()
}

struct Signed {
    app: PathBuf,
    special: Option<String>,
    team_id: String,
    team: String,
    bundle_id: String,
}

/// Login, register the device, sign. Shared by all install paths and `sign`.
async fn sign_for(a: &Args, udid: &str, device_name: &str) -> Res<Signed> {
    let ipa = PathBuf::from(a.req("ipa")?);
    let embed = match a.get("embed-pairing") {
        Some(p) => Some(tokio::fs::read(p).await.map_err(err("Pairing-Datei"))?),
        None => None,
    };
    let machine = a.get("machine").unwrap_or(LABEL).to_string();
    let email = a.req("email")?.to_string();
    let state = PathBuf::from(a.req("state")?);

    let mut account = login(a).await?;
    let dev = DeveloperSession::from_account(&mut account)
        .await
        .map_err(err("Entwicklerkonto"))?;

    // Full certificate slots: only ever revoke certificates this server created itself,
    // never the one SideStore or another computer uses.
    let mine = machine.clone();
    let max_certs = move |certs: Vec<DevelopmentCertificate>| {
        let mine = mine.clone();
        async move {
            let own: Vec<String> = certs
                .iter()
                .filter(|c| c.machine_name.as_deref() == Some(mine.as_str()))
                .filter_map(|c| c.serial_number.clone())
                .collect();
            if own.is_empty() {
                let names: Vec<String> = certs
                    .iter()
                    .map(|c| c.machine_name.clone().unwrap_or_else(|| "?".into()))
                    .collect();
                return Err::<Option<Vec<String>>, rootcause::Report>(rootcause::report!(
                    "Alle Zertifikatsplätze belegt ({}) – unter „Zertifikate“ beim Apple-Account eines widerrufen",
                    names.join(", ")
                ));
            }
            emit(json!({"event": "progress", "message": "Erneuere eigenes Entwicklerzertifikat"}));
            Ok::<Option<Vec<String>>, rootcause::Report>(Some(own))
        }
    };

    let behavior = if a.flags.contains_key("register-all") {
        ExtensionsBehavior::RegisterAll
    } else {
        ExtensionsBehavior::ReuseMain // saves App IDs (free accounts: 10 per week)
    };
    let mut sideloader = SideloaderBuilder::<_, ExtensionsBehaviorCallbackBox>::new(dev, email)
        .team_selection(TeamSelection::First)
        .max_certs_behavior(MaxCertsBehavior::Prompt(max_certs))
        .extensions_behavior(ExtensionsBehaviorSelection::Fixed(behavior))
        .storage(Box::new(FsStorage::new(state.join("sideload"))))
        .machine_name(machine)
        .build();

    let team = sideloader.get_team().await.map_err(err("Team"))?;
    progress("Registriere iPhone im Entwicklerkonto");
    sideloader
        .get_dev_session()
        .ensure_device_registered(&team, device_name, udid, None)
        .await
        .map_err(err("Gerät registrieren"))?;

    progress("Signiere App");
    let sign_cb = |p: f32| async move {
        emit(json!({"event": "progress", "phase": "sign", "progress": (p * 100.0).round() as u32,
                    "message": "Signiere App"}));
    };
    let (signed, special) = sideloader
        .sign_app(ipa, Some(team.clone()), true, Some(sign_cb), embed.as_deref(), Some(&udid.to_string()))
        .await
        .map_err(|e| format!("Signieren fehlgeschlagen: {e}"))?;
    let bundle_id = read_bundle_id(&signed);
    Ok(Signed {
        app: signed,
        special: special.map(|s| s.to_string()),
        team_id: team.team_id.clone(),
        team: team.name.clone().unwrap_or_default(),
        bundle_id,
    })
}

fn install_progress() -> impl Fn(u64) + Send + Sync {
    let last = std::sync::Mutex::new(u64::MAX);
    move |pct| {
        let mut l = last.lock().unwrap();
        if pct != *l {
            *l = pct;
            emit(json!({"event": "progress", "phase": "install", "progress": pct,
                        "message": format!("Installiere ({pct} %)")}));
        }
    }
}

fn result(s: &Signed, udid: &str, device: &str) -> Value {
    json!({
        "udid": udid, "device": device, "bundle_id": s.bundle_id,
        "team_id": s.team_id, "team": s.team, "special": s.special,
    })
}

async fn do_install<P: IdeviceProvider>(a: &Args, provider: &P) -> Res<Value> {
    progress("Verbinde mit dem iPhone");
    let info = IdeviceInfo::from_device(provider).await.map_err(err("iPhone nicht erreichbar"))?;
    let s = sign_for(a, &info.udid, &info.name).await?;
    progress("Übertrage aufs iPhone");
    isideload::sideload::install::install_app(provider, &s.app, install_progress())
        .await
        .map_err(|e| format!("Installation fehlgeschlagen: {e}"))?;
    let _ = std::fs::remove_dir_all(&s.app);
    Ok(result(&s, &info.udid, &info.name))
}

async fn do_install_rp(a: &Args) -> Res<Value> {
    let udid = a.req("device-udid")?.to_string();
    let name = a.get("device-name").unwrap_or("iPhone").to_string();
    let port: u16 = a.req("port")?.parse().map_err(|_| "invalid --port".to_string())?;
    let addr = rptunnel::sock(a.req("ip")?, port)?;
    // check the tunnel before spending a sign run on an unreachable device
    progress("Baue WLAN-Tunnel auf (RPPairing)");
    drop(rptunnel::open(addr, a.req("rp")?, a.req("host")?).await?);
    let s = sign_for(a, &udid, &name).await?;
    progress("Baue WLAN-Tunnel auf (RPPairing)");
    let mut t = rptunnel::open(addr, a.req("rp")?, a.req("host")?).await?;
    progress("Übertrage aufs iPhone");
    isideload::sideload::install::install_app_rsd(&mut t.handle, &mut t.handshake, &s.app, install_progress())
        .await
        .map_err(|e| format!("Installation fehlgeschlagen: {e}"))?;
    let _ = std::fs::remove_dir_all(&s.app);
    Ok(result(&s, &udid, &name))
}

/// Pack a signed .app directory into an IPA (Payload/<name>.app/...), stored without compression.
fn pack_ipa(app: &Path, out: &Path) -> Res<u64> {
    use std::io::copy;
    let file = std::fs::File::create(out).map_err(err("IPA anlegen"))?;
    let mut zip = zip::ZipWriter::new(file);
    let base = app.parent().unwrap_or(Path::new("."));
    let stored = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Stored)
        .large_file(true);
    let mut stack = vec![app.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let rel = dir.strip_prefix(base).map_err(|e| e.to_string())?;
        zip.add_directory(format!("Payload/{}/", rel.to_string_lossy()), stored.unix_permissions(0o755))
            .map_err(err("IPA"))?;
        for entry in std::fs::read_dir(&dir).map_err(err("IPA"))? {
            let p = entry.map_err(err("IPA"))?.path();
            let meta = std::fs::symlink_metadata(&p).map_err(err("IPA"))?;
            let rel = p.strip_prefix(base).map_err(|e| e.to_string())?.to_string_lossy().to_string();
            if meta.is_dir() {
                stack.push(p);
            } else if meta.file_type().is_symlink() {
                let target = std::fs::read_link(&p).map_err(err("IPA"))?;
                zip.add_symlink(format!("Payload/{rel}"), target.to_string_lossy(), stored)
                    .map_err(err("IPA"))?;
            } else {
                use std::os::unix::fs::PermissionsExt;
                let mode = meta.permissions().mode() & 0o777;
                zip.start_file(format!("Payload/{rel}"), stored.unix_permissions(mode))
                    .map_err(err("IPA"))?;
                copy(&mut std::fs::File::open(&p).map_err(err("IPA"))?, &mut zip).map_err(err("IPA"))?;
            }
        }
    }
    zip.finish().map_err(err("IPA"))?;
    Ok(std::fs::metadata(out).map(|m| m.len()).unwrap_or(0))
}

async fn cmd_sign(a: &Args) -> Res<Value> {
    let udid = a.req("device-udid")?.to_string();
    let name = a.get("device-name").unwrap_or("iPhone").to_string();
    let out = PathBuf::from(a.req("out")?);
    let s = sign_for(a, &udid, &name).await?;
    progress("Packe signierte IPA");
    let app = s.app.clone();
    let out2 = out.clone();
    let size = tokio::task::spawn_blocking(move || pack_ipa(&app, &out2))
        .await
        .map_err(|e| e.to_string())??;
    let _ = std::fs::remove_dir_all(&s.app);
    let mut v = result(&s, &udid, &name);
    v["size"] = json!(size);
    Ok(v)
}

async fn cmd_install(a: &Args) -> Res<Value> {
    if a.get("rp").is_some() {
        return do_install_rp(a).await;
    }
    if let Some(udid) = a.get("udid") {
        let addr = UsbmuxdAddr::from_env_var().map_err(err("USBMUXD_SOCKET_ADDRESS"))?;
        let mut mux = addr.connect(0).await.map_err(err("usbmuxd nicht erreichbar"))?;
        let dev = mux.get_device(udid).await.map_err(err("iPhone nicht per USB gefunden"))?;
        let provider = dev.to_provider(addr, LABEL);
        return do_install(a, &provider).await;
    }
    let ip_s = a.req("ip")?;
    let (ip, scope) = match ip_s.split_once('%') {
        Some((i, s)) => (i, s.parse::<u32>().ok()),
        None => (ip_s, None),
    };
    let addr = IpAddr::from_str(ip).map_err(err("IP"))?;
    let pairing_file = PairingFile::read_from_file(a.req("pairing")?).map_err(err("Pairing-Datei"))?;
    let provider = TcpProvider { addr, scope_id: scope, pairing_file, label: LABEL.into() };
    do_install(a, &provider).await
}

#[tokio::main]
async fn main() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let _ = isideload::init();
    let args = match Args::parse() {
        Ok(a) => a,
        Err(e) => {
            emit(json!({"ok": false, "error": e}));
            std::process::exit(2);
        }
    };
    if args.get("platform") == Some("tvos") {
        // Apple TV: register the device and provision App IDs/profiles for tvOS
        isideload::dev::device_type::set_default_device_type(DeveloperDeviceType::Tvos);
    }
    let result = match args.cmd.as_str() {
        "login" => cmd_login(&args).await,
        "install" => cmd_install(&args).await,
        "sign" => cmd_sign(&args).await,
        "certs" => cmd_certs(&args).await,
        "revoke" => cmd_revoke(&args).await,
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
