// Signs a small app with a throw-away certificate through the C interface (needs the openssl CLI).
use base64::Engine;
use serde_json::{Value, json};
use std::{ffi::{CStr, CString}, fs, io::Write, process::Command};

const FIX: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../fixes/bin/FilePickerFix.dylib");

fn call(cmd: &str, args: Value) -> Value {
    let (c, a) = (CString::new(cmd).unwrap(), CString::new(args.to_string()).unwrap());
    unsafe {
        let p = ipascore::ipas_call(c.as_ptr(), a.as_ptr(), None, std::ptr::null_mut());
        let v = serde_json::from_str(CStr::from_ptr(p).to_str().unwrap()).unwrap();
        ipascore::ipas_free(p);
        v
    }
}
fn b64(d: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(d)
}

#[test]
fn signs_with_options() {
    let dir = std::env::temp_dir().join(format!("ipas-core-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let sh = |s: &str| assert!(Command::new("sh").arg("-c").arg(s).current_dir(&dir).status().unwrap().success(), "{s}");
    fs::write(dir.join("p.plist"), r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Name</key><string>T</string><key>TeamIdentifier</key><array><string>TEAM123456</string></array>
<key>Entitlements</key><dict><key>application-identifier</key><string>TEAM123456.*</string>
<key>com.apple.developer.team-identifier</key><string>TEAM123456</string></dict></dict></plist>"#).unwrap();
    sh("openssl req -x509 -newkey rsa:2048 -nodes -keyout k.pem -out c.pem -days 9 -subj '/CN=Apple Development: T/OU=TEAM123456' 2>/dev/null");
    sh("openssl x509 -in c.pem -outform DER -out c.der && openssl rsa -in k.pem -outform DER -traditional -out k.der 2>/dev/null");
    sh("openssl cms -sign -nodetach -binary -in p.plist -signer c.pem -inkey k.pem -outform DER -out p.mobileprovision");

    let mut z = zip::ZipWriter::new(fs::File::create(dir.join("in.ipa")).unwrap());
    let o = zip::write::SimpleFileOptions::default().unix_permissions(0o755);
    let info = |id: &str| format!(r#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>X</string><key>CFBundleIdentifier</key><string>{id}</string><key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string></dict></plist>"#);
    for (d, id) in [("Payload/X.app", "de.t.x"), ("Payload/X.app/PlugIns/E.appex", "de.t.x.e")] {
        z.start_file(format!("{d}/Info.plist"), o).unwrap();
        z.write_all(info(id).as_bytes()).unwrap();
        z.start_file(format!("{d}/X"), o).unwrap();
        // the library as a stand-in executable: file type 2 = MH_EXECUTE
        let mut d = fs::read(FIX).unwrap();
        if d.starts_with(&[0xcf, 0xfa, 0xed, 0xfe]) { d[12] = 2; }
        z.write_all(&d).unwrap();
    }
    z.finish().unwrap();

    let rd = |n: &str| b64(&fs::read(dir.join(n)).unwrap());
    let r = call("sign", json!({"ipa": dir.join("in.ipa"), "out": dir.join("out.ipa"), "key_der_b64": rd("k.der"),
        "cert_der_b64": rd("c.der"), "profile_b64": rd("p.mobileprovision"), "bundle_id": "de.t.neu",
        "options": {"game_mode": true, "app_name": "Neu", "inject": [FIX]}}));
    assert_eq!(r["ok"], true, "{r}");
    let i = call("ipainfo", json!({"ipa": dir.join("out.ipa")}));
    assert_eq!((i["bundle_id"].as_str(), i["name"].as_str()), (Some("de.t.neu"), Some("Neu")));
    let mut z = zip::ZipArchive::new(fs::File::open(dir.join("out.ipa")).unwrap()).unwrap();
    for f in ["_CodeSignature/CodeResources", "Frameworks/FilePickerFix.dylib", "embedded.mobileprovision",
              "PlugIns/E.appex/_CodeSignature/CodeResources", "PlugIns/E.appex/embedded.mobileprovision"] {
        assert!(z.by_name(&format!("Payload/X.app/{f}")).is_ok(), "{f} fehlt");
    }
    if std::env::var("KEEP").is_err() { let _ = fs::remove_dir_all(&dir); } else { eprintln!("{}", dir.display()); }
}
