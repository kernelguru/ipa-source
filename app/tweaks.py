"""
Signing options (like Feather's) and the tweak library.

The changes themselves are made by `ipas-tweak` (helpers/ipas-tweak, Rust) – the same code runs inside the
iOS app when it signs on the device, so an option means the same in both places.
"""
import json
import re
import secrets
import shutil
import subprocess
import uuid
from pathlib import Path

from . import config, db
from .db import jloads

TWEAKS_DIR = config.DATA_DIR / "tweaks"
MAX_TWEAK_BYTES = 200 * 1024 * 1024
VERSION_RE = re.compile(r"^\d{1,3}(\.\d{1,3}){0,2}$")

# key, group, kind (bool | choice | text), label, description
OPTIONS = [
    ("filepicker", "Funktionen", "bool", "File Picker Fix",
     "Behebt „keine Berechtigung“ beim Importieren von Dateien"),
    ("game_mode", "Funktionen", "bool", "Game Mode", "iOS schaltet beim Start in den Spielmodus"),
    ("promotion", "Funktionen", "bool", "ProMotion (120 Hz)", "Volle Bildrate auf iPhones mit 120-Hz-Display"),
    ("file_sharing", "Funktionen", "bool", "Dateifreigabe", "Dokumente der App in „Dateien“ zeigen"),
    ("document_browser", "Funktionen", "bool", "Dokumente-Browser", "App als Speicherort in „Dateien“ anbieten"),
    ("ipad_fullscreen", "Funktionen", "bool", "iPad-Vollbild", "Kein Split View, immer Vollbild"),
    ("appearance", "Aussehen", "choice", "Erscheinungsbild", "", ("light", "Hell"), ("dark", "Dunkel")),
    ("liquid_glass", "Aussehen", "choice", "Liquid Glass", "Experimentell, passt nicht zu jeder App",
     ("on", "An"), ("off", "Aus")),
    ("min_os", "Kompatibilität", "choice", "Mindest-iOS", "Nur die Prüfung – die App kann trotzdem neuere Funktionen brauchen",
     *[(f"{v}.0", f"iOS {v}") for v in (18, 17, 16, 15, 14, 13, 12)]),
    ("random_suffix", "Kompatibilität", "bool", "Zusatz an der Bundle-ID",
     "Hängt eine feste Zufallsfolge an. Installiert die App zusätzlich, Push und iCloud gehen dann nicht"),
    ("remove_url_schemes", "Aufräumen", "bool", "URL-Schemes entfernen", "App öffnet keine Links mehr"),
    ("remove_watch", "Aufräumen", "bool", "Watch-App entfernen", "Spart eine App-ID und Platz"),
    ("inject_extensions", "Tweaks", "bool", "Auch in Erweiterungen laden", "Tweaks zusätzlich in Widgets & Co. einbauen"),
    ("ellekit", "Tweaks", "bool", "Substrate durch ElleKit ersetzen", "Für Apps, die schon ein altes Substrate mitbringen"),
    ("app_name", "App", "text", "Name", "leer = unverändert"),
    ("app_version", "App", "text", "Version", "leer = unverändert"),
]
KINDS = {o[0]: o[2] for o in OPTIONS}
CHOICES = {o[0]: [c[0] for c in o[5:]] for o in OPTIONS if o[2] == "choice"}
# only sensible for one app, never as a default
PER_APP = ("app_name", "app_version", "tweaks", "remove_dylibs", "remove_files")
# plain switches that also work with an Apple ID
APPLE_ID = ("filepicker", "game_mode", "promotion", "file_sharing", "document_browser", "ipad_fullscreen",
            "appearance", "liquid_glass", "min_os", "remove_url_schemes", "remove_watch")


def tool():
    b = config.IPAS_TWEAK_BIN
    return shutil.which(b)


def schema():
    return [{"key": o[0], "group": o[1], "kind": o[2], "label": o[3], "description": o[4],
             **({"choices": [{"value": v, "label": n} for v, n in o[5:]]} if o[2] == "choice" else {}),
             "per_app": o[0] in PER_APP, "apple_id": o[0] in APPLE_ID} for o in OPTIONS]


