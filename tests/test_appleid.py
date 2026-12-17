"""
Apple-ID sideloading with fake ipas-sideload / ipas-pair helpers.
Run: python tests/test_appleid.py
"""
import io
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PORT = 18769
BASE = f"http://127.0.0.1:{PORT}"
TOKEN = None
UDID = "00008110-001A2B3C4D5E801E"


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
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read())
        except Exception:
            return e.code, {}


def wait(path, answer=None):
    j = {}
    for _ in range(150):
        _, j = call("GET", path)
        if answer and j.get("need_2fa"):
            s, _ = call("POST", path + "/answer", {"response": answer})
            check(s == 200, "2FA-Code übermittelt")
            answer = None
        if j.get("status") != "läuft":
            return j
        time.sleep(0.1)
    raise SystemExit("job timeout")


def tiny_ipa():
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr("Payload/Side.app/Info.plist", plistlib.dumps({
            "CFBundleIdentifier": "com.example.sideload", "CFBundleName": "Side", "CFBundleDisplayName": "Side",
            "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1", "CFBundleExecutable": "Side"}))
        z.writestr("Payload/Side.app/Side", b"\0" * 64)
    return buf.getvalue()


def main():
    global TOKEN
    tmp = Path(tempfile.mkdtemp())
    fake = ROOT / "tests" / "fake_idevice"
    log = tmp / "sideload.jsonl"
    env = {**os.environ, "DATA_DIR": str(tmp / "data"), "NO_PROXY": "127.0.0.1", "IDEVICE_BIN_DIR": str(fake),
           "IPAS_PAIR_BIN": str(fake / "ipas-pair"), "IPAS_SIDELOAD_BIN": str(fake / "ipas-sideload"),
           "FAKE_SIDELOAD_LOG": str(log), "FAKE_SPECIAL": "SideStore+LiveContainer",
           "FAKE_PAIR_LOG": str(tmp / "pair.jsonl"), "ANISETTE_URL": "http://127.0.0.1:1",
           "ADMIN_USER": "admin", "ADMIN_PASSWORD": "password123", "GITHUB_TOKEN": ""}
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

        print("status")
        s, st = call("GET", "/api/v1/appleid")
        check(s == 200 and st["available"] and not st["anisette_ok"] and st["accounts"] == [], "Helper da, Anisette nicht erreichbar gemeldet")

        print("Anmeldung mit 2FA")
        s, d = call("POST", "/api/v1/appleid", {"email": "Zweit@Example.com", "password": "geheim"})
        check(s == 202, "gestartet")
        j = wait(f"/api/v1/appleid/jobs/{d['job']}", answer="123456")
        check(j["status"] == "fertig", f"angemeldet ({j.get('error')})")
        _, st = call("GET", "/api/v1/appleid")
        acc = st["accounts"][0]
        check(acc["email"] == "zweit@example.com" and acc["team_id"] == "TEAM123" and acc["name"] == "Test User", "Account mit Team gespeichert")
        raw = b"".join(f.read_bytes() for f in (tmp / "data").glob("ipa-source.db*"))
        check(b"geheim" not in raw, "Passwort verschlüsselt")
        s, _ = call("POST", f"/api/v1/appleid/jobs/{d['job']}/answer", {"response": "rm -rf /"})
        check(s == 400, "ungültige 2FA-Antwort abgelehnt")

        s, d = call("POST", "/api/v1/appleid", {"email": "falsch@example.com", "password": "nope"})
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        check(j["status"] == "fehler" and "Passwort" in j["error"], "falsches Passwort → Fehler")

        print("Pairing-Datei + Build")
        s, d = call("POST", "/api/v1/pairing/usb", {"udid": UDID, "kind": "lockdown"})
        j = wait(f"/api/v1/pairing/jobs/{d['job']}")
        pid = j["pairing_id"]
        s, up = call("PUT", "/api/v1/uploads?filename=Side.ipa", raw=tiny_ipa())
        check(s in (200, 201), f"IPA hochgeladen ({s})")
        build_id = (up.get("build") or {}).get("id") or up.get("build_id") or up.get("id")
        check(build_id, f"Build-ID ({list(up)})")

        print("Installation per WLAN (2FA schon vertraut)")
        s, d = call("POST", f"/api/v1/appleid/{acc['id']}/install",
                    {"pairing_id": pid, "source": {"kind": "build", "build_id": build_id}, "via": "wifi"})
        check(s == 202, "gestartet")
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        check(j["status"] == "fertig", f"installiert ({j.get('error')})")
        calls = [json.loads(x) for x in log.read_text().splitlines()]
        inst = [c for c in calls if c["cmd"] == "install"][-1]
        check(inst["ip"] == "192.168.1.50" and "udid" not in inst and inst["password"] == "geheim", "per WLAN mit gespeichertem Passwort")
        check(inst["tmpdir"] and inst["tmpdir"].startswith(str(tmp / "data")), "TMPDIR unter /data")
        pushes = [json.loads(x) for x in (tmp / "pair.jsonl").read_text().splitlines() if '"push"' in x]
        check(pushes and pushes[-1]["path"] == "SideStore/Documents/ALTPairingFile.mobiledevicepairing"
              and pushes[-1]["bundle"] == "com.example.sideload.TEAM123", "Pairing-Datei in SideStore (LiveContainer) geschrieben")
        _, st = call("GET", "/api/v1/appleid")
        sl = st["sideloads"]
        check(len(sl) >= 1 and sl[0]["auto_refresh"] and sl[0]["expires_at"] and sl[0]["bundle_id"].endswith("TEAM123"), "als installiert vermerkt")
        leftovers = [p for p in (tmp / "data" / "tmp").glob("*") if p.name.startswith(("pair-", "2fa-", "sideload-"))]
        check(not leftovers, f"keine Temp-Dateien übrig ({leftovers})")

        print("nur RPPairing (WLAN-Kopplung, ohne Lockdown-Datei)")
        s, d = call("POST", "/api/v1/pairing/wifi", {})
        j = wait(f"/api/v1/pairing/jobs/{d['job']}")
        check(j["status"] == "fertig", f"RPPairing per WLAN ({j.get('error')})")
        rp_id = j["pairing_id"]
        s, d = call("POST", f"/api/v1/appleid/{acc['id']}/install",
                    {"pairing_id": pid, "source": {"kind": "build", "build_id": build_id}, "via": "wifi"})
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        pdata = [json.loads(x) for x in (tmp / "pair.jsonl").read_text().splitlines() if '"push-data"' in x][-1]["data"]
        inst = [json.loads(x) for x in log.read_text().splitlines() if '"install"' in x][-1]
        check(j["status"] == "fertig" and pdata == "<plist>wifi-rp</plist>", f"beide vorhanden → nur RPPairing in SideStore ({pdata[:30]})")
        check("pairing" in inst and "rp" not in inst, "Installation weiter über klassische Datei (bewährter Weg)")
        s, _ = call("DELETE", f"/api/v1/pairing/{pid}")
        s, v = call("POST", f"/api/v1/pairing/{rp_id}/verify", {})
        check(s == 200 and v["ip"] == "192.168.1.50" and v["rp_port"] == 49152, f"WLAN prüfen nur mit RPPairing ({v})")
        s, d = call("POST", f"/api/v1/pairing/{rp_id}/push", {"bundle_id": "com.stik.sj", "path": "pairingFile.plist", "via": "wifi"})
        pcalls = [c for c in (json.loads(x) for x in (tmp / "pair.jsonl").read_text().splitlines()) if c["cmd"] == "push"]
        check(s == 200 and "rp" in pcalls[-1] and pcalls[-1]["port"] == "49152", "In App schreiben über Tunnel")
        _, st = call("GET", "/api/v1/appleid")
        dev = [x for x in st["devices"] if x["udid"] == UDID][0]
        check(dev["kinds"] == ["rp"] and dev["pairing_id"] == rp_id, "Geräteliste kennt RP-only-iPhone")
        s, d = call("POST", f"/api/v1/appleid/{acc['id']}/install",
                    {"pairing_id": rp_id, "source": {"kind": "build", "build_id": build_id}, "via": "wifi"})
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        inst = [json.loads(x) for x in log.read_text().splitlines() if '"install"' in x][-1]
        check(j["status"] == "fertig" and inst.get("rp") and inst["device-udid"] == UDID, f"Apple-ID-Installation über Tunnel ({j.get('error')})")
        push = [json.loads(x) for x in (tmp / "pair.jsonl").read_text().splitlines() if '"push"' in x][-1]
        check(push["path"].startswith("SideStore/Documents/") and push.get("rp"), "Pairing (RP) in SideStore geschrieben")

        print("per Safari (nur signieren)")
        s, d = call("POST", f"/api/v1/appleid/{acc['id']}/install",
                    {"pairing_id": 0, "udid": "00008120-00AABBCCDDEE0011", "source": {"kind": "build", "build_id": build_id}, "via": "safari"})
        check(s == 202, f"gestartet ({d})")
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        ota = (j.get("result") or {}).get("ota_url", "")
        check(j["status"] == "fertig" and ota.startswith("/install/sl-"), f"signiert, Link {ota} ({j.get('error')})")
        TOKEN_SAVE = TOKEN
        globals()["TOKEN"] = None
        page = urllib.request.urlopen(BASE + ota).read().decode()
        check("itms-services" in page or "HTTPS" in page, "Installationsseite ohne Anmeldung erreichbar")
        man = urllib.request.urlopen(BASE + ota + "/manifest.plist").read()
        check(b"com.example.sideload.TEAM123" in man and b"3.1" in man, "Manifest mit Bundle-ID und Version")
        ipa = urllib.request.urlopen(BASE + ota + "/app.ipa").read()
        check(ipa[:2] == b"PK", "IPA ladbar")
        globals()["TOKEN"] = TOKEN_SAVE
        _, st = call("GET", "/api/v1/appleid")
        sx = [x for x in st["sideloads"] if x["via"] == "safari"][0]
        check(sx["ota_url"] == ota and not sx["auto_refresh"], "als Safari-Eintrag ohne Auto-Erneuerung")
        s, _ = call("DELETE", f"/api/v1/sideloads/{sx['id']}")
        try:
            urllib.request.urlopen(BASE + ota)
            gone = False
        except urllib.error.HTTPError as e:
            gone = e.code == 404
        check(gone and not list((tmp / "data" / "appleid" / "ota").glob("*.ipa")), "Link und IPA nach Entfernen weg")

        print("Zertifikate")
        s, d = call("POST", f"/api/v1/appleid/{acc['id']}/certs", {})
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        certs = (j.get("result") or {}).get("certs") or []
        check(j["status"] == "fertig" and len(certs) == 2 and [c["own"] for c in certs] == [False, True], "Liste mit Herkunft")
        s, d = call("POST", f"/api/v1/appleid/{acc['id']}/revoke", {"serials": ["1A2B3C4D5E6F", "x; rm -rf"]})
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        rv = [json.loads(x) for x in log.read_text().splitlines() if '"revoke"' in x][-1]
        check(j["status"] == "fertig" and rv["serial"] == "1A2B3C4D5E6F", "nur gültige Seriennummer widerrufen")
        s, _ = call("POST", f"/api/v1/appleid/{acc['id']}/revoke", {"serials": []})
        check(s == 400, "leere Auswahl abgelehnt")

        print("Erneuern / Einstellungen")
        s, d = call("POST", f"/api/v1/sideloads/{sl[0]['id']}/refresh", {})
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        _, st = call("GET", "/api/v1/appleid")
        check(j["status"] == "fertig" and len(st["sideloads"]) == 1, "erneuert, kein Doppeleintrag")
        s, d = call("POST", "/api/v1/sideloads/refresh-all", None)
        j = wait(f"/api/v1/appleid/jobs/{d['job']}")
        check(s == 202 and j["status"] == "fertig" and j["done"] == len([x for x in st["sideloads"] if x["via"] != "safari"]),
              f"alle erneuern (Kurzbefehl) ({j.get('error')})")
        s, _ = call("PATCH", f"/api/v1/sideloads/{sl[0]['id']}", {"auto_refresh": False})
        _, st = call("GET", "/api/v1/appleid")
        check(not st["sideloads"][0]["auto_refresh"], "automatische Erneuerung abschaltbar")

        print("eigener Mac-Anisette-Server")
        import http.server, threading, plistlib
        dev_id = "6F2A1C3E-1B2D-4E5F-8A9B-0C1D2E3F4A5B"

        class Mac(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps({"client_info": "<iMacPro1,1> <macOS;15.6;24G84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
                                   "user_agent": "akd/1.0 CFNetwork/3826 Darwin/24.6.0", "device_id": dev_id,
                                   "server": "ipa-source-mac-anisette/1.0"}).encode()
                self.send_response(200); self.end_headers(); self.wfile.write(body)

            def log_message(self, *a):
                pass

        mac = http.server.HTTPServer(("127.0.0.1", 0), Mac)
        threading.Thread(target=mac.serve_forever, daemon=True).start()
        # server reads ANISETTE_URL at start → restart not possible here; use the module directly
        sys.path.insert(0, str(ROOT))
        os.environ["DATA_DIR"] = str(tmp / "data")
        from app import appleid as A
        info = A.mac_client_info(f"http://127.0.0.1:{mac.server_port}")
        check(info and info["device_id"] == dev_id, "Mac-Server erkannt")
        check(A.mac_client_info("http://127.0.0.1:1") is None, "kein Mac-Server → None")
        A._seed_mac_state(99, dev_id)
        st_file = tmp / "data" / "appleid" / "99" / "anisette-mac" / "anisette_state"
        state = plistlib.loads(st_file.read_bytes())
        import uuid as _u
        check(state["keychain_identifier"] == _u.UUID(dev_id).bytes and state["adi_pb"], "Client-Zustand mit Geräte-ID des Macs vorbereitet")
        check(str(_u.UUID(bytes=state["keychain_identifier"])).upper() == dev_id, "Rückrichtung: UUID aus keychain_identifier = Mac-ID")
        mac.shutdown()

        print("Entfernen")
        s, _ = call("DELETE", f"/api/v1/appleid/{acc['id']}")
        _, st = call("GET", "/api/v1/appleid")
        check(s == 200 and not [a for a in st["accounts"] if a["id"] == acc["id"]] and not st["sideloads"]
              and not (tmp / "data" / "appleid" / str(acc["id"])).exists(), "Account, Einträge und Zustand gelöscht")
        print("ALL OK")
    finally:
        srv.terminate()


if __name__ == "__main__":
    main()
