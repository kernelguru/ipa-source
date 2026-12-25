"""
Apple-ID sideloading with a free developer account (like iloader/SideStore).

The Rust helper `ipas-sideload` (isideload crate) logs in, manages the free
developer account (certificate, device, App IDs, profiles), signs and installs
over USB or Wi-Fi. Anisette data comes from the own anisette-v3-server.

Free accounts: apps run 7 days, at most 3 at a time, few new App IDs per week.
A scheduler re-installs apps over Wi-Fi before they expire ("auto_refresh").
"""
import json
import os
import re
import shutil
import threading
import time
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone

from . import config, db, installed, pairing, store, tweaks
from .db import jloads
from .pairing import _TmpFile, _dec, _enc

VALID_DAYS = 7
REFRESH_BEFORE = timedelta(hours=36)

SOURCES = {
    "lc-sidestore": ("LiveContainer + SideStore",
                     "https://github.com/LiveContainer/LiveContainer/releases/latest/download/LiveContainer+SideStore.ipa",
                     "https://github.com/LiveContainer/LiveContainer/releases/download/nightly/LiveContainer+SideStore.ipa"),
    "sidestore": ("SideStore",
                  "https://github.com/SideStore/SideStore/releases/latest/download/SideStore.ipa",
                  "https://github.com/SideStore/SideStore/releases/download/nightly/SideStore.ipa"),
}
# where SideStore looks for its pairing file after install (relative to Documents); it gets
# exactly one pairing file (RPPairing preferred), see pairing.pairing_bundle
PAIRING_TARGET = {
    "SideStore+LiveContainer": "SideStore/Documents/ALTPairingFile.mobiledevicepairing",
    "SideStore": "ALTPairingFile.mobiledevicepairing",
}

_jobs: dict = {}
_lock = threading.Lock()
_busy = threading.Lock()          # one Apple session at a time (rate limits, shared state)


def helper():
    p = shutil.which(config.IPAS_SIDELOAD_BIN)
    if p:
        return p
    return config.IPAS_SIDELOAD_BIN if os.access(config.IPAS_SIDELOAD_BIN, os.X_OK) else None


def state_dir(account_id) -> str:
    d = config.DATA_DIR / "appleid" / str(int(account_id))
    d.mkdir(parents=True, exist_ok=True)
    os.chmod(d, 0o700)
    return str(d)


ANISETTE_CANDIDATES = ("http://anisette:6969", "http://127.0.0.1:6969")


def _reachable(url):
    """anisette-v3: /v3/client_info answers without server-side provisioning ("/" may give 500)."""
    try:
        with urllib.request.urlopen(url.rstrip("/") + "/v3/client_info", timeout=3) as r:
            return r.status == 200 and b"client_info" in r.read(4096)
    except Exception:
        return False


def anisette_url():
    """Configured URL, or the first reachable default (compose service name / host network)."""
    if config.ANISETTE_URL:
        return config.ANISETTE_URL
    for u in ANISETTE_CANDIDATES:
        if _reachable(u):
            return u
    return ANISETTE_CANDIDATES[0]


def anisette_ok():
    return _reachable(anisette_url())


def mac_client_info(url=None):
    """client_info of ipa-source's own Mac anisette server (mac-anisette/), else None."""
    url = (url or anisette_url()).rstrip("/")
    try:
        with urllib.request.urlopen(url + "/v3/client_info", timeout=5) as r:
            info = json.loads(r.read(65536))
    except Exception:
        return None
    if not str(info.get("server", "")).startswith("ipa-source-mac-anisette") or not info.get("device_id"):
        return None
    return info


# isideload 0.6.0 stores its anisette client state under this key (FsStorage file name)
ANISETTE_STATE_FILE = ("anisette-mac", "anisette_state")


