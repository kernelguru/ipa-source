// Prepares an unpacked app for signing. Shared by the server (command line) and the iOS app
// (linked into ipas-core), so both behave the same.
//
// Options (all optional):
//   app_name, app_version            strings
//   file_sharing, document_browser, promotion, game_mode, ipad_fullscreen,
//   remove_url_schemes, remove_watch, inject_extensions, ellekit    booleans
//   appearance   "light" | "dark"
//   min_os       "15.0"
//   liquid_glass "on" | "off"
//   icon         path of a square PNG
//   inject       [paths of .dylib / .deb]
//   ellekit_path path of the ElleKit library (used for tweaks that need Substrate)
//   remove_dylibs [load path or file name], remove_files [path inside the app]

mod deb;
pub mod macho;

use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    fs,
    path::{Component, Path, PathBuf},
};

type Res<T> = Result<T, String>;
const SUBSTRATE: &str = "@rpath/CydiaSubstrate.framework/CydiaSubstrate";
const SDK_26: u32 = 26 << 16;

fn ctx<E: std::fmt::Display>(what: impl std::fmt::Display) -> impl FnOnce(E) -> String {
    move |e| format!("{what}: {e}")
}

fn on(o: &Value, k: &str) -> bool {
    o[k].as_bool().unwrap_or(false)
}
fn text<'a>(o: &'a Value, k: &str) -> Option<&'a str> {
    o[k].as_str().map(str::trim).filter(|s| !s.is_empty())
}
fn list(o: &Value, k: &str) -> Vec<String> {
    o[k].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect()).unwrap_or_default()
}

fn read_info(bundle: &Path) -> Res<plist::Dictionary> {
    let p = bundle.join("Info.plist");
    plist::Value::from_file(&p).map_err(ctx("Info.plist"))?.into_dictionary().ok_or("Info.plist ist ungültig".into())
}

fn write_info(bundle: &Path, d: plist::Dictionary) -> Res<()> {
    plist::Value::Dictionary(d).to_file_binary(bundle.join("Info.plist")).map_err(ctx("Info.plist"))
}

fn executable(bundle: &Path) -> Res<PathBuf> {
    let d = read_info(bundle)?;
    let n = d.get("CFBundleExecutable").and_then(|v| v.as_string()).ok_or("CFBundleExecutable fehlt")?;
    if n.contains('/') || n == ".." {
        return Err("CFBundleExecutable ist ungültig".into());
    }
    Ok(bundle.join(n))
}

fn file_name(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default()
}
fn base(p: &str) -> &str {
    p.rsplit('/').next().unwrap_or(p)
}
fn has_ext(p: &Path, e: &str) -> bool {
    p.extension().is_some_and(|x| x.eq_ignore_ascii_case(e))
}

fn children(dir: &Path) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = fs::read_dir(dir).map(|r| r.flatten().map(|e| e.path()).collect()).unwrap_or_default();
    v.sort();
    v
}

fn extensions(app: &Path) -> Vec<PathBuf> {
    ["PlugIns", "Extensions"].iter().flat_map(|d| children(&app.join(d))).filter(|p| has_ext(p, "appex")).collect()
}

/// Every regular file below `dir` (links are not followed).
fn walk(dir: &Path, out: &mut Vec<PathBuf>) {
    for p in children(dir) {
        match fs::symlink_metadata(&p) {
            Ok(m) if m.is_dir() => walk(&p, out),
            Ok(m) if m.is_file() => out.push(p),
            _ => {}
        }
    }
}

fn machos(app: &Path) -> Vec<PathBuf> {
    use std::io::Read;
    let mut all = Vec::new();
    walk(app, &mut all);
    all.retain(|p| {
        let mut h = [0u8; 32];
        fs::File::open(p).and_then(|mut f| f.read_exact(&mut h)).is_ok() && macho::is_macho(&h)
            // thin GPU files (Metal pipeline archives, gigabytes) are data
            && (h[3] != 0xfe || matches!(h[4], 7 | 12))
    });
    all
}

fn edit_file(p: &Path, e: &macho::Edit) -> Res<bool> {
    let mut d = fs::read(p).map_err(ctx(file_name(p)))?;
    let changed = macho::edit(&mut d, e).map_err(ctx(file_name(p)))?;
    if changed {
        fs::write(p, d).map_err(ctx(file_name(p)))?;
    }
    Ok(changed)
}

