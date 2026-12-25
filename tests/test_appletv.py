"""
tvOS support: platform detection, v10 migration, separate feeds, Apple TV pairing and installs
(Apple-ID and own certificate) with fake helpers.
Run: python tests/test_appletv.py
"""
import datetime
import io
import json
import os
import plistlib
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
PORT = 18770
BASE = f"http://127.0.0.1:{PORT}"
TOKEN = None
TV_UDID = "00008110-000A11B22C33D44E"


def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond:
        raise SystemExit(1)


def call(method, path, body=None, raw=None):
    h = {"Authorization": f"Bearer {TOKEN}"} if TOKEN else {}
    data = raw
    if body is not None:
        data = json.dumps(body).encode()
        h["Content-Type"] = "application/json"
    if raw is not None:
        h["Content-Type"] = "application/octet-stream"
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req) as r:
            body = r.read()
            return r.status, (json.loads(body) if body[:1] in (b"{", b"[") else body)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read())
        except Exception:
            return e.code, {}


def ipa(bundle, platform, version="1.0", name="App"):
    info = {"CFBundleIdentifier": bundle, "CFBundleName": name, "CFBundleShortVersionString": version,
            "CFBundleVersion": version, "CFBundleExecutable": name}
    if platform == "tvos":
        info.update({"UIDeviceFamily": [3], "CFBundleSupportedPlatforms": ["AppleTVOS"],
                     "DTPlatformName": "appletvos", "CFBundleIcons": {"CFBundlePrimaryIcon": "App Icon"}})
    else:
        info.update({"UIDeviceFamily": [1, 2], "CFBundleSupportedPlatforms": ["iPhoneOS"]})
    b = io.BytesIO()
    with zipfile.ZipFile(b, "w") as z:
        z.writestr(f"Payload/{name}.app/Info.plist", plistlib.dumps(info))
        z.writestr(f"Payload/{name}.app/{name}", b"\0" * 32)
    return b.getvalue()


def wait(path, pin=None):
    j = {}
    for _ in range(200):
        _, j = call("GET", path)
        if pin and j.get("need_pin"):
            s, _ = call("POST", path + "/pin", {"pin": pin})
            check(s == 200, "PIN übermittelt")
            pin = None
        if j.get("status") != "läuft":
            return j
        time.sleep(0.1)
    raise SystemExit("job timeout")


def test_migration(tmp):
    print("Migration v9 → v10 (apps eindeutig pro Plattform, Builds bleiben)")
    os.environ["DATA_DIR"] = str(tmp / "mig")
    import importlib
    from app import config, db
    importlib.reload(config)
    importlib.reload(db)
    full = db.SCHEMA
    db.SCHEMA = full[:9]
    db.init()
    ts = db.now()
    aid = db.execute("INSERT INTO apps(bundle_id, name, created_at, updated_at) VALUES('x.y', 'X', ?, ?)", ts, ts)
    db.execute("INSERT INTO builds(app_id, origin, origin_ref, version, build_version, size, sha256, date, "
               "filename, path, created_at) VALUES(?, 'upload', 'r', '1', '1', 1, 's', ?, 'f', 'p', ?)", aid, ts, ts)
    db.SCHEMA = full
    db.init()
    c = sqlite3.connect(config.DB_PATH)
    check(c.execute("SELECT COUNT(*) FROM builds").fetchone()[0] == 1, "Build nach Umbau noch da")
    check(c.execute("SELECT platform FROM apps").fetchone()[0] == "ios", "App bekommt Plattform ios")
    c.execute("INSERT INTO apps(bundle_id, platform, name, created_at, updated_at) VALUES('x.y', 'tvos', 'X', 'a', 'a')")
    try:
        c.execute("INSERT INTO apps(bundle_id, platform, name, created_at, updated_at) VALUES('x.y', 'tvos', 'X', 'a', 'a')")
        dup = False
    except sqlite3.IntegrityError:
        dup = True
    check(dup, "gleiche Bundle-ID je Plattform einmal erlaubt")
    check(c.execute("PRAGMA foreign_key_check").fetchall() == [], "Fremdschlüssel intakt")