def _seed_mac_state(account_id, device_id):
    """A real Mac is provisioned already: give the client this Mac's device id and mark it
    provisioned, so it skips the (Android-only) provisioning and just fetches headers."""
    import plistlib
    kid = uuid.UUID(device_id).bytes
    d = config.DATA_DIR / "appleid" / str(int(account_id)) / ANISETTE_STATE_FILE[0]
    f = d / ANISETTE_STATE_FILE[1]
    try:
        cur = plistlib.loads(f.read_bytes())
        if cur.get("keychain_identifier") == kid and cur.get("adi_pb"):
            return
    except Exception:
        pass
    d.mkdir(parents=True, exist_ok=True)
    f.write_bytes(plistlib.dumps({"keychain_identifier": kid, "adi_pb": b"ipa-source-mac-anisette"}, fmt=plistlib.FMT_XML))
    os.chmod(f, 0o600)


def _anisette_env(account):
    info = mac_client_info()
    if not info:
        return {}
    try:
        _seed_mac_state(account["id"], info["device_id"])
    except ValueError:
        raise RuntimeError(f"Mac-Anisette meldet ungültige device_id: {info['device_id']}")
    return {"IPAS_CLIENT_INFO": info.get("client_info", ""), "IPAS_USER_AGENT": info.get("user_agent", "")}


# ------------------------------------------------------------------- jobs
def _job(kind, **extra):
    jid = uuid.uuid4().hex[:12]
    with _lock:
        _jobs[jid] = {"id": jid, "kind": kind, "status": "läuft", "log": [], "progress": None,
                      "phase": "", "message": "", "need_2fa": None, "error": "", "result": None, **extra}
    return jid


def _event(jid, msg):
    j = _jobs[jid]
    text = msg.get("message", "")
    if msg.get("event") == "2fa":
        j["need_2fa"] = {k: msg.get(k) for k in ("message", "sms", "unknown", "last_error", "numbers", "selected")}
        j["log"].append(text)
    else:
        j["need_2fa"] = None
        if "progress" in msg:
            j["progress"], j["phase"] = msg["progress"], msg.get("phase", "")
        if text and (not j["log"] or j["log"][-1] != text) and not text.startswith("Installiere ("):
            j["log"].append(text)
        j["message"] = text
    j["log"] = j["log"][-40:]


def job(jid):
    j = _jobs.get(jid)
    return {k: v for k, v in j.items() if not k.startswith("_")} if j else None


def answer(jid, response: str):
    j = _jobs.get(jid)
    if not j or not j.get("_answer"):
        raise LookupError("Auftrag unbekannt")
    response = (response or "").strip()
    if not re.fullmatch(r"(code:)?\d{4,8}|sms:\d{1,3}|devices|resend|abort", response):
        raise ValueError("Ungültige Antwort")
    with open(j["_answer"], "w") as f:
        f.write(response)
    os.chmod(j["_answer"], 0o600)
    j["need_2fa"] = None


def cancel(jid):
    j = _jobs.get(jid)
    if not j:
        raise LookupError("Auftrag unbekannt")
    p = j.get("_proc")
    if j["status"] == "läuft" and p and p.poll() is None:
        j["_cancelled"] = True
        p.kill()


def _spawn(jid, fn, *args):
    def runner():
        j = _jobs[jid]
        try:
            j["result"] = fn(jid, *args)
            j["status"] = "fertig"
        except Exception as e:
            if j.get("_cancelled"):
                j["status"], j["error"] = "abgebrochen", ""
            else:
                j["status"], j["error"] = "fehler", str(e)
    threading.Thread(target=runner, daemon=True, name=f"appleid-{jid}").start()
    return jid


