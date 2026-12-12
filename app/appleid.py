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

from . import config, db, pairing, store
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
# where SideStore looks for its pairing file after install (relative to Documents)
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


def status():
    return {
        "available": bool(helper()), "anisette_url": anisette_url(), "anisette_ok": anisette_ok(),
        "anisette_mac": bool(mac_client_info()),
        "accounts": [public(a) for a in db.all_("SELECT * FROM apple_accounts ORDER BY email")],
        "sideloads": [sideload_public(s) for s in db.all_(
            "SELECT s.*, a.email FROM sideloads s JOIN apple_accounts a ON a.id = s.account_id "
            "ORDER BY s.expires_at")],
        "sources": {k: v[0] for k, v in SOURCES.items()},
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
    db.execute("DELETE FROM sideloads WHERE account_id=?", aid)
    db.execute("DELETE FROM apple_accounts WHERE id=?", aid)
    shutil.rmtree(config.DATA_DIR / "appleid" / str(int(aid)), ignore_errors=True)


# ---------------------------------------------------------------- install
def sideload_public(s):
    src = jloads(s["source"], {})
    return {"id": s["id"], "account_id": s["account_id"], "email": s["email"] if "email" in s.keys() else "",
            "udid": s["udid"], "device": s["device"], "source": src, "app_name": s["app_name"],
            "bundle_id": s["bundle_id"], "via": s["via"], "auto_refresh": bool(s["auto_refresh"]),
            "installed_at": s["installed_at"], "expires_at": s["expires_at"], "last_error": s["last_error"]}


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


def _do_install(jid, aid, pairing_id, source, via, auto_refresh):
    a = _account(aid)
    lock = pairing._row(pairing_id)
    if lock["kind"] != "lockdown":
        lock = pairing._lockdown_row(lock["udid"])
    stack = []
    tmp = config.TMP_DIR / f"sideload-{uuid.uuid4().hex}.ipa"
    try:
        ipa, name = _resolve_ipa(jid, source, str(tmp))
        lockfile = _TmpFile(_dec(lock["data_enc"]))
        stack.append(lockfile)
        if via == "usb":
            conn = ["--udid", lock["udid"]]
        else:
            _event(jid, {"event": "progress", "message": "Suche iPhone im WLAN"})
            ip = pairing.verify_wifi(lock["id"])["ip"]
            conn = ["--ip", ip, "--pairing", lockfile.path]
        res = _run(jid, a, ["install", "--ipa", ipa, *conn, "--embed-pairing", lockfile.path], timeout=3600)
    finally:
        for t in stack:
            t.__exit__()
        tmp.unlink(missing_ok=True)

    special = res.get("special") or ""
    target = PAIRING_TARGET.get(special)
    if target and res.get("bundle_id"):
        _event(jid, {"event": "progress", "message": "Schreibe Pairing-Datei in SideStore"})
        try:
            pairing.push(lock["id"], res["bundle_id"], target, via=via, name=name)
        except Exception as e:
            _jobs[jid]["log"].append(f"Pairing-Datei nicht geschrieben: {e} – SideStore fragt dann beim Start danach")

    src = json.dumps(source, sort_keys=True)
    with db.tx() as c:
        c.execute(
            "INSERT INTO sideloads(account_id, udid, device, source, app_name, bundle_id, via, auto_refresh, "
            "installed_at, expires_at, last_error) VALUES (?,?,?,?,?,?,?,?,?,?, '') "
            "ON CONFLICT(account_id, udid, source) DO UPDATE SET device=excluded.device, app_name=excluded.app_name, "
            "bundle_id=excluded.bundle_id, via=excluded.via, auto_refresh=excluded.auto_refresh, "
            "installed_at=excluded.installed_at, expires_at=excluded.expires_at, last_error=''",
            (aid, res.get("udid") or lock["udid"], res.get("device", ""), src, name, res.get("bundle_id", ""),
             via, int(bool(auto_refresh)), db.now(), _expires()))
    db.execute("UPDATE apple_accounts SET team_id=?, team_name=?, last_login=?, last_error='' WHERE id=?",
               res.get("team_id", ""), res.get("team") or "", db.now(), aid)
    db.log_event("info", f"{name} mit Apple-ID {a['email']} auf {res.get('device') or lock['udid']} installiert")
    return {"bundle_id": res.get("bundle_id"), "special": special, "app_name": name}


def start_install(aid, pairing_id, source: dict, via="wifi", auto_refresh=True) -> str:
    _account(aid)
    pairing._row(pairing_id)
    if via not in ("usb", "wifi"):
        raise ValueError("via muss usb oder wifi sein")
    if source.get("kind") not in (*SOURCES, "build", "url"):
        raise ValueError("Unbekannte Quelle")
    source = {k: v for k, v in source.items() if k in ("kind", "channel", "build_id", "url")}
    return _spawn(_job("install", account_id=aid), _do_install, aid, int(pairing_id), source, via, auto_refresh)


def set_auto_refresh(sid, on: bool):
    db.execute("UPDATE sideloads SET auto_refresh=? WHERE id=?", int(bool(on)), sid)


def delete_sideload(sid):
    db.execute("DELETE FROM sideloads WHERE id=?", sid)


def refresh_now(sid) -> str:
    s = db.one("SELECT * FROM sideloads WHERE id=?", sid)
    if not s:
        raise LookupError("Eintrag unbekannt")
    lock = db.one("SELECT id FROM pairings WHERE udid=? AND kind='lockdown'", s["udid"])
    if not lock:
        raise LookupError("Keine Pairing-Datei für dieses iPhone – einmal per USB erzeugen")
    return start_install(s["account_id"], lock["id"], jloads(s["source"], {}), s["via"], bool(s["auto_refresh"]))


# ------------------------------------------------------------ scheduler
def _due():
    limit = (datetime.now(timezone.utc) + REFRESH_BEFORE).isoformat().replace("+00:00", "Z")
    return db.all_("SELECT * FROM sideloads WHERE auto_refresh=1 AND (expires_at IS NULL OR expires_at < ?)", limit)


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