fn copy_dir(from: &Path, to: &Path) -> Res<()> {
    fs::create_dir_all(to).map_err(|e| e.to_string())?;
    for p in children(from) {
        let t = to.join(file_name(&p));
        if p.is_dir() {
            copy_dir(&p, &t)?;
        } else {
            fs::copy(&p, &t).map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

fn is_substrate(path: &str) -> bool {
    matches!(base(path), "CydiaSubstrate" | "libsubstrate.dylib" | "libellekit.dylib" | "libhooker.dylib" | "libblackjack.dylib")
}

fn make_executable(p: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(p, fs::Permissions::from_mode(0o755));
    }
    #[cfg(not(unix))]
    let _ = p;
}

fn write_ellekit(frameworks: &Path, src: &str) -> Res<()> {
    let mut lib = macho::thin_arm64(fs::read(src).map_err(ctx("ElleKit"))?);
    macho::edit(&mut lib, &macho::Edit { id: Some(SUBSTRATE.into()), ..Default::default() })?;
    let fw = frameworks.join("CydiaSubstrate.framework");
    let _ = fs::remove_dir_all(&fw);
    fs::create_dir_all(&fw).map_err(ctx("ElleKit"))?;
    fs::write(fw.join("CydiaSubstrate"), lib).map_err(ctx("ElleKit"))?;
    make_executable(&fw.join("CydiaSubstrate"));
    let mut d = plist::Dictionary::new();
    for (k, v) in [
        ("CFBundleExecutable", "CydiaSubstrate"),
        ("CFBundleIdentifier", "com.saurik.CydiaSubstrate"),
        ("CFBundleInfoDictionaryVersion", "6.0"),
        ("CFBundleName", "CydiaSubstrate"),
        ("CFBundlePackageType", "FMWK"),
        ("CFBundleShortVersionString", "1.0"),
        ("CFBundleVersion", "1.0"),
        ("MinimumOSVersion", "14.0"),
    ] {
        d.insert(k.into(), v.into());
    }
    write_info(&fw, d)
}

#[derive(Default)]
struct Payload {
    load: Vec<PathBuf>,       // dylibs the app has to load
    libs: Vec<PathBuf>,       // libraries only needed by those
    frameworks: Vec<PathBuf>, // copied to Frameworks/
    bundles: Vec<PathBuf>,    // resource bundles, copied next to the executable
}

fn collect(dir: &Path, in_tweaks: bool, out: &mut Payload) {
    for p in children(dir) {
        if file_name(&p).starts_with("._") {
            continue;
        }
        if p.is_dir() {
            if has_ext(&p, "framework") {
                out.frameworks.push(p);
            } else if has_ext(&p, "bundle") {
                out.bundles.push(p);
            } else {
                let t = in_tweaks || matches!(file_name(&p).as_str(), "DynamicLibraries" | "TweakInject");
                collect(&p, t, out);
            }
        } else if has_ext(&p, "dylib") {
            if in_tweaks { out.load.push(p) } else { out.libs.push(p) }
        }
    }
}

fn inject(app: &Path, o: &Value, log: &mut Vec<String>) -> Res<()> {
    let sources = list(o, "inject");
    let frameworks = app.join("Frameworks");
    let ellekit = text(o, "ellekit_path");
    if sources.is_empty() {
        if on(o, "ellekit") && frameworks.join("CydiaSubstrate.framework").is_dir() {
            write_ellekit(&frameworks, ellekit.ok_or("ElleKit fehlt")?)?;
            log.push("Substrate durch ElleKit ersetzt".into());
        }
        return Ok(());
    }
    fs::create_dir_all(&frameworks).map_err(ctx("Frameworks"))?;
    let tmp = app.with_extension("tweaks");
    let _ = fs::remove_dir_all(&tmp);
    let r = inject_all(app, &frameworks, &tmp, &sources, ellekit, o, log);
    let _ = fs::remove_dir_all(&tmp);
    r
}

fn inject_all(app: &Path, frameworks: &Path, tmp: &Path, sources: &[String], ellekit: Option<&str>, o: &Value,
              log: &mut Vec<String>) -> Res<()> {
    let mut pl = Payload::default();
    for (i, s) in sources.iter().enumerate() {
        let p = PathBuf::from(s);
        if has_ext(&p, "deb") {
            let dir = tmp.join(i.to_string());
            deb::extract(&fs::read(&p).map_err(ctx(file_name(&p)))?, &dir).map_err(ctx(file_name(&p)))?;
            let mut one = Payload::default();
            collect(&dir, false, &mut one);
            // packages without a tweak folder: load their libraries directly
            if one.load.is_empty() {
                one.load.append(&mut one.libs);
            }
            if one.load.is_empty() && one.frameworks.is_empty() {
                return Err(format!("{}: keine Bibliothek im Paket", file_name(&p)));
            }
            pl.load.append(&mut one.load);
            pl.libs.append(&mut one.libs);
            pl.frameworks.append(&mut one.frameworks);
            pl.bundles.append(&mut one.bundles);
        } else {
            pl.load.push(p);
        }
    }
    // a package that ships Substrate itself: ours replaces it
    pl.frameworks.retain(|f| file_name(f) != "CydiaSubstrate.framework");
    pl.load.retain(|f| !is_substrate(&file_name(f)));
    pl.libs.retain(|f| !is_substrate(&file_name(f)));

    let names: BTreeSet<String> = pl.load.iter().chain(&pl.libs).map(|p| file_name(p)).collect();
    let fw_names: BTreeSet<String> = pl.frameworks.iter().map(|p| file_name(p)).collect();
    let rename = |path: &str| -> Option<String> {
        let new = if is_substrate(path) {
            SUBSTRATE.to_string()
        } else if names.contains(base(path)) {
            format!("@rpath/{}", base(path))
        } else {
            let fw = path.split('/').find(|c| c.ends_with(".framework"))?;
            if !fw_names.contains(fw) {
                return None;
            }
            format!("@rpath/{}", &path[path.find(fw)?..])
        };
        (new != path).then_some(new)
    };

    let mut needs_substrate = false;
    for p in pl.load.iter().chain(&pl.libs) {
        let name = file_name(p);
        let mut d = macho::thin_arm64(fs::read(p).map_err(ctx(&name))?);
        if !macho::is_macho(&d) || !macho::has_arm64(&d) {
            return Err(format!("{name} ist keine arm64-Bibliothek"));
        }
        needs_substrate |= macho::dylibs(&d).iter().any(|l| is_substrate(l));
        let e = macho::Edit { rename: Some(&rename), id: Some(format!("@rpath/{name}")), ..Default::default() };
        macho::edit(&mut d, &e).map_err(ctx(&name))?;
        fs::write(frameworks.join(&name), d).map_err(ctx(&name))?;
        make_executable(&frameworks.join(&name));
    }
    let mut load: Vec<String> = pl.load.iter().map(|p| format!("@rpath/{}", file_name(p))).collect();
    for f in &pl.frameworks {
        let name = file_name(f);
        let to = frameworks.join(&name);
        let _ = fs::remove_dir_all(&to);
        copy_dir(f, &to).map_err(ctx(&name))?;
        let exe = executable(&to).unwrap_or_else(|_| to.join(name.trim_end_matches(".framework")));
        needs_substrate |= fs::read(&exe).map(|d| macho::dylibs(&d).iter().any(|l| is_substrate(l))).unwrap_or(false);
        edit_file(&exe, &macho::Edit { rename: Some(&rename), ..Default::default() })?;
        if pl.load.is_empty() {
            load.push(format!("@rpath/{name}/{}", file_name(&exe)));
        }
    }
    for b in &pl.bundles {
        let to = app.join(file_name(b));
        let _ = fs::remove_dir_all(&to);
        copy_dir(b, &to).map_err(ctx(file_name(b)))?;
    }

    let present = frameworks.join("CydiaSubstrate.framework").is_dir();
    if (needs_substrate && !present) || (present && on(o, "ellekit")) {
        write_ellekit(frameworks, ellekit.ok_or("Der Tweak braucht Substrate, aber ElleKit fehlt")?)?;
        log.push("ElleKit eingebaut".into());
    }

    let mut targets = vec![(app.to_path_buf(), "@executable_path/Frameworks")];
    if on(o, "inject_extensions") {
        targets.extend(extensions(app).into_iter().map(|e| (e, "@executable_path/../../Frameworks")));
    }
    for (bundle, rpath) in targets {
        let e = macho::Edit { add: load.clone(), rpath: Some(rpath.into()), ..Default::default() };
        edit_file(&executable(&bundle)?, &e)?;
    }
    log.push(format!("Eingebaut: {}", load.iter().map(|l| base(l)).collect::<Vec<_>>().join(", ")));
    Ok(())
}

fn set_icon(app: &Path, info: &mut plist::Dictionary, png: &str) -> Res<()> {
    let d = fs::read(png).map_err(ctx("Icon"))?;
    if !d.starts_with(b"\x89PNG") {
        return Err("Icon ist kein PNG".into());
    }
    for n in ["IPASIcon60x60@2x.png", "IPASIcon60x60@3x.png", "IPASIcon76x76@2x~ipad.png"] {
        fs::write(app.join(n), &d).map_err(ctx("Icon"))?;
    }
    for (key, files) in [("CFBundleIcons", vec!["IPASIcon60x60"]), ("CFBundleIcons~ipad", vec!["IPASIcon60x60", "IPASIcon76x76"])] {
        // no CFBundleIconName: it would point into the asset catalog and win over the files
        let mut p = plist::Dictionary::new();
        p.insert("CFBundleIconFiles".into(), plist::Value::Array(files.into_iter().map(Into::into).collect()));
        let mut i = plist::Dictionary::new();
        i.insert("CFBundlePrimaryIcon".into(), plist::Value::Dictionary(p));
        info.insert(key.into(), plist::Value::Dictionary(i));
    }
    info.remove("CFBundleIconName");
    Ok(())
}

fn rename_localized(app: &Path, name: &str) {
    for dir in children(app).into_iter().filter(|p| has_ext(p, "lproj")) {
        let f = dir.join("InfoPlist.strings");
        // old-style text .strings files are not property lists for this parser; then the name is dropped there
        match plist::Value::from_file(&f).ok().and_then(|v| v.into_dictionary()) {
            Some(mut d) => {
                for k in ["CFBundleDisplayName", "CFBundleName"] {
                    if d.contains_key(k) {
                        d.insert(k.into(), name.into());
                    }
                }
                let _ = plist::Value::Dictionary(d).to_file_binary(&f);
            }
            None if f.is_file() => {
                let mut d = plist::Dictionary::new();
                d.insert("CFBundleDisplayName".into(), name.into());
                let _ = plist::Value::Dictionary(d).to_file_binary(&f);
            }
            None => {}
        }
    }
}

pub fn apply(app: &Path, o: &Value) -> Res<Value> {
    let mut log: Vec<String> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();
    let exe = executable(app)?;
    if fs::read(&exe).map(|d| macho::is_encrypted(&d)).unwrap_or(false) {
        warnings.push("Die App ist noch App-Store-verschlüsselt und startet nach dem Signieren nicht".into());
    }
    let mut info = read_info(app)?;
    let before = info.clone();

    for (opt, key, label) in [
        ("file_sharing", "UIFileSharingEnabled", "Dateifreigabe"),
        ("document_browser", "UISupportsDocumentBrowser", "Dokumente-Browser"),
        ("promotion", "CADisableMinimumFrameDurationOnPhone", "ProMotion"),
        ("game_mode", "GCSupportsGameMode", "Game Mode"),
        ("ipad_fullscreen", "UIRequiresFullScreen", "iPad-Vollbild"),
    ] {
        if on(o, opt) {
            info.insert(key.into(), true.into());
            log.push(label.into());
        }
    }
    if on(o, "file_sharing") {
        info.insert("LSSupportsOpeningDocumentsInPlace".into(), true.into());
    }
    if on(o, "game_mode") {
        info.insert("LSSupportsGameMode".into(), true.into());
    }
    match text(o, "appearance") {
        Some("light") => drop(info.insert("UIUserInterfaceStyle".into(), "Light".into())),
        Some("dark") => drop(info.insert("UIUserInterfaceStyle".into(), "Dark".into())),
        _ => {}
    }
    if on(o, "remove_url_schemes") && info.remove("CFBundleURLTypes").is_some() {
        log.push("URL-Schemes entfernt".into());
    }
    let min_os = text(o, "min_os");
    if let Some(v) = min_os {
        info.insert("MinimumOSVersion".into(), v.into());
        log.push(format!("Mindest-iOS {v}"));
    }
    match text(o, "liquid_glass") {
        Some("off") => drop(info.insert("UIDesignRequiresCompatibility".into(), true.into())),
        Some("on") => drop(info.insert("UIDesignRequiresCompatibility".into(), false.into())),
        _ => {}
    }
    // a device whitelist only gets in the way of sideloading
    info.remove("UISupportedDevices");
    if let Some(n) = text(o, "app_name") {
        info.insert("CFBundleDisplayName".into(), n.into());
        info.insert("CFBundleName".into(), n.into());
        rename_localized(app, n);
        log.push(format!("Name „{n}“"));
    }
    if let Some(v) = text(o, "app_version") {
        info.insert("CFBundleShortVersionString".into(), v.into());
        info.insert("CFBundleVersion".into(), v.into());
        log.push(format!("Version {v}"));
    }
    if let Some(p) = text(o, "icon") {
        set_icon(app, &mut info, p)?;
        log.push("Eigenes Icon".into());
    }
    if info != before {
        write_info(app, info)?;
    }
    if let Some(v) = min_os {
        for e in extensions(app) {
            let mut d = read_info(&e)?;
            d.insert("MinimumOSVersion".into(), v.into());
            write_info(&e, d)?;
        }
    }

    if on(o, "remove_watch") {
        for d in ["Watch", "com.apple.WatchPlaceholder"] {
            if fs::remove_dir_all(app.join(d)).is_ok() {
                log.push("Watch-App entfernt".into());
            }
        }
    }
    for f in list(o, "remove_files") {
        let rel = Path::new(&f);
        if f.is_empty() || !rel.components().all(|c| matches!(c, Component::Normal(_))) {
            return Err(format!("ungültiger Pfad: {f}"));
        }
        let p = app.join(rel);
        if p == exe || f == "Info.plist" {
            return Err(format!("{f} kann nicht entfernt werden"));
        }
        let ok = if p.is_dir() { fs::remove_dir_all(&p).is_ok() } else { fs::remove_file(&p).is_ok() };
        log.push(if ok { format!("Entfernt: {f}") } else { format!("Nicht gefunden: {f}") });
    }

    let drop_libs = list(o, "remove_dylibs");
    if !drop_libs.is_empty() {
        let hit = |p: &str| drop_libs.iter().any(|x| x == p || x == base(p));
        for b in std::iter::once(app.to_path_buf()).chain(extensions(app)) {
            if edit_file(&executable(&b)?, &macho::Edit { remove: Some(&hit), ..Default::default() })? {
                log.push(format!("Bibliothek aus {} entfernt", file_name(&b)));
            }
        }
    }
    if text(o, "liquid_glass") == Some("on") {
        for f in machos(app) {
            edit_file(&f, &macho::Edit { sdk: Some(SDK_26), ..Default::default() })?;
        }
        log.push("Liquid Glass an".into());
    }
    inject(app, o, &mut log)?;
    let d = read_info(app)?;
    let g = |k: &str| d.get(k).and_then(|v| v.as_string()).unwrap_or("").to_string();
    Ok(json!({"log": log, "warnings": warnings, "bundle_id": g("CFBundleIdentifier"),
              "version": g("CFBundleShortVersionString"), "build": g("CFBundleVersion")}))
}

/// What an app contains – to choose things to remove.
pub fn inspect(app: &Path) -> Res<Value> {
    let exe = fs::read(executable(app)?).map_err(|e| e.to_string())?;
    let own: Vec<String> = macho::dylibs(&exe).into_iter().filter(|p| p.starts_with('@')).collect();
    let names = |d: &str| children(&app.join(d)).iter().map(|p| file_name(p)).collect::<Vec<_>>();
    Ok(json!({"dylibs": own, "frameworks": names("Frameworks"), "plugins": names("PlugIns"),
              "watch": app.join("Watch").is_dir(), "encrypted": macho::is_encrypted(&exe)}))
}
