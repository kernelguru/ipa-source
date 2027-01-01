"""
Server-side signing: certificate upload, zsign, OTA manifest, USB install (fake libimobiledevice).
Needs `zsign` (set ZSIGN_BIN) and the `openssl` CLI to create a throw-away test certificate.
Run: ZSIGN_BIN=/path/to/zsign python tests/test_signing.py
"""
import datetime
import hashlib
import json
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))
from make_ipa import make  # noqa: E402

ZSIGN = os.environ.get("ZSIGN_BIN") or shutil.which("zsign")
TWEAK = os.environ.get("IPAS_TWEAK_BIN") or str(ROOT / "helpers/ipas-tweak/target/release/ipas-tweak")
PORT = 18766
BASE = f"http://127.0.0.1:{PORT}"
TOKEN = None


def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond:
        raise SystemExit(1)


def call(method, path, body=None, raw=None, headers=None):
    h = {"Authorization": f"Bearer {TOKEN}", **(headers or {})} if TOKEN else dict(headers or {})
    data = raw
    if body is not None:
        data = json.dumps(body).encode()
        h["Content-Type"] = "application/json"
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req) as r:
            p = r.read()
            return r.status, (json.loads(p) if r.headers.get_content_type().endswith("json") else p)
    except urllib.error.HTTPError as e:
        p = e.read()
        try:
            return e.code, json.loads(p)
        except Exception:
            return e.code, p


def multipart(fields):
    bnd = uuid.uuid4().hex
    out = b""
    for name, value, filename in fields:
        out += f"--{bnd}\r\nContent-Disposition: form-data; name=\"{name}\"".encode()
        if filename:
            out += f"; filename=\"{filename}\"\r\nContent-Type: application/octet-stream".encode()
        out += b"\r\n\r\n" + (value if isinstance(value, bytes) else value.encode()) + b"\r\n"
    return out + f"--{bnd}--\r\n".encode(), {"Content-Type": f"multipart/form-data; boundary={bnd}"}


def make_cert(d: Path, udid: str):
    """CA + leaf certificate + p12 + signed mobileprovision (zsign needs an issuer chain)."""
    run = lambda *a: subprocess.run(a, cwd=d, check=True, capture_output=True)
    run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-out", "ca.pem",
        "-days", "30", "-subj", "/CN=Test CA")
    run("openssl", "req", "-newkey", "rsa:2048", "-nodes", "-keyout", "key.pem", "-out", "leaf.csr",
        "-subj", "/UID=TEAM123456/CN=Apple Development: Test (ABC)/OU=TEAM123456/O=Test")
    (d / "ext.cnf").write_text("keyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n")
    run("openssl", "x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial",
        "-out", "cert.pem", "-days", "30", "-extfile", "ext.cnf")
    run("openssl", "pkcs12", "-export", "-inkey", "key.pem", "-in", "cert.pem", "-certfile", "ca.pem",
        "-out", "test.p12", "-passout", "pass:pw123")
    der = subprocess.run(["openssl", "x509", "-in", "cert.pem", "-outform", "DER"], cwd=d, check=True,
                         capture_output=True).stdout
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
    (d / "profile.plist").write_bytes(plistlib.dumps({
        "Name": "Test Profile", "UUID": str(uuid.uuid4()), "TeamIdentifier": ["TEAM123456"], "TeamName": "Test",
        "ExpirationDate": now + datetime.timedelta(days=20), "CreationDate": now, "DeveloperCertificates": [der],
        "ProvisionedDevices": [udid], "Entitlements": {"application-identifier": "TEAM123456.*", "get-task-allow": True}}))
    run("openssl", "cms", "-sign", "-in", "profile.plist", "-signer", "cert.pem", "-inkey", "key.pem",
        "-outform", "DER", "-nodetach", "-binary", "-out", "test.mobileprovision")