def _run(jid, account, args, timeout):
    """Run ipas-sideload for `account` with 2FA answers via a file."""
    j = _jobs[jid] if jid else {}
    exe = helper()
    if not exe:
        raise RuntimeError("ipas-sideload ist in diesem Image nicht enthalten – Image aktualisieren")
    ans = config.TMP_DIR / f"2fa-{uuid.uuid4().hex}"
    config.TMP_DIR.mkdir(parents=True, exist_ok=True)
    if jid:
        j["_answer"] = str(ans)
    try:
        with _busy:
            return pairing.run(
                [*args, "--email", account["email"], "--anisette", anisette_url(),
                 "--state", state_dir(account["id"]), "--answer-file", str(ans)],
                timeout=timeout, exe=exe,
                env={"IPAS_APPLE_PASSWORD": _dec(account["password_enc"]).decode(), "TMPDIR": str(config.TMP_DIR),
                     **_anisette_env(account)},
                on_event=(lambda m: _event(jid, m)) if jid else None,
                on_start=(lambda p: j.__setitem__("_proc", p)) if jid else None)
    finally:
        try:
            ans.unlink()
        except FileNotFoundError:
            pass


# --------------------------------------------------------------- accounts
def public(a):
    return {"id": a["id"], "email": a["email"], "name": a["name"], "team_id": a["team_id"],
            "team_name": a["team_name"], "created_at": a["created_at"], "last_login": a["last_login"],
            "last_error": a["last_error"]}


def _account(aid):
    a = db.one("SELECT * FROM apple_accounts WHERE id=?", aid)
    if not a:
        raise LookupError("Apple-Account unbekannt")
    return a


def _devices():
    """One entry per iPhone with a pairing file; pairing_id prefers the lockdown file."""
    out = {}
    for p in db.all_("SELECT * FROM pairings ORDER BY kind='lockdown' DESC"):
        d = out.setdefault(p["udid"], {"udid": p["udid"], "pairing_id": p["id"], "name": p["name"],
                                       "ios": p["ios"], "kinds": [],
                                       "device_class": p.get("device_class") or pairing.device_class(p["model"])})
        d["kinds"].append(p["kind"])
        d["name"] = d["name"] or p["name"]
        d["ios"] = d["ios"] or p["ios"]
    return list(out.values())


def status():
    return {
        "available": bool(helper()), "anisette_url": anisette_url(), "anisette_ok": anisette_ok(),
        "anisette_mac": bool(mac_client_info()),
        "accounts": [public(a) for a in db.all_("SELECT * FROM apple_accounts ORDER BY email")],
        "sideloads": [sideload_public(s) for s in db.all_(
            "SELECT s.*, a.email FROM sideloads s JOIN apple_accounts a ON a.id = s.account_id "
            "ORDER BY s.expires_at")],
        "sources": {k: v[0] for k, v in SOURCES.items()},
        "devices": _devices(),
    }


def _do_login(jid, aid):
    a = _account(aid)
    try:
        res = _run(jid, a, ["login"], timeout=900)
    except Exception as e:
        db.execute("UPDATE apple_accounts SET last_error=? WHERE id=?", str(e)[:500], aid)
        raise
    team = (res.get("teams") or [{}])[0]
    db.execute("UPDATE apple_accounts SET name=?, team_id=?, team_name=?, last_login=?, last_error='' WHERE id=?",
               res.get("name", ""), team.get("id", ""), team.get("name") or "", db.now(), aid)
    return {"account": public(_account(aid))}


def add_account(email: str, password: str) -> str:
    email = (email or "").strip().lower()
    if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", email) or not password:
        raise ValueError("Apple-ID (E-Mail) und Passwort angeben")
    with db.tx() as c:
        row = c.execute("SELECT id FROM apple_accounts WHERE email=?", (email,)).fetchone()
        if row:
            aid = row["id"]
            c.execute("UPDATE apple_accounts SET password_enc=? WHERE id=?", (_enc(password.encode()), aid))
        else:
            aid = c.execute("INSERT INTO apple_accounts(email, password_enc, created_at) VALUES (?,?,?)",
                            (email, _enc(password.encode()), db.now())).lastrowid
    return _spawn(_job("login", account_id=aid), _do_login, aid)


def relogin(aid) -> str:
    _account(aid)
    return _spawn(_job("login", account_id=aid), _do_login, aid)