def normalize(opts, allowed=None) -> dict:
    """Known options in a stable shape; switched-off ones are left out."""
    out = {}
    for k, v in (opts or {}).items():
        if allowed is not None and k not in allowed:
            continue
        kind = KINDS.get(k)
        if kind == "bool":
            if v is True:
                out[k] = True
        elif kind == "choice":
            if v:
                if k == "min_os" and VERSION_RE.match(str(v)):
                    out[k] = str(v)
                elif v in CHOICES[k]:
                    out[k] = v
                else:
                    raise ValueError(f"{k}: ungültiger Wert {v!r}")
        elif kind == "text":
            t = str(v or "").strip()
            if t:
                if len(t) > 100 or any(ord(ch) < 32 for ch in t):
                    raise ValueError(f"{k}: ungültiger Text")
                if k == "app_version" and not re.match(r"^[0-9A-Za-z.+-]{1,40}$", t):
                    raise ValueError("Ungültige Version")
                out[k] = t
        elif k == "tweaks" and v:
            ids = sorted({int(x) for x in v})
            for i in ids:
                if not db.one("SELECT 1 FROM tweaks WHERE id=?", i):
                    raise ValueError("Ein ausgewählter Tweak ist nicht mehr auf dem Server")
            out[k] = ids
        elif k in ("remove_dylibs", "remove_files") and v:
            items = sorted({str(x).strip() for x in v if str(x).strip()})[:100]
            if k == "remove_files" and any(x.startswith("/") or ".." in x.split("/") for x in items):
                raise ValueError("Ungültiger Pfad zum Entfernen")
            out[k] = items
    return out


def defaults() -> dict:
    return jloads(db.get_setting("sign_defaults"), {})


def set_defaults(opts) -> dict:
    d = {k: v for k, v in normalize(opts).items() if k not in PER_APP}
    db.set_settings({"sign_defaults": json.dumps(d, sort_keys=True)})
    return d


def app_options(a) -> dict:
    """What applies to an app: its own choice, otherwise the defaults. Deleted tweaks drop out."""
    own = jloads(a["sign_options"], {})
    if not own:
        return defaults()
    own = {k: v for k, v in own.items() if k != "_set"}
    if own.get("tweaks"):
        have = {r["id"] for r in db.all_("SELECT id FROM tweaks")}
        own["tweaks"] = [i for i in own["tweaks"] if i in have]
        if not own["tweaks"]:
            del own["tweaks"]
    return own


def remember(app_id: int, opts: dict):
    # "_set" tells "everything off" apart from "never chosen"
    db.execute("UPDATE apps SET sign_options = ? WHERE id = ?", json.dumps({**opts, "_set": True}, sort_keys=True), app_id)


def suffix() -> str:
    s = db.get_setting("bundle_suffix")
    if not s:
        s = "".join(secrets.choice("ABCDEFGHJKLMNPQRSTUVWXYZ23456789") for _ in range(6))
        db.set_settings({"bundle_suffix": s})
    return s


# ---------------------------------------------------------------- library
def path(t) -> Path:
    return TWEAKS_DIR / t["file"]


def public(t) -> dict:
    return {k: t[k] for k in ("id", "name", "filename", "size", "created_at")}


def library() -> list:
    return [public(t) for t in db.all_("SELECT * FROM tweaks ORDER BY name COLLATE NOCASE")]


def add(filename: str, data: bytes, name: str = "") -> dict:
    fn = re.sub(r"[^\w.+ -]", "_", (filename or "").rsplit("/", 1)[-1]).strip(". ")[:120]
    ext = fn.rsplit(".", 1)[-1].lower() if "." in fn else ""
    if ext not in ("dylib", "deb"):
        raise ValueError("Nur .dylib- und .deb-Dateien")
    if len(data) > MAX_TWEAK_BYTES:
        raise ValueError("Tweak ist zu groß")
    magic = data[:8]
    ok = magic == b"!<arch>\n" if ext == "deb" else magic[:4] in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf")
    if not ok:
        raise ValueError(f"Die Datei ist keine gültige .{ext}")
    d = uuid.uuid4().hex
    (TWEAKS_DIR / d).mkdir(parents=True, exist_ok=True)
    (TWEAKS_DIR / d / fn).write_bytes(data)
    tid = db.execute("INSERT INTO tweaks(name, filename, file, size, created_at) VALUES(?,?,?,?,?)",
                     (name.strip() or fn.rsplit(".", 1)[0])[:100], fn, f"{d}/{fn}", len(data), db.now())
    return db.one("SELECT * FROM tweaks WHERE id=?", tid)


def delete(tid: int):
    t = db.one("SELECT * FROM tweaks WHERE id=?", tid)
    if t:
        shutil.rmtree(path(t).parent, ignore_errors=True)
        db.execute("DELETE FROM tweaks WHERE id=?", tid)


