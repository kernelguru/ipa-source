"""Demo data for simulator screenshots: runs against an empty DATA_DIR, prints the API token."""
import datetime
import io
import json
import plistlib
import struct
import sys
import tempfile
import zipfile
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from app import auth, config, db, store, tweaks  # noqa: E402


def png(rgb, n=180):
    row = lambda y: b"\0" + b"".join(bytes(min(255, int(c * (0.75 + 0.5 * y / n))) for c in rgb) if (x - n / 2) ** 2 + (y - n / 2) ** 2 > (n * .27) ** 2
                                     else b"\xff\xff\xff" for x in range(n))
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", n, n, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"".join(row(y) for y in range(n)))) + chunk(b"IEND", b""))


def ipa(bid, name, ver, build, rgb, tv=False):
    f = tempfile.NamedTemporaryFile(suffix=".ipa", delete=False)
    lib = (Path(__file__).resolve().parents[2] / "fixes/bin/FilePickerFix.dylib").read_bytes()
    with zipfile.ZipFile(f, "w") as z:
        z.writestr("Payload/X.app/Info.plist", plistlib.dumps({
            "CFBundleIdentifier": bid, "CFBundleName": name, "CFBundleDisplayName": name, "CFBundleExecutable": "X",
            "CFBundleShortVersionString": ver, "CFBundleVersion": build, "MinimumOSVersion": "17.0",
            **({"UIDeviceFamily": [3], "CFBundleSupportedPlatforms": ["AppleTVOS"], "DTPlatformName": "appletvos"} if tv else {}),
            "CFBundleIcons": {"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["Icon60x60"]}}}))
        z.writestr("Payload/X.app/X", lib)
        z.writestr("Payload/X.app/Icon60x60@3x.png", png(rgb))
        z.writestr("Payload/X.app/Frameworks/NetBirdSDK.framework/NetBirdSDK", lib)
        z.writestr("Payload/X.app/PlugIns/Widget.appex/Info.plist", b"")
    return Path(f.name)


config.ensure_dirs()
db.init()
now = datetime.datetime.now(datetime.timezone.utc)
iso = lambda **k: (now + datetime.timedelta(**k)).replace(microsecond=0).isoformat().replace("+00:00", "Z")
for i, (bid, name, ver, build, rgb) in enumerate([
        ("de.klemenz.netzvogel", "Netzvogel", "0.1.6", "31", (240, 190, 40)),
        ("com.kernelguru.pangolinadmin", "Pangolin Admin", "0.1.0", "14", (240, 120, 40)),
        ("com.kernelguru.shellwave", "Shellwave", "2.3.0", "58", (40, 190, 150)),
        ("com.kernelguru.pvescripts", "PVEScripts", "1.4.2", "77", (230, 100, 30)),
        ("com.stik.sj", "StikDebug", "2.4.1", "2", (90, 90, 220)),
        ("xenios.app", "XeniOS", "0.9", "120", (60, 170, 70))]):
    store.import_ipa(ipa(bid, name, ver, build, rgb), origin="upload", filename=f"{name}.ipa", date=iso(hours=-i * 9 - 2))
for repo, err in (("kernelguru/netzvogel", ""), ("kernelguru/pangolin-admin-", ""), ("xenios-jp/XeniOS", "GitHub: Limit erreicht")):
    db.execute("INSERT INTO sources(kind, repo, use_releases, use_artifacts, last_sync_at, last_error, created_at) VALUES('github',?,0,0,?,?,?)",
               repo, iso(minutes=-20), err, db.now())
udid = "00008150-000A1B2C3D4E5F60"
from app import pairing  # noqa: E402
pairing.import_file("rp", plistlib.dumps({"identifier": "x"}), udid, name="Marcs iPhone", ios="27.0.1", model="iPhone18,3", ip="192.168.1.186", rp_port=49152)
db.execute("INSERT INTO device_watches(udid, watches, checked_at) VALUES(?,?,?)", udid, json.dumps([
    {"udid": "00008310-000A11B22C33D44E", "name": "Marcs Apple Watch", "model": "Watch7,5", "os": "26.2"}]), iso(minutes=-5))
pid = pairing.import_file("rp", plistlib.dumps({"identifier": "x"}), "00008110-0011223344556677", name="Wohnzimmer", ios="26.2", model="AppleTV14,1", ip="192.168.1.60")
aid = db.execute("INSERT INTO apple_accounts(email, password_enc, name, team_name, created_at) VALUES('zweit@example.de','','M K','M K (Personal Team)',?)", db.now())
for name, bid, h in (("LiveContainer + SideStore", "com.kdt.livecontainer.AB12CD34EF", 62), ("StikDebug", "com.stik.sj.AB12CD34EF", 140)):
    db.execute("INSERT INTO sideloads(account_id, udid, device, source, app_name, bundle_id, via, auto_refresh, installed_at, expires_at) "
               "VALUES(?,?,?,?,?,?,'wifi',1,?,?)", aid, udid, "Marcs iPhone", json.dumps({"kind": "url", "url": name}), name, bid,
               iso(hours=h - 168), iso(hours=h))
db.execute("INSERT INTO certs(name, cert_cn, team_id, team_name, app_id, cert_expires, profile_expires, profile_type, is_default, password_enc, created_at) "
           "VALUES('Developer Marc','Apple Development','TEAM123456','EDV Klemenz','TEAM123456.*',?,?,'development',1,'',?)", iso(days=200), iso(days=200), db.now())
tweaks.add("FilePickerFix.dylib", (config.FIXES_DIR / "FilePickerFix.dylib").read_bytes(), "Mein Tweak")
store.import_ipa(ipa("de.klemenz.netzvogel", "Netzvogel", "0.1.6", "31", (240, 190, 40), tv=True), origin="upload", filename="Netzvogel-tvOS.ipa", date=iso(hours=-3))
store.import_ipa(ipa("de.klemenz.senderliste", "Senderliste", "1.2", "9", (90, 90, 220), tv=True), origin="upload", filename="Senderliste-tvOS.ipa", date=iso(hours=-50))
db.execute("INSERT INTO device_apps(udid, apps, checked_at) VALUES(?,?,?)", "00008110-0011223344556677", json.dumps([
    {"bundle_id": "de.klemenz.netzvogel", "name": "Netzvogel", "version": "0.1.5", "build": "28"},
    {"bundle_id": "de.klemenz.senderliste", "name": "Senderliste", "version": "1.2", "build": "9"},
    {"bundle_id": "com.example.video", "name": "Videothek", "version": "8.41", "build": "8.41"}]), iso(minutes=-12))