def delete_account(aid):
    for x in db.all_("SELECT id FROM sideloads WHERE account_id=?", aid):
        delete_sideload(x["id"])
    db.execute("DELETE FROM apple_accounts WHERE id=?", aid)
    shutil.rmtree(config.DATA_DIR / "appleid" / str(int(aid)), ignore_errors=True)


# ---------------------------------------------------------------- install
def sideload_public(s):
    src = jloads(s["source"], {})
    return {"id": s["id"], "account_id": s["account_id"], "email": s["email"] if "email" in s.keys() else "",
            "udid": s["udid"], "device": s["device"], "source": src, "app_name": s["app_name"],
            "bundle_id": s["bundle_id"], "via": s["via"], "auto_refresh": bool(s["auto_refresh"]),
            "installed_at": s["installed_at"], "expires_at": s["expires_at"], "last_error": s["last_error"],
            "version": s["version"], "ota_url": f"/install/{s['ota_token']}" if s["ota_path"] else ""}


def _download(jid, url, dest):
    req = urllib.request.Request(url, headers={"User-Agent": f"ipa-source/{config.VERSION}"})
    with urllib.request.urlopen(req, timeout=60) as r, open(dest, "wb") as f:
        total = int(r.headers.get("Content-Length") or 0)
        done, last = 0, 0
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
            done += len(chunk)
            if jid and total and time.monotonic() - last > 0.5:
                last = time.monotonic()
                _event(jid, {"event": "progress", "phase": "download", "progress": int(done * 100 / total),
                             "message": f"Lade IPA ({done >> 20} von {total >> 20} MB)"})


def _resolve_ipa(jid, source, tmp):
    kind = source.get("kind")
    if kind in SOURCES:
        name, stable, nightly = SOURCES[kind]
        url = nightly if source.get("channel") == "nightly" else stable
        _event(jid, {"event": "progress", "message": f"Lade {name} von GitHub"})
        _download(jid, url, tmp)
        return tmp, name
    if kind == "url":
        url = source.get("url", "")
        if not url.startswith("https://"):
            raise ValueError("Nur https-Links")
        _download(jid, url, tmp)
        return tmp, os.path.basename(url.split("?")[0])
    if kind == "build":
        b = db.one("SELECT b.*, a.name AS app_name FROM builds b JOIN apps a ON a.id=b.app_id WHERE b.id=?",
                   int(source.get("build_id") or 0))
        if not b:
            raise LookupError("Build unbekannt")
        return str(store.build_file(b)), b["app_name"]
    raise ValueError("Unbekannte Quelle")


def _expires(days=VALID_DAYS):
    return (datetime.now(timezone.utc) + timedelta(days=days)).replace(microsecond=0).isoformat().replace("+00:00", "Z")


OTA_DIR = config.DATA_DIR / "appleid" / "ota"


def _ipa_info(path):
    """CFBundleShortVersionString / CFBundleVersion / CFBundleDisplayName from an IPA."""
    import plistlib
    import zipfile
    try:
        with zipfile.ZipFile(path) as z:
            name = next(n for n in z.namelist()
                        if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n))
            info = plistlib.loads(z.read(name))
            return {"version": str(info.get("CFBundleShortVersionString", "")),
                    "build": str(info.get("CFBundleVersion", "")),
                    "name": str(info.get("CFBundleDisplayName") or info.get("CFBundleName") or "")}
    except Exception:
        return {"version": "", "build": "", "name": ""}


def _device_for(udid):
    r = db.one("SELECT name FROM pairings WHERE udid=? AND name != '' LIMIT 1", udid)
    return r["name"] if r else "iPhone"


