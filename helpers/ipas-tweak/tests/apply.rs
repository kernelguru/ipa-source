// Uses the two real iOS libraries shipped in fixes/bin as stand-ins for app and tweaks.
use ipas_tweak::{apply, inspect, macho};
use serde_json::json;
use std::{fs, path::{Path, PathBuf}};

const FIX: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../fixes/bin/FilePickerFix.dylib");
const ELLEKIT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../fixes/bin/ElleKit.dylib");

fn app(name: &str) -> PathBuf {
    let root = std::env::temp_dir().join(format!("ipas-tweak-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    let app = root.join("X.app");
    for (dir, id) in [(app.clone(), "de.test.x"), (app.join("PlugIns/E.appex"), "de.test.x.e")] {
        fs::create_dir_all(&dir).unwrap();
        fs::copy(FIX, dir.join("X")).unwrap();
        let mut d = plist::Dictionary::new();
        for (k, v) in [("CFBundleExecutable", "X"), ("CFBundleIdentifier", id), ("CFBundleShortVersionString", "1.0"),
                       ("CFBundleVersion", "7"), ("MinimumOSVersion", "17.0")] {
            d.insert(k.into(), v.into());
        }
        d.insert("CFBundleURLTypes".into(), plist::Value::Array(vec![]));
        plist::Value::Dictionary(d).to_file_xml(dir.join("Info.plist")).unwrap();
    }
    fs::create_dir_all(app.join("Watch/W.app")).unwrap();
    app
}
fn info(b: &Path) -> plist::Dictionary {
    plist::Value::from_file(b.join("Info.plist")).unwrap().into_dictionary().unwrap()
}
fn libs(p: &Path) -> Vec<String> {
    macho::dylibs(&fs::read(p).unwrap())
}

/// .deb with a tweak that links Substrate by its jailbreak path
fn deb(at: &Path) {
    let mut lib = fs::read(FIX).unwrap();
    let e = macho::Edit { add: vec!["/usr/lib/libsubstrate.dylib".into()], ..Default::default() };
    macho::edit(&mut lib, &e).unwrap();
    let mut t = tar::Builder::new(flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast()));
    for (p, d) in [("./Library/MobileSubstrate/DynamicLibraries/Tw.dylib", &lib[..]), ("./Library/Application Support/Tw.bundle/a.txt", b"hi")] {
        let mut h = tar::Header::new_gnu();
        h.set_size(d.len() as u64);
        h.set_mode(0o644);
        h.set_cksum();
        t.append_data(&mut h, p, d).unwrap();
    }
    let data = t.into_inner().unwrap().finish().unwrap();
    let mut out = b"!<arch>\n".to_vec();
    for (n, d) in [("debian-binary", &b"2.0\n"[..]), ("data.tar.gz", &data[..])] {
        out.extend(format!("{n:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n", 0, 0, 0, 644, d.len()).bytes());
        out.extend(d);
        if d.len() % 2 == 1 { out.push(b'\n'); }
    }
    fs::write(at, out).unwrap();
}

#[test]
fn plist_switches() {
    let a = app("plist");
    let r = apply(&a, &json!({"game_mode": true, "promotion": true, "file_sharing": true, "appearance": "dark", "min_os": "15.0",
        "remove_url_schemes": true, "remove_watch": true, "app_name": "Neu", "liquid_glass": "on"})).unwrap();
    let d = info(&a);
    assert_eq!(d.get("GCSupportsGameMode").unwrap().as_boolean(), Some(true));
    assert_eq!(d.get("UIUserInterfaceStyle").unwrap().as_string(), Some("Dark"));
    assert_eq!(d.get("CFBundleDisplayName").unwrap().as_string(), Some("Neu"));
    assert!(d.get("CFBundleURLTypes").is_none() && !a.join("Watch").exists());
    assert_eq!(info(&a.join("PlugIns/E.appex")).get("MinimumOSVersion").unwrap().as_string(), Some("15.0"));
    assert_eq!(r["bundle_id"], "de.test.x");
}

#[test]
fn inject_deb_with_ellekit() {
    let a = app("deb");
    let d = a.with_file_name("tw.deb");
    deb(&d);
    apply(&a, &json!({"inject": [d, FIX], "ellekit_path": ELLEKIT, "inject_extensions": true})).unwrap();
    for exe in [a.join("X"), a.join("PlugIns/E.appex/X")] {
        let l = libs(&exe);
        assert!(l.contains(&"@rpath/Tw.dylib".into()) && l.contains(&"@rpath/FilePickerFix.dylib".into()), "{l:?}");
    }
    let l = libs(&a.join("Frameworks/Tw.dylib"));
    assert!(l.contains(&"@rpath/CydiaSubstrate.framework/CydiaSubstrate".into()) && !l.iter().any(|x| x.contains("libsubstrate")));
    assert!(a.join("Frameworks/CydiaSubstrate.framework/CydiaSubstrate").is_file() && a.join("Tw.bundle/a.txt").is_file());
    // and out again
    apply(&a, &json!({"remove_dylibs": ["Tw.dylib"]})).unwrap();
    assert!(!libs(&a.join("X")).contains(&"@rpath/Tw.dylib".into()));
    assert!(inspect(&a).unwrap()["frameworks"].as_array().unwrap().len() >= 3);
}

#[test]
fn rejects_bad_input() {
    let a = app("bad");
    assert!(apply(&a, &json!({"remove_files": ["../x"]})).is_err());
    assert!(apply(&a, &json!({"remove_files": ["X"]})).is_err());
    let f = a.with_file_name("no.dylib");
    fs::write(&f, b"nope").unwrap();
    assert!(apply(&a, &json!({"inject": [f]})).is_err());
}
