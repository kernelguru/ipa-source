// Signing with an own certificate (.p12 + .mobileprovision) on the device – pure Rust
// (apple-codesign-quick, same as isideload). The app extracts key and certificate from the .p12
// with the Security framework and passes them as DER.

use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

use apple_codesign_quick::{BundleSigningSettings, ProvisioningProfile, RustCryptoCmsSigner, sign_bundle};
use isideload::sideload::cert_identity::{APPLE_ROOT, APPLE_WWDR_G3_CERTIFICATE_DER};
use rsa::{RsaPrivateKey, pkcs1::DecodeRsaPrivateKey, pkcs8::DecodePrivateKey};
use serde_json::{Value, json};
use x509_cert::{Certificate, der::Decode};

use crate::{Args, Res, Sink, args_get, args_json, args_req, decode_b64, temp};

fn err<E: std::fmt::Display>(what: &'static str) -> impl Fn(E) -> String {
    move |e| format!("{what}: {e}")
}

fn private_key(der: &[u8]) -> Res<RsaPrivateKey> {
    RsaPrivateKey::from_pkcs1_der(der)
        .or_else(|_| RsaPrivateKey::from_pkcs8_der(der))
        .map_err(|e| format!("Privater Schlüssel (nur RSA): {e}"))
}

/// Chain from the signing certificate up to the root, built from the .p12's extra certificates
/// plus Apple WWDR G3 and the Apple root. Stops (without error) when an issuer is unknown.
fn chain(leaf: &Certificate, extra: &[Certificate]) -> Vec<Certificate> {
    let mut pool: Vec<Certificate> = extra.to_vec();
    for der in [APPLE_WWDR_G3_CERTIFICATE_DER, APPLE_ROOT] {
        if let Ok(c) = Certificate::from_der(der) {
            if !pool.contains(&c) {
                pool.push(c);
            }
        }
    }
    let mut out = Vec::new();
    let mut issuer = leaf.tbs_certificate.issuer.clone();
    if leaf.tbs_certificate.subject == issuer {
        return out;
    }
    while let Some(c) = pool.iter().find(|c| c.tbs_certificate.subject == issuer && *c != leaf).cloned() {
        if out.contains(&c) {
            break;
        }
        let root = c.tbs_certificate.subject == c.tbs_certificate.issuer;
        issuer = c.tbs_certificate.issuer.clone();
        out.push(c);
        if root {
            break;
        }
    }
    out
}

fn read_plist(p: &Path) -> Res<plist::Dictionary> {
    plist::Value::from_file(p)
        .map_err(|e| format!("{}: {e}", p.display()))?
        .into_dictionary()
        .ok_or_else(|| format!("{}: kein Dictionary", p.display()))
}

/// All bundles (main app first) that carry their own Info.plist + executable and get entitlements.
fn nested_bundles(app: &Path) -> Vec<PathBuf> {
    let mut out = vec![app.to_path_buf()];
    let mut stack = vec![app.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&dir) else { continue };
        for e in rd.flatten() {
            let p = e.path();
            if !p.is_dir() {
                continue;
            }
            let ext = p.extension().and_then(|x| x.to_str()).unwrap_or("");
            if matches!(ext, "appex" | "app") && p.join("Info.plist").exists() {
                out.push(p.clone());
            }
            if ext != "framework" && ext != "dylib" {
                stack.push(p);
            }
        }
    }
    out
}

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
                zip.add_symlink(format!("Payload/{rel}"), target.to_string_lossy(), stored).map_err(err("IPA"))?;
            } else {
                use std::os::unix::fs::PermissionsExt;
                let mode = meta.permissions().mode() & 0o777;
                zip.start_file(format!("Payload/{rel}"), stored.unix_permissions(mode)).map_err(err("IPA"))?;
                copy(&mut std::fs::File::open(&p).map_err(err("IPA"))?, &mut zip).map_err(err("IPA"))?;
            }
        }
    }
    zip.finish().map_err(err("IPA"))?;
    Ok(std::fs::metadata(out).map(|m| m.len()).unwrap_or(0))
}