def _do_install(jid, aid, udid, source, via, auto_refresh):
    a = _account(aid)
    stack = []
    tmp = config.TMP_DIR / f"sideload-{uuid.uuid4().hex}.ipa"
    changed = tmp.with_name(tmp.stem + "-t.ipa")
    ota = {}
    try:
        ipa, name = _resolve_ipa(jid, source, str(tmp))
        if source.get("options"):
            _event(jid, {"event": "progress", "message": "Wende Signier-Optionen an"})
            tweaks.apply_to_ipa(ipa, changed, source["options"], _jobs[jid]["log"].append)
            ipa = str(changed)
        tv = is_appletv(udid)
        try:
            if tv:
                raise LookupError("no pairing file inside Apple TV apps")
            bundle = pairing.pairing_bundle(udid)
            pf = _TmpFile(bundle)
            stack.append(pf)
            embed = ["--embed-pairing", pf.path]
        except LookupError:
            bundle, embed = None, []
        if tv:
            embed = ["--platform", "tvos"]      # register the TV, provision App IDs/profiles for tvOS
        device = ["--device-udid", udid, "--device-name", _device_for(udid)]
        if via == "safari":
            OTA_DIR.mkdir(parents=True, exist_ok=True)
            token = "sl-" + uuid.uuid4().hex
            out = OTA_DIR / f"{token}.ipa"
            res = _run(jid, a, ["sign", "--ipa", ipa, "--out", str(out), *device, *embed], timeout=3600)
            ota = {"ota_token": token, "ota_path": out.name, "ota_size": out.stat().st_size,
                   "version": _ipa_info(out)["version"]}
        else:
            if via == "usb":
                conn = ["--udid", udid]
            else:
                _event(jid, {"event": "progress", "message": f"Suche {'Apple TV' if tv else 'iPhone'} im WLAN"})
                conn, kind = pairing.wifi_conn_args(udid, "", stack)
                if kind == "rp":
                    conn += device
            res = _run(jid, a, ["install", "--ipa", ipa, *conn, *embed], timeout=3600)
            ota = {"version": _ipa_info(ipa)["version"]}
    finally:
        for t in stack:
            t.__exit__()
        tmp.unlink(missing_ok=True)
        changed.unlink(missing_ok=True)

    special = res.get("special") or ""
    target = PAIRING_TARGET.get(special)
    if target and res.get("bundle_id") and bundle and via != "safari":
        _event(jid, {"event": "progress", "message": "Schreibe Pairing-Datei in SideStore"})
        prow = db.one("SELECT id FROM pairings WHERE udid=? ORDER BY kind='lockdown' DESC LIMIT 1", udid)
        try:
            pairing.push(prow["id"], res["bundle_id"], target, via=via, name=name, data=bundle)
        except Exception as e:
            _jobs[jid]["log"].append(f"Pairing-Datei nicht geschrieben: {e} – SideStore fragt dann beim Start danach")

    src = json.dumps(source, sort_keys=True)
    old = db.one("SELECT ota_path FROM sideloads WHERE account_id=? AND udid=? AND source=?", aid, udid, src)
    with db.tx() as c:
        c.execute(
            "INSERT INTO sideloads(account_id, udid, device, source, app_name, bundle_id, via, auto_refresh, "
            "installed_at, expires_at, last_error, ota_token, ota_path, ota_size, version) "
            "VALUES (?,?,?,?,?,?,?,?,?,?, '', ?,?,?,?) "
            "ON CONFLICT(account_id, udid, source) DO UPDATE SET device=excluded.device, app_name=excluded.app_name, "
            "bundle_id=excluded.bundle_id, via=excluded.via, auto_refresh=excluded.auto_refresh, "
            "installed_at=excluded.installed_at, expires_at=excluded.expires_at, last_error='', "
            "ota_token=excluded.ota_token, ota_path=excluded.ota_path, ota_size=excluded.ota_size, "
            "version=excluded.version",
            (aid, res.get("udid") or udid, res.get("device") or _device_for(udid), src, name,
             res.get("bundle_id", ""), via, int(bool(auto_refresh)) if via != "safari" else 0, db.now(), _expires(),
             ota.get("ota_token", ""), ota.get("ota_path", ""), ota.get("ota_size", 0), ota.get("version", "")))
    if old and old["ota_path"] and old["ota_path"] != ota.get("ota_path"):
        (OTA_DIR / old["ota_path"]).unlink(missing_ok=True)
    db.execute("UPDATE apple_accounts SET team_id=?, team_name=?, last_login=?, last_error='' WHERE id=?",
               res.get("team_id", ""), res.get("team") or "", db.now(), aid)
    # the same app from an older build (or with other options) is gone from the device: its entry must not
    # stay, or the auto-refresh would bring the old version back
    if res.get("bundle_id"):
        for o in db.all_("SELECT id, ota_path FROM sideloads WHERE account_id=? AND udid=? AND bundle_id=? AND source!=?",
                         aid, res.get("udid") or udid, res["bundle_id"], src):
            if o["ota_path"]:
                (OTA_DIR / o["ota_path"]).unlink(missing_ok=True)
            db.execute("DELETE FROM sideloads WHERE id=?", o["id"])
    if tv and source.get("kind") == "build":
        b = db.one("SELECT b.*, a.name AS app_name FROM builds b JOIN apps a ON a.id=b.app_id WHERE b.id=?", source["build_id"])
        if b:
            installed.note_installed(res.get("udid") or udid, res.get("bundle_id"), b)
    how = "zum Installieren per Safari signiert" if via == "safari" else "installiert"
    db.log_event("info", f"{name} mit Apple-ID {a['email']} für {res.get('device') or udid} {how}")
    return {"bundle_id": res.get("bundle_id"), "special": special, "app_name": name,
            "ota_url": f"/install/{ota['ota_token']}" if ota.get("ota_token") else ""}