def main():
    global TOKEN
    if not ZSIGN or not shutil.which("openssl"):
        print("SKIP: zsign or openssl not available")
        return
    macho = Path(os.environ.get("TEST_MACHO", ROOT / "fixes/bin/FilePickerFix.dylib"))
    if not os.access(TWEAK, os.X_OK):
        print("SKIP: ipas-tweak not built (cargo build --release in helpers/ipas-tweak)")
        return
    if not macho.exists():
        print("SKIP: no arm64 Mach-O for the test app (set TEST_MACHO)")
        return
    tmp = Path(tempfile.mkdtemp())
    udid = "00008110-001A2B3C4D5E801E"
    make_cert(tmp, udid)
    make(tmp / "base.ipa", "de.test.signing", "2.1", "21", "SignTest")
    with zipfile.ZipFile(tmp / "base.ipa") as z, zipfile.ZipFile(tmp / "app.ipa", "w", zipfile.ZIP_DEFLATED) as o:
        # a Metal pipeline archive: Mach-O for the GPU, without __LINKEDIT and code signature
        seg = struct.pack("<II16sQQQQIIII", 0x19, 72, b"__AIR_DATA", 0, 4096, 0, 4096, 7, 7, 0, 0)
        gpu = (struct.pack("<IIIIIIII", 0xFEEDFACF, 0x01000013, 0, 0xD, 1, len(seg), 0, 0) + seg).ljust(8192, b"\0")
        o.writestr("Payload/T.app/pso/gpu.metallib", gpu)
        for i in z.infolist():
            o.writestr(i, macho.read_bytes() if i.filename == "Payload/T.app/T" else z.read(i))

    fake = ROOT / "tests" / "fake_idevice"
    fixes = tmp / "fixes"
    fixes.mkdir()
    for f in ("FilePickerFix.dylib", "ElleKit.dylib"):
        shutil.copy(ROOT / "fixes/bin" / f, fixes / f)
    env = {**os.environ, "DATA_DIR": str(tmp / "data"), "BASE_URL": "https://apps.example.test", "NO_PROXY": "127.0.0.1",
           "ZSIGN_BIN": ZSIGN, "IDEVICE_BIN_DIR": str(fake), "FAKE_USBMUXD_HANG": str(tmp / "usbmuxd-hang"), "FIXES_DIR": str(fixes), "IDEVICEINSTALLER_BIN": str(fake / "ideviceinstaller"),
           "IPAS_TWEAK_BIN": TWEAK, "ADMIN_USER": "admin", "ADMIN_PASSWORD": "password123", "GITHUB_TOKEN": ""}
    srv = subprocess.Popen([sys.executable, "-m", "uvicorn", "app.main:app", "--port", str(PORT)], cwd=ROOT, env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(50):
            try:
                urllib.request.urlopen(BASE + "/healthz")
                break
            except Exception:
                time.sleep(0.2)
        st, d = call("POST", "/api/v1/auth/token", {"username": "admin", "password": "password123"})
        TOKEN = d["token"]

        mp, h = multipart([("name", "Test", None), ("password", "wrong", None),
                           ("p12", (tmp / "test.p12").read_bytes(), "t.p12"),
                           ("profile", (tmp / "test.mobileprovision").read_bytes(), "t.mobileprovision")])
        st, d = call("POST", "/api/v1/certs", raw=mp, headers=h)
        check(st == 400, "wrong p12 password rejected")
        mp, h = multipart([("name", "Test", None), ("password", "pw123", None),
                           ("p12", (tmp / "test.p12").read_bytes(), "t.p12"),
                           ("profile", (tmp / "test.mobileprovision").read_bytes(), "t.mobileprovision")])
        st, cert = call("POST", "/api/v1/certs", raw=mp, headers=h)
        check(st == 201 and cert["profile_type"] == "development" and cert["devices"] == [udid], "certificate stored")
        check(oct((tmp / "data" / "certs" / str(cert["id"]) / "cert.p12").stat().st_mode)[-3:] == "600", "p12 file mode 600")

        st, d = call("PUT", "/api/v1/uploads?filename=app.ipa", raw=(tmp / "app.ipa").read_bytes())
        build_id = d["build"]["id"]
        d0 = d
        st, s = call("POST", f"/api/v1/builds/{build_id}/sign", {})
        check(st == 202, "sign job queued")
        for _ in range(60):
            st, s = call("GET", f"/api/v1/signed/{s['id']}")
            if s["status"] in ("fertig", "fehler"):
                break
            time.sleep(0.25)
        check(s["status"] == "fertig", f"signed ({s.get('error')})")
        check(s["itms_url"].startswith("itms-services://?action=download-manifest&url=https%3A%2F%2Fapps.example.test"),
              "itms-services link")
        token = s["install_page"].rsplit("/", 1)[1]
        st, man = call("GET", f"/install/{token}/manifest.plist")
        man = plistlib.loads(man)["items"][0]
        check(man["metadata"]["bundle-identifier"] == "de.test.signing"
              and man["assets"][0]["url"].endswith(f"/install/{token}/app.ipa"), "OTA manifest")
        st, ipa = call("GET", f"/install/{token}/app.ipa")
        (tmp / "signed.ipa").write_bytes(ipa)
        with zipfile.ZipFile(tmp / "signed.ipa") as z:
            names = z.namelist()
            exe_mode = z.getinfo("Payload/T.app/T").external_attr >> 16
            sealed = plistlib.loads(z.read("Payload/T.app/_CodeSignature/CodeResources"))["files2"]
            check(z.read("Payload/T.app/pso/gpu.metallib") == gpu
                  and sealed["pso/gpu.metallib"]["hash2"] == hashlib.sha256(gpu).digest(), "GPU archive unchanged and sealed")
        check(bool(exe_mode & 0o111), "app binary is executable in the signed IPA")
        check("Payload/T.app/_CodeSignature/CodeResources" in names and "Payload/T.app/embedded.mobileprovision" in names,
              "downloaded IPA is code-signed with embedded profile")
        st, _ = call("GET", "/install/doesnotexist/manifest.plist")
        check(st == 404, "unknown install token -> 404")

        st, again = call("POST", f"/api/v1/builds/{build_id}/sign", {})
        check(again["id"] == s["id"], "unchanged build reuses signed copy")
        check(s["bundle_id"] == "de.test.signing", "bundle ID kept by default (like Feather)")

        st, s2 = call("POST", f"/api/v1/builds/{build_id}/sign", {"bundle_id": "de.test.signing.zwei"})
        for _ in range(60):
            st, s2 = call("GET", f"/api/v1/signed/{s2['id']}")
            if s2["status"] in ("fertig", "fehler"):
                break
            time.sleep(0.25)
        st, ipa2 = call("GET", "/install/" + s2["install_page"].rsplit("/", 1)[1] + "/app.ipa")
        (tmp / "s2.ipa").write_bytes(ipa2)
        with zipfile.ZipFile(tmp / "s2.ipa") as z:
            bid2 = plistlib.loads(z.read("Payload/T.app/Info.plist"))["CFBundleIdentifier"]
        st, lst = call("GET", "/api/v1/signed")
        check(s2["status"] == "fertig" and bid2 == "de.test.signing.zwei"
              and {x["bundle_id"] for x in lst["signed"] if x["status"] == "fertig"} >= {"de.test.signing", "de.test.signing.zwei"},
              "custom bundle ID signed as a second copy, first copy kept")
        st, bad = call("POST", f"/api/v1/builds/{build_id}/sign", {"bundle_id": "nope nope"})
        check(st == 400, "invalid bundle ID rejected")

        # File Picker Fix: injected dylib + load command, option remembered per app
        st, certs_info = call("GET", "/api/v1/certs")
        check(any(f["key"] == "filepicker" and f["available"] for f in certs_info["capabilities"]["fixes"]),
              "file picker fix reported as available")
        st, s3 = call("POST", f"/api/v1/builds/{build_id}/sign", {"options": {"filepicker": True}})
        for _ in range(60):
            st, s3 = call("GET", f"/api/v1/signed/{s3['id']}")
            if s3["status"] in ("fertig", "fehler"):
                break
            time.sleep(0.25)
        check(s3["status"] == "fertig" and s3["options"] == {"filepicker": True}, f"signed with fix ({s3.get('error')})")
        st, ipa3 = call("GET", "/install/" + s3["install_page"].rsplit("/", 1)[1] + "/app.ipa")
        (tmp / "s3.ipa").write_bytes(ipa3)
        with zipfile.ZipFile(tmp / "s3.ipa") as z:
            has_lib = "Payload/T.app/Frameworks/FilePickerFix.dylib" in z.namelist()
            binary = z.read("Payload/T.app/T")
            lib_mode = z.getinfo("Payload/T.app/Frameworks/FilePickerFix.dylib").external_attr >> 16 if has_lib else 0
        check(has_lib and b"@rpath/FilePickerFix.dylib" in binary and lib_mode & 0o111,
              "dylib copied into the app and linked via LC_LOAD_DYLIB")
        st, appinfo = call("GET", f"/api/v1/apps/{d0['app']['id']}")
        check(appinfo["sign_options"] == {"filepicker": True}, "fix remembered for this app")
        st, again3 = call("POST", f"/api/v1/builds/{build_id}/sign", {})
        check(again3["id"] == s3["id"], "re-sign without options reuses remembered fix (cached copy)")
        st, _ = call("POST", f"/api/v1/builds/{build_id}/sign", {"options": "yes"})
        check(st == 400, "invalid options rejected")

        # tweak library, defaults, plist switches, suffix
        lib = bytearray((fixes / "FilePickerFix.dylib").read_bytes())
        st, t = call("PUT", "/api/v1/tweaks?filename=Mein.dylib", raw=bytes(lib))
        st2, _ = call("PUT", "/api/v1/tweaks?filename=x.dylib", raw=b"nope")
        check(st == 201 and t["name"] == "Mein" and st2 == 400, "tweak stored, invalid file rejected")
        st, so = call("PUT", "/api/v1/sign-options", {"defaults": {"game_mode": True, "app_name": "nie"}})
        check(so["defaults"] == {"game_mode": True} and so["available"] and so["tweaks"][0]["id"] == t["id"], "defaults saved")
        st, bad = call("POST", f"/api/v1/builds/{build_id}/sign", {"options": {"min_os": "abc"}})
        check(st == 400, "invalid option value rejected")
        st, s4 = call("POST", f"/api/v1/builds/{build_id}/sign", {"remember": False, "options": {
            "tweaks": [t["id"]], "app_name": "Neu", "min_os": "15.0", "promotion": True, "random_suffix": True}})
        for _ in range(60):
            st, s4 = call("GET", f"/api/v1/signed/{s4['id']}?log=1")
            if s4["status"] in ("fertig", "fehler"):
                break
            time.sleep(0.25)
        check(s4["status"] == "fertig", f"signed with tweak + switches ({s4.get('error')})")
        st, ipa4 = call("GET", "/install/" + s4["install_page"].rsplit("/", 1)[1] + "/app.ipa")
        (tmp / "s4.ipa").write_bytes(ipa4)
        with zipfile.ZipFile(tmp / "s4.ipa") as z:
            inf = plistlib.loads(z.read("Payload/T.app/Info.plist"))
            check("Payload/T.app/Frameworks/Mein.dylib" in z.namelist() and b"@rpath/Mein.dylib" in z.read("Payload/T.app/T"),
                  "own tweak injected")
        check(inf["CFBundleDisplayName"] == "Neu" and inf["MinimumOSVersion"] == "15.0"
              and inf["CADisableMinimumFrameDurationOnPhone"] is True
              and inf["CFBundleIdentifier"] == f"de.test.signing.{so['suffix']}", "Info.plist switches applied")

        st, r = call("PUT", f"/api/v1/apps/{d0['app']['id']}/sign-options", {"options": {}})
        check(st == 200 and r["sign_options"] == {}, "everything off is remembered (not replaced by the defaults)")

        st, ins = call("GET", f"/api/v1/builds/{build_id}/inspect")
        check(st == 200 and "dylibs" in ins and "files" in ins, f"build contents listed ({ins})")

        # installed apps vs. library
        st, m = call("POST", "/api/v1/installed/match", {"apps": [
            {"bundle_id": "de.test.signing", "version": "2.0", "build": "9"},
            {"bundle_id": f"de.test.signing.{so['suffix']}", "version": "2.1", "build": "21"},
            {"bundle_id": "de.test.signing", "version": "2.1", "build": "20"},
            {"bundle_id": "de.fremd", "version": "1"}]})
        check([(x["app_id"] is not None, x["update"]) for x in m["apps"]] ==
              [(True, True), (True, False), (True, True), (False, False)], f"installed apps matched ({m})")
        call("DELETE", f"/api/v1/tweaks/{t['id']}")
        check(call("GET", "/api/v1/tweaks")[1]["tweaks"] == [], "tweak deleted")

        make(tmp / "broken.ipa", "de.test.broken", "1.0", "1", "Broken")   # fake 4-byte "binary"
        st, d = call("PUT", "/api/v1/uploads?filename=broken.ipa", raw=(tmp / "broken.ipa").read_bytes())
        st, bad = call("POST", f"/api/v1/builds/{d['build']['id']}/sign", {})
        for _ in range(60):
            st, bad = call("GET", f"/api/v1/signed/{bad['id']}?log=1")
            if bad["status"] in ("fertig", "fehler"):
                break
            time.sleep(0.25)
        check(bad["status"] == "fehler" and "Exit-Code" in bad["error"] and len(bad["error"]) > 15 and bad["log"],
              f"failed signing gives a readable reason + log ({bad['error']})")

        st, devs = call("GET", "/api/v1/devices")
        check(devs["available"] and devs["devices"][0]["paired"] and devs["devices"][0]["name"] == "Marcs iPhone"
              and devs["devices"][0]["ios"] == "26.1", "device list (one ideviceinfo call parsed)")
        hang = tmp / "usbmuxd-hang"
        hang.write_text("1")
        t0 = time.time()
        st, cached = call("GET", "/api/v1/devices")
        check(cached["devices"] and time.time() - t0 < 1, "device list cached")
        t0 = time.time()
        st, hung = call("GET", "/api/v1/devices?refresh=1")
        check(hung["usbmuxd_error"] and not hung["devices"] and time.time() - t0 < 6,
              f"hung usbmuxd reported quickly ({time.time() - t0:.1f}s)")
        hang.unlink()
        st, devs = call("GET", "/api/v1/devices?refresh=1")
        check(devs["devices"] and not devs["usbmuxd_error"], "recovers after usbmuxd restart")
        st, lst = call("GET", "/api/v1/signed")
        check(s["id"] not in [x["id"] for x in lst["signed"]], "older copy of the same installed app replaced")
        st, j = call("POST", f"/api/v1/signed/{s3['id']}/install-usb", {"udid": udid})
        seen_upload, seen_install = [], False
        for _ in range(60):
            st, j = call("GET", f"/api/v1/jobs/{j['id']}")
            if j.get("phase") == "upload":
                seen_upload.append((j["progress"], j["message"]))
            if j.get("phase") == "install":
                seen_install = True
            if j["status"] != "läuft":
                break
            time.sleep(0.25)
        check(j["status"] == "fertig" and j["progress"] == 100, "USB install job")
        check(seen_upload and any(p > 0 for p, _ in seen_upload) and " von " in seen_upload[-1][1],
              f"upload progress measured ({seen_upload[-1] if seen_upload else None})")
        check(seen_install, "install phase follows upload")
        st, d = call("POST", f"/api/v1/signed/{s3['id']}/install-usb", {"udid": "not-in-profile"})
        check(st == 400, "device not in profile rejected")

        st, _ = call("DELETE", f"/api/v1/certs/{cert['id']}")
        st, lst = call("GET", "/api/v1/signed")
        check(lst["signed"] == [] and not list((tmp / "data" / "signed").rglob("*.ipa")), "deleting cert removes signed IPAs")
        print("\nSignier-Tests bestanden.")
    finally:
        srv.terminate()


if __name__ == "__main__":
    main()