pub(crate) fn sign(a: &Args, s: Sink) -> Res<Value> {
    let ipa = PathBuf::from(args_req(a, "ipa")?);
    let out = PathBuf::from(args_req(a, "out")?);
    let key = private_key(&decode_b64(&args_req(a, "key_der_b64")?)?)?;
    let cert = Certificate::from_der(&decode_b64(&args_req(a, "cert_der_b64")?)?).map_err(err("Zertifikat"))?;
    let extra: Vec<Certificate> = args_get(a, "chain_b64")
        .map(|v| v.split(',').filter_map(|c| decode_b64(c).ok()).filter_map(|d| Certificate::from_der(&d).ok()).collect())
        .unwrap_or_default();
    let profile_bytes = decode_b64(&args_req(a, "profile_b64")?)?;
    let profile = ProvisioningProfile::parse(&profile_bytes).map_err(err("Provisioning-Profil"))?;
    let base_ent: plist::Dictionary = profile.entitlements().clone();

    let app_id = base_ent.get("application-identifier").and_then(|v| v.as_string()).unwrap_or("").to_string();
    let team = base_ent
        .get("com.apple.developer.team-identifier")
        .and_then(|v| v.as_string())
        .map(str::to_string)
        .or_else(|| app_id.split_once('.').map(|(t, _)| t.to_string()))
        .ok_or("Team-ID fehlt im Profil")?;
    let profile_bundle = app_id.split_once('.').map(|(_, b)| b.to_string()).unwrap_or_default();
    let wildcard = profile_bundle.ends_with('*');

    s.progress("Entpacke IPA");
    let work = temp(".sign");
    std::fs::create_dir_all(&work).map_err(err("Arbeitsordner"))?;
    let result = (|| {
        let f = std::fs::File::open(&ipa).map_err(err("IPA"))?;
        zip::ZipArchive::new(f).map_err(err("IPA"))?.extract(&work).map_err(err("Entpacken"))?;
        let app = std::fs::read_dir(work.join("Payload"))
            .map_err(err("Payload"))?
            .flatten()
            .map(|e| e.path())
            .find(|p| p.extension().and_then(|x| x.to_str()) == Some("app"))
            .ok_or("keine .app in der IPA")?;

        let options = args_json(a, "options");
        let mut report = json!({});
        if options.as_object().is_some_and(|o| !o.is_empty()) {
            s.progress("Wende Optionen an");
            report = ipas_tweak::apply(&app, &options)?;
            for m in ["warnings", "log"].iter().filter_map(|k| report[*k].as_array()).flatten() {
                s.progress(m.as_str().unwrap_or(""));
            }
        }

        // bundle ID: the profile's when it is explicit, optionally an own one for wildcard profiles
        let info_path = app.join("Info.plist");
        let mut info = read_plist(&info_path)?;
        let old_main = info.get("CFBundleIdentifier").and_then(|v| v.as_string()).unwrap_or("").to_string();
        let new_main = if !wildcard && !profile_bundle.is_empty() {
            profile_bundle.clone()
        } else {
            args_get(a, "bundle_id").unwrap_or_else(|| old_main.clone())
        };

        let mut entitlements_by_bundle: BTreeMap<String, plist::Dictionary> = BTreeMap::new();
        let mut main_ent = base_ent.clone();
        for bundle in nested_bundles(&app) {
            let ip = bundle.join("Info.plist");
            let mut d = if bundle == app { info.clone() } else { read_plist(&ip)? };
            let bid = d.get("CFBundleIdentifier").and_then(|v| v.as_string()).unwrap_or("").to_string();
            let new_bid = if new_main != old_main && bid.starts_with(&old_main) {
                format!("{new_main}{}", &bid[old_main.len()..])
            } else {
                bid.clone()
            };
            if new_bid != bid {
                d.insert("CFBundleIdentifier".into(), plist::Value::String(new_bid.clone()));
                plist::Value::Dictionary(d.clone()).to_file_binary(&ip).map_err(err("Info.plist"))?;
                if bundle == app {
                    info = d.clone();
                }
            }
            let mut ent = base_ent.clone();
            ent.insert("application-identifier".into(), plist::Value::String(format!("{team}.{new_bid}")));
            if bundle == app {
                main_ent = ent.clone();
            }
            entitlements_by_bundle.insert(new_bid, ent);
        }

        s.progress("Signiere");
        let chain = chain(&cert, &extra);
        let signer = RustCryptoCmsSigner::new(key.clone(), cert.clone(), chain);
        let mut settings = BundleSigningSettings::new(&team, main_ent, Some(&signer));
        settings.embedded_mobileprovision = Some(profile_bytes.as_ref());
        settings.embedded_mobileprovisions_by_bundle_id =
            entitlements_by_bundle.keys().map(|b| (b.clone(), profile_bytes.as_ref())).collect();
        settings.entitlements_by_bundle_id = entitlements_by_bundle;
        sign_bundle(&app, &settings).map_err(|e| format!("Signieren: {e}"))?;

        s.progress("Packe signierte IPA");
        let size = pack_ipa(&app, &out)?;
        Ok(json!({"out": out.to_string_lossy(), "size": size, "bundle_id": new_main, "team": team,
                  "version": report["version"], "warnings": report["warnings"]}))
    })();
    let _ = std::fs::remove_dir_all(&work);
    result
}