def start_install(aid, pairing_id, source: dict, via="wifi", auto_refresh=True, udid="") -> str:
    _account(aid)
    if pairing_id:
        udid = pairing._row(pairing_id)["udid"]
    udid = (udid or "").strip()
    if not re.fullmatch(r"[0-9A-Fa-f-]{24,40}", udid):
        raise ValueError("iPhone wählen (oder bei „per Safari“ die UDID angeben)")
    if via not in ("usb", "wifi", "safari"):
        raise ValueError("via muss usb, wifi oder safari sein")
    if is_appletv(udid) and via != "wifi":
        raise ValueError("Aufs Apple TV wird per WLAN installiert")
    if via != "safari" and not db.one("SELECT 1 FROM pairings WHERE udid=?", udid):
        raise LookupError("Keine Pairing-Datei für dieses iPhone – unter „Pairing-Dateien“ erzeugen")
    if source.get("kind") not in (*SOURCES, "build", "url"):
        raise ValueError("Unbekannte Quelle")
    opts = source.get("options") if isinstance(source.get("options"), dict) else {}
    source = {k: v for k, v in source.items() if k in ("kind", "channel", "build_id", "url")}
    opts = tweaks.normalize(opts, tweaks.APPLE_ID)
    if opts:
        source["options"] = opts
    return _spawn(_job("install", account_id=aid), _do_install, aid, udid, source, via, auto_refresh)


def is_appletv(udid) -> bool:
    return bool(db.one("SELECT 1 FROM pairings WHERE udid=? AND (device_class='appletv' OR model LIKE 'AppleTV%')", udid))


# -------------------------------------- Apple TV with an own certificate
def _do_cert_install(jid, build_id, cert_id, pairing_id, options=None):
    from . import signing
    r = pairing._row(pairing_id)
    b = db.one("SELECT b.*, a.name AS app_name FROM builds b JOIN apps a ON a.id = b.app_id WHERE b.id=?", build_id)
    _event(jid, {"event": "progress", "message": "Signiere mit Zertifikat (zsign)"})
    srow = signing.request_sign(build_id, cert_id, options=options or {}, remember=False)
    while True:
        srow = db.one("SELECT * FROM signed WHERE id=?", srow["id"])
        if srow["status"] == "fertig":
            break
        if srow["status"] == "fehler":
            raise RuntimeError(f"Signieren fehlgeschlagen: {srow['error']}")
        time.sleep(1.5)
    stack = []
    try:
        _event(jid, {"event": "progress", "message": "Suche Apple TV im WLAN"})
        conn, _kind = pairing.wifi_conn_args(r["udid"], "", stack)
        pairing.run(["install", *conn, "--ipa", str(config.SIGNED_DIR / srow["path"])], timeout=3600,
                    on_event=lambda m: _event(jid, m),
                    on_start=lambda p: _jobs[jid].__setitem__("_proc", p))
    finally:
        for t in stack:
            t.__exit__()
    if is_appletv(r["udid"]):
        db.execute("INSERT OR REPLACE INTO device_installs(udid, bundle_id, build_id, cert_id, options, version, installed_at) "
                   "VALUES(?,?,?,?,?,?,?)", r["udid"], srow["bundle_id"], build_id, cert_id,
                   json.dumps(options or {}, sort_keys=True), b["version"], db.now())
        installed.note_installed(r["udid"], srow["bundle_id"], b)
    db.log_event("info", f"{b['app_name']} {b['version']} mit eigenem Zertifikat auf {r['name'] or r['udid']} installiert")
    return {"app_name": b["app_name"]}