# ------------------------------------------------------------------ apply
def apply(app: Path, opts: dict, log) -> dict:
    """Change an unpacked .app according to the (normalized) options."""
    opts = {k: v for k, v in opts.items() if k != "random_suffix"}
    if not opts:
        return {}
    exe = tool()
    if not exe:
        raise ValueError("ipas-tweak fehlt in diesem Image – Signier-Optionen gehen nur mit dem aktuellen Docker-Image")
    o = {k: v for k, v in opts.items() if k not in ("filepicker", "tweaks")}
    inject = []
    if opts.get("filepicker"):
        inject.append(str(config.FIXES_DIR / "FilePickerFix.dylib"))
    for i in opts.get("tweaks", []):
        t = db.one("SELECT * FROM tweaks WHERE id=?", i)
        if not t or not path(t).exists():
            raise ValueError("Ein ausgewählter Tweak ist nicht mehr auf dem Server")
        inject.append(str(path(t)))
    if inject:
        o["inject"] = inject
    ek = config.FIXES_DIR / "ElleKit.dylib"
    if ek.exists():
        o["ellekit_path"] = str(ek)
    f = config.TMP_DIR / f"tweak-{uuid.uuid4().hex}.json"
    try:
        f.write_text(json.dumps(o))
        r = subprocess.run([exe, "apply", str(app), str(f)], capture_output=True, text=True, timeout=1800)
    finally:
        f.unlink(missing_ok=True)
    res = jloads((r.stdout or "").strip(), {})
    if r.returncode != 0 or "error" in res:
        raise ValueError(f"Optionen: {res.get('error') or (r.stderr or '').strip()[-300:] or 'Fehler in ipas-tweak'}")
    for line in res.get("log", []):
        log(f">>> {line}")
    for line in res.get("warnings", []):
        log(f">>> Achtung: {line}")
    return res


def apply_to_ipa(src: Path, out: Path, opts: dict, log):
    """Same for a whole IPA (Apple-ID installs)."""
    from . import ipapack
    work = config.TMP_DIR / f"tweak-{uuid.uuid4().hex}"
    try:
        ipapack.extract(Path(src), work, log=log)
        apps = sorted((work / "Payload").glob("*.app"))
        if not apps:
            raise ValueError("Kein Payload/*.app in der IPA")
        apply(apps[0], opts, log)
        ipapack.pack(work, out, level=0, delete=True, log=log)
    finally:
        shutil.rmtree(work, ignore_errors=True)


# ---------------------------------------------------------------- inspect
def _dylibs(d: bytes) -> list:
    """Load paths of a (thin or fat) 64-bit Mach-O."""
    import struct
    starts = [0]
    if d[:4] == b"\xca\xfe\xba\xbe":
        starts = [struct.unpack_from(">I", d, 8 + i * 20 + 8)[0] for i in range(struct.unpack_from(">I", d, 4)[0])]
    out = []
    for o in starts:
        if d[o:o + 4] != b"\xcf\xfa\xed\xfe":
            continue
        p = o + 32
        for _ in range(struct.unpack_from("<I", d, o + 16)[0]):
            cmd, size = struct.unpack_from("<II", d, p)
            if cmd in (0xC, 0x80000018, 0x8000001F):
                s = d[p + struct.unpack_from("<I", d, p + 8)[0]:p + size].split(b"\0")[0].decode("utf-8", "replace")
                if s not in out:
                    out.append(s)
            p += size
    return out


def inspect(ipa: Path) -> dict:
    """Own libraries, frameworks, extensions of an IPA – what can be removed while signing."""
    import plistlib
    import zipfile
    with zipfile.ZipFile(ipa) as z:
        names = z.namelist()
        root = next((m.group(1) for m in (re.match(r"(Payload/[^/]+\.app/)Info\.plist$", n) for n in names) if m), None)
        if not root:
            raise ValueError("Kein Payload/*.app in der IPA")
        info = plistlib.loads(z.read(root + "Info.plist"))
        try:
            libs = [x for x in _dylibs(z.read(root + info["CFBundleExecutable"]))
                    if x.startswith("@") and "libswift" not in x]
        except Exception:
            libs = []
    parts = set()
    for n in names:
        m = re.match(re.escape(root) + r"((?:PlugIns|Extensions|Frameworks|Watch)/[^/]+)", n)
        if m and not m.group(1).rsplit("/", 1)[1].startswith("libswift"):
            parts.add(m.group(1))
    return {"dylibs": libs, "files": sorted(parts)}