def main():
    global TOKEN
    tmp = Path(tempfile.mkdtemp())
    test_migration(tmp)
    fake = ROOT / "tests" / "fake_idevice"
    slog, plog = tmp / "sideload.jsonl", tmp / "pair.jsonl"
    env = {**os.environ, "DATA_DIR": str(tmp / "data"), "NO_PROXY": "127.0.0.1", "IDEVICE_BIN_DIR": str(fake),
           "IPAS_PAIR_BIN": str(fake / "ipas-pair"), "IPAS_SIDELOAD_BIN": str(fake / "ipas-sideload"),
           "ZSIGN_BIN": str(fake / "zsign"), "FAKE_SIDELOAD_LOG": str(slog), "FAKE_PAIR_LOG": str(plog),
           "FAKE_TV_APPS": str(tmp / "tv.json"),
           "ANISETTE_URL": "http://127.0.0.1:1", "ADMIN_USER": "admin", "ADMIN_PASSWORD": "password123", "GITHUB_TOKEN": ""}
    srv = subprocess.Popen([sys.executable, "-m", "uvicorn", "app.main:app", "--port", str(PORT)], cwd=ROOT, env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
    try:
        for _ in range(50):
            try:
                urllib.request.urlopen(BASE + "/healthz")
                break
            except Exception:
                time.sleep(0.2)
        _, d = call("POST", "/api/v1/auth/token", {"username": "admin", "password": "password123", "name": "t"})
        TOKEN = d["token"]

        print("Plattform-Erkennung und Feeds")
        s, up_ios = call("PUT", "/api/v1/uploads?filename=Vogel.ipa", raw=ipa("de.k.vogel", "ios", name="Vogel"))
        s, up_tv = call("PUT", "/api/v1/uploads?filename=Vogel-tvOS.ipa", raw=ipa("de.k.vogel", "tvos", name="Vogel"))
        check(s in (200, 201), f"tvOS-IPA importiert ({s})")
        _, d = call("GET", "/api/v1/apps")
        apps = d["apps"]
        check(sorted(a["platform"] for a in apps) == ["ios", "tvos"], "gleiche Bundle-ID → zwei Apps (iOS, tvOS)")
        tv_app = [a for a in apps if a["platform"] == "tvos"][0]
        TOKEN_SAVE, TOKEN = TOKEN, None
        ios_feed = json.loads(urllib.request.urlopen(BASE + "/apps.json").read())
        tv_feed = json.loads(urllib.request.urlopen(BASE + "/apps-tvos.json").read())
        legacy = json.loads(urllib.request.urlopen(BASE + "/apps-legacy.json").read())
        TOKEN = TOKEN_SAVE
        check(len(ios_feed["apps"]) == 1 and len(legacy["apps"]) == 1, "iPhone-Feeds ohne Apple-TV-App")
        check(len(tv_feed["apps"]) == 1 and tv_feed["identifier"].endswith(".tvos") and tv_feed["sourceURL"].endswith("/apps-tvos.json"),
              "eigener tvOS-Feed")
        s, icon = call("GET", f"/icons/{tv_app['id']}.png")
        check(s in (200, 404), "Icon-Route für tvOS-App ok")

        print("Apple TV koppeln (PIN vom Fernseher)")
        s, d = call("GET", "/api/v1/pairing/discover?timeout=1")
        tv = [x for x in d["services"] if x["type"] == "remotepairing-manual-pairing"]
        check(len(tv) == 1 and tv[0]["port"] == 49200, "Apple TV im Kopplungsmodus gefunden")
        s, d = call("POST", "/api/v1/pairing/atv", {"ip": "192.168.1.60", "port": 49200})
        j = wait(f"/api/v1/pairing/jobs/{d['job']}", pin="4711")
        check(j["status"] == "fertig", f"gekoppelt ({j.get('error')})")
        _, p = call("GET", f"/api/v1/pairing/{j['pairing_id']}")
        check(p["udid"] == TV_UDID and p["device_class"] == "appletv" and p["name"] == "Wohnzimmer" and p["kind"] == "rp",
              f"UDID und Name über den Tunnel ({p['udid']}, {p['name']})")
        tv_pid = p["id"]
        dbf = next((tmp / "data").rglob("*.db"))
        c = sqlite3.connect(dbf)
        c.execute("UPDATE pairings SET udid='appletv-192.168.1.60', name='', ios='' WHERE id=?", (tv_pid,))
        c.commit(); c.close()
        s, d = call("POST", f"/api/v1/pairing/{tv_pid}/verify", {})
        _, p = call("GET", f"/api/v1/pairing/{tv_pid}")
        check(s == 200 and p["udid"] == TV_UDID and p["name"] == "Wohnzimmer" and p["ios"] == "26.2",
              f"„WLAN prüfen“ holt echte UDID nach ({s}, {p['udid']})")
        s, d = call("POST", "/api/v1/pairing/atv", {"ip": "192.168.1.60", "port": 49200})
        j = wait(f"/api/v1/pairing/jobs/{d['job']}", pin="0000")
        check(j["status"] == "fehler" and "PIN" in j["error"], "falsche PIN → Fehler")

        print("Apple TV: Installieren mit Apple-ID")
        s, d = call("POST", "/api/v1/appleid", {"email": "tv@example.com", "password": "geheim"})
        jj = d["job"]
        for _ in range(100):
            _, j = call("GET", f"/api/v1/appleid/jobs/{jj}")
            if j.get("need_2fa"):
                call("POST", f"/api/v1/appleid/jobs/{jj}/answer", {"response": "123456"})
            if j["status"] != "läuft":
                break
            time.sleep(0.1)
        _, st = call("GET", "/api/v1/appleid")
        acc = st["accounts"][0]["id"]
        check(any(x["device_class"] == "appletv" for x in st["devices"]), "Apple TV in Geräteliste")
        tv_build = [b for b in call("GET", f"/api/v1/apps/{tv_app['id']}")[1]["builds"]][0]
        check(tv_build["platform"] == "tvos", "Build als tvOS markiert")
        s, d = call("POST", "/api/v1/appletv/install", {"build_id": tv_build["id"], "pairing_id": tv_pid,
                                                        "method": "appleid", "account_id": acc})
        check(s == 202, f"gestartet ({d})")
        for _ in range(150):
            _, j = call("GET", f"/api/v1/appleid/jobs/{d['job']}")
            if j["status"] != "läuft":
                break
            time.sleep(0.1)
        inst = [json.loads(x) for x in slog.read_text().splitlines() if '"install"' in x][-1]
        check(j["status"] == "fertig" and inst.get("platform") == "tvos" and inst.get("rp")
              and inst["device-udid"] == TV_UDID and "embed-pairing" not in inst,
              f"über Tunnel mit --platform tvos, ohne Pairing-Einbau ({j.get('error')})")
        s, d = call("POST", f"/api/v1/appleid/{acc}/install", {"pairing_id": tv_pid, "via": "usb",
                                                               "source": {"kind": "build", "build_id": tv_build["id"]}})
        check(s == 400, "Apple TV nur per WLAN")

        print("Apple TV: Installieren mit eigenem Zertifikat (tvOS-Profil)")
        from cryptography import x509
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import rsa
        from cryptography.hazmat.primitives.serialization import pkcs12
        from cryptography.x509.oid import NameOID
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Apple Development: Test (ABCDE12345)"),
                          x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME, "TEAM123456")])
        now = datetime.datetime.now(datetime.timezone.utc)
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
                .serial_number(1).not_valid_before(now).not_valid_after(now + datetime.timedelta(days=300))
                .sign(key, hashes.SHA256()))
        p12 = pkcs12.serialize_key_and_certificates(b"t", key, cert, None, serialization.BestAvailableEncryption(b"pw"))

        def profile(platform):
            return plistlib.dumps({"Name": f"{platform} Profile", "UUID": f"uuid-{platform}", "TeamIdentifier": ["TEAM123456"],
                                   "TeamName": "Test", "ExpirationDate": now + datetime.timedelta(days=200), "Platform": [platform],
                                   "ProvisionedDevices": [TV_UDID], "DeveloperCertificates": [cert.public_bytes(serialization.Encoding.DER)],
                                   "Entitlements": {"application-identifier": "TEAM123456.*", "get-task-allow": True}})
        for plat in ("iOS", "tvOS"):
            bnd = "----ipas" + plat
            parts = []
            for k, v in (("name", plat), ("password", "pw")):
                parts.append(f'--{bnd}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
            for k, fn, v in (("p12", "c.p12", p12), ("profile", "p.mobileprovision", profile(plat))):
                parts.append(f'--{bnd}\r\nContent-Disposition: form-data; name="{k}"; filename="{fn}"\r\n'
                             f'Content-Type: application/octet-stream\r\n\r\n'.encode() + v + b"\r\n")
            body = b"".join(parts) + f"--{bnd}--\r\n".encode()
            req = urllib.request.Request(BASE + "/api/v1/certs", data=body, method="POST", headers={
                "Authorization": f"Bearer {TOKEN}", "Content-Type": f"multipart/form-data; boundary={bnd}"})
            try:
                with urllib.request.urlopen(req) as r:
                    s, d = r.status, json.loads(r.read())
            except urllib.error.HTTPError as e:
                s, d = e.code, e.read()
            check(s in (200, 201), f"Zertifikat mit {plat}-Profil angelegt ({s} {str(d)[:120]})")
        _, cs = call("GET", "/api/v1/certs")
        plats = {c["name"]: c["platforms"] for c in cs["certs"]}
        check(plats == {"iOS": ["ios"], "tvOS": ["tvos"]}, f"Plattform der Profile erkannt ({plats})")
        ios_cert = [c for c in cs["certs"] if c["name"] == "iOS"][0]["id"]
        tv_cert = [c for c in cs["certs"] if c["name"] == "tvOS"][0]["id"]
        s, d = call("POST", "/api/v1/appletv/install", {"build_id": tv_build["id"], "pairing_id": tv_pid, "method": "cert", "cert_id": ios_cert})
        check(s == 400, "iOS-Profil fürs Apple TV abgelehnt")
        s, d = call("POST", "/api/v1/appletv/install", {"build_id": tv_build["id"], "pairing_id": tv_pid, "method": "cert", "cert_id": tv_cert})
        check(s == 202, f"gestartet ({d})")
        for _ in range(300):
            _, j = call("GET", f"/api/v1/appleid/jobs/{d['job']}")
            if j["status"] != "läuft":
                break
            time.sleep(0.1)
        pin = [json.loads(x) for x in plog.read_text().splitlines()]
        inst = [c for c in pin if c["cmd"] == "install"]
        check(j["status"] == "fertig" and inst and inst[-1].get("rp") and inst[-1]["ip"] == "192.168.1.60",
              f"signiert und über Tunnel installiert ({j.get('error')})")

        print("Apple TV: installierte Apps, Updates, Deinstallieren")
        P = f"/api/v1/pairing/{tv_pid}/installed"

        def job_wait(jid):
            for _ in range(300):
                _, j = call("GET", f"/api/v1/appleid/jobs/{jid}")
                if j["status"] != "läuft":
                    return j
                time.sleep(0.1)

        def tv_has(*apps):
            (tmp / "tv.json").write_text(json.dumps([{"bundle_id": b, "name": n, "bundle_name": n, "version": v, "build": v} for b, n, v in apps]))

        s, d = call("GET", P)
        check(s == 200 and d["checked_at"] is None and d["apps"] == [], "noch nie gelesen → leer")
        _, st = call("GET", "/api/v1/appleid")
        side = [x for x in st["sideloads"] if x["udid"] == TV_UDID][0]
        abid = side["bundle_id"]
        tv_has(("de.k.vogel", "Vogel", "1.0"), (abid, "Vogel", "1.0"), ("com.plexapp.plex", "Plex", "8.1"))
        s, d = call("POST", P, {})
        m = {a["bundle_id"]: a for a in d["apps"]}
        check(s == 200 and d["checked_at"] and len(m) == 3, f"Liste über WLAN gelesen ({s} {str(d)[:200]})")
        check(m["de.k.vogel"]["app_id"] == tv_app["id"] and m["de.k.vogel"]["origin"]["method"] == "cert", "Zertifikat-App erkannt (tvOS-Eintrag, nicht iOS)")
        check(m[abid]["app_id"] == tv_app["id"] and m[abid]["origin"]["method"] == "appleid", f"Apple-ID-App erkannt ({abid})")
        check(m["com.plexapp.plex"]["app_id"] is None and not any(a["update"] for a in d["apps"]), "fremde App ohne Zuordnung, keine Updates")
        call("PUT", "/api/v1/uploads?filename=Vogel2.ipa", raw=ipa("de.k.vogel", "ios", "9.0", name="Vogel"))
        check(not any(a["update"] for a in call("GET", P)[1]["apps"]), "neue iOS-Version ist kein Apple-TV-Update")
        time.sleep(1.1)
        s, up2 = call("PUT", "/api/v1/uploads?filename=Vogel-tvOS2.ipa", raw=ipa("de.k.vogel", "tvos", "1.1", name="Vogel"))
        m = {a["bundle_id"]: a for a in call("GET", P)[1]["apps"]}
        check(m["de.k.vogel"]["update"] and m[abid]["update"] and m[abid]["latest"]["version"] == "1.1", "Update erkannt, ohne das Apple TV zu fragen")
        s, d = call("POST", P + "/update", {"bundle_id": "com.plexapp.plex"})
        check(s == 404, f"fremde App lässt sich nicht aktualisieren ({s})")
        s, d = call("POST", P + "/update", {"bundle_id": "de.k.vogel"})
        j = job_wait(d["job"])
        m = {a["bundle_id"]: a for a in call("GET", P)[1]["apps"]}
        check(j["status"] == "fertig" and m["de.k.vogel"]["version"] == "1.1" and not m["de.k.vogel"]["update"] and m[abid]["update"],
              f"Update mit gleichem Zertifikat ({j.get('error')})")
        s, d = call("POST", P + "/update", {"bundle_id": abid})
        j = job_wait(d["job"])
        m = {a["bundle_id"]: a for a in call("GET", P)[1]["apps"]}
        _, st = call("GET", "/api/v1/appleid")
        rows = [x for x in st["sideloads"] if x["bundle_id"] == abid and x["udid"] == TV_UDID]
        check(j["status"] == "fertig" and not m[abid]["update"] and len(rows) == 1 and rows[0]["auto_refresh"],
              f"Update mit gleicher Apple-ID ({j.get('error')})")
        s, d = call("POST", P + "/uninstall", {"bundle_id": abid})
        _, st = call("GET", "/api/v1/appleid")
        check(s == 200 and abid not in [a["bundle_id"] for a in d["apps"]] and not [x for x in st["sideloads"] if x["bundle_id"] == abid and x["udid"] == TV_UDID],
              f"deinstalliert, wird nicht mehr automatisch erneuert ({s})")
        s, d = call("POST", P + "/uninstall", {"bundle_id": "gibt.es.nicht"})
        check(s == 502 and len(call("GET", P)[1]["apps"]) == 2, "Fehler vom Gerät: Liste bleibt")
        s, d = call("POST", P + "/uninstall", {"bundle_id": "--udid x"})
        check(s == 400, "ungültige Bundle-ID abgelehnt")
        s, d = call("POST", "/api/v1/pairing/import", {"kind": "rp", "data_b64": "eA==", "udid": "00008110-001A2B3C4D5E801E", "name": "iPhone", "model": "iPhone17,1"})
        s, d = call("GET", f"/api/v1/pairing/{d.get('id')}/installed")
        check(s == 400, f"nur für Apple TV ({s})")
        print("ALL OK")
    finally:
        srv.terminate()


if __name__ == "__main__":
    main()