def start_cert_install(build_id, cert_id, pairing_id, options=None) -> str:
    from . import certs
    b = db.one("SELECT * FROM builds WHERE id=?", int(build_id))
    c = db.one("SELECT * FROM certs WHERE id=?", int(cert_id))
    if not b or not c:
        raise LookupError("Build oder Zertifikat unbekannt")
    r = pairing._row(int(pairing_id))
    if "tvos" not in certs.platforms(c) and is_appletv(r["udid"]):
        raise ValueError("Das Provisioning-Profil dieses Zertifikats gilt nicht für tvOS – ein tvOS-Profil hinzufügen")
    return _spawn(_job("cert-install"), _do_cert_install, int(build_id), int(cert_id), int(pairing_id), options)


def ota_entry(token):
    """Sideload signed for Safari installation, by its token ('sl-…'), or None."""
    if not token.startswith("sl-"):
        return None
    s = db.one("SELECT * FROM sideloads WHERE ota_token=?", token)
    if not s or not s["ota_path"] or not (OTA_DIR / s["ota_path"]).exists():
        return None
    return s


def ota_manifest(s, base):
    import plistlib
    page = f"{base}/install/{s['ota_token']}"
    return plistlib.dumps({"items": [{
        "assets": [{"kind": "software-package", "url": f"{page}/app.ipa"},
                   {"kind": "display-image", "url": f"{page}/icon.png"},
                   {"kind": "full-size-image", "url": f"{page}/icon.png"}],
        "metadata": {"bundle-identifier": s["bundle_id"], "bundle-version": s["version"] or "1.0",
                     "kind": "software", "title": s["app_name"]},
    }]})


def _do_certs(jid, aid):
    res = _run(jid, _account(aid), ["certs"], timeout=900)
    own = config.PAIRING_HOST_NAME
    certs = sorted(res.get("certs") or [], key=lambda c: c.get("expires") or "")
    for c in certs:
        c["own"] = (c.get("machine_name") or "") == "ipa-source" or (c.get("machine_name") or "") == own
    return {"certs": certs}


def start_certs(aid) -> str:
    _account(aid)
    return _spawn(_job("certs", account_id=aid), _do_certs, aid)


def _do_revoke(jid, aid, serials):
    res = _run(jid, _account(aid), ["revoke", "--serial", ",".join(serials)], timeout=900)
    db.log_event("info", f"Apple-Zertifikat(e) widerrufen: {', '.join(serials)}")
    return res


def start_revoke(aid, serials) -> str:
    _account(aid)
    serials = [str(x).strip() for x in (serials or []) if re.fullmatch(r"[0-9A-Fa-f]{6,64}", str(x).strip())]
    if not serials:
        raise ValueError("Kein gültiges Zertifikat gewählt")
    return _spawn(_job("revoke", account_id=aid), _do_revoke, aid, serials)


def set_auto_refresh(sid, on: bool):
    db.execute("UPDATE sideloads SET auto_refresh=? WHERE id=?", int(bool(on)), sid)


def delete_sideload(sid):
    s = db.one("SELECT ota_path FROM sideloads WHERE id=?", sid)
    if s and s["ota_path"]:
        (OTA_DIR / s["ota_path"]).unlink(missing_ok=True)
    db.execute("DELETE FROM sideloads WHERE id=?", sid)


def refresh_now(sid) -> str:
    s = db.one("SELECT * FROM sideloads WHERE id=?", sid)
    if not s:
        raise LookupError("Eintrag unbekannt")
    return start_install(s["account_id"], 0, jloads(s["source"], {}), s["via"], bool(s["auto_refresh"]),
                         udid=s["udid"])



def start_refresh_all(udid: str = "") -> str:
    """Renew every Apple-ID app (not the Safari ones) one after another – for the iOS shortcut."""
    rows = db.all_("SELECT * FROM sideloads WHERE via != 'safari'" + (" AND udid=?" if udid else "") +
                   " ORDER BY expires_at", *([udid] if udid else []))
    if not rows:
        raise ValueError("Keine Apps zum Erneuern")
    if any(j["status"] == "läuft" and j["kind"] in ("install", "refresh-all") for j in _jobs.values()):
        raise ValueError("Es läuft bereits eine Installation – bitte warten")
    return _spawn(_job("refresh-all", total=len(rows), done=0, failed=0), _do_refresh_all, [r["id"] for r in rows])


def _do_refresh_all(jid, ids):
    j = _jobs[jid]
    failed = []
    for n, sid in enumerate(ids, 1):
        s = db.one("SELECT * FROM sideloads WHERE id=?", sid)
        if not s:
            continue
        name = s["app_name"] or s["bundle_id"]
        _event(jid, {"event": "progress", "progress": int((n - 1) * 100 / len(ids)),
                     "message": f"Erneuere {name} ({n}/{len(ids)})"})
        try:
            inner = refresh_now(sid)
            while _jobs[inner]["status"] == "läuft":
                if j.get("_cancelled"):
                    cancel(inner)
                    raise RuntimeError("abgebrochen")
                time.sleep(1)
            if _jobs[inner]["status"] != "fertig":
                raise RuntimeError(_jobs[inner]["error"] or _jobs[inner]["status"])
            j["done"] += 1
        except Exception as e:
            if j.get("_cancelled"):
                raise
            failed.append(f"{name}: {e}")
            j["failed"] += 1
            db.execute("UPDATE sideloads SET last_error=? WHERE id=?", str(e)[:500], sid)
    _event(jid, {"event": "progress", "progress": 100, "message": f"{j['done']} von {len(ids)} erneuert"})
    if failed:
        raise RuntimeError(f"{j['done']} von {len(ids)} erneuert – " + "; ".join(failed))
    return {"refreshed": j["done"]}

# ------------------------------------------------------------ scheduler
def _due():
    limit = (datetime.now(timezone.utc) + REFRESH_BEFORE).isoformat().replace("+00:00", "Z")
    return db.all_("SELECT * FROM sideloads WHERE auto_refresh=1 AND via != 'safari' AND (expires_at IS NULL OR expires_at < ?)", limit)


def _scheduler():
    time.sleep(120)
    while True:
        for s in _due():
            if any(j["status"] == "läuft" for j in _jobs.values()):
                break
            try:
                jid = refresh_now(s["id"])
                while _jobs[jid]["status"] == "läuft":
                    time.sleep(5)
                j = _jobs[jid]
                if j["status"] != "fertig":
                    db.execute("UPDATE sideloads SET last_error=? WHERE id=?", j["error"][:500], s["id"])
                    db.log_event("error", f"Automatische Erneuerung von {s['app_name']} fehlgeschlagen: {j['error']}")
            except Exception as e:
                db.execute("UPDATE sideloads SET last_error=? WHERE id=?", str(e)[:500], s["id"])
        time.sleep(3600)


def start():
    if helper():
        threading.Thread(target=_scheduler, daemon=True, name="appleid-refresh").start()
