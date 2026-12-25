"""Compare the apps installed on a device with the library: which ones are known, which have an update?
Also reads, updates and removes the apps of a paired Apple TV over its Wi-Fi tunnel."""
import json
import re

from . import db
from .db import jloads

_SUFFIX = re.compile(r"\.[A-Z0-9]{6,10}$")     # Apple-ID team ID or our bundle suffix


def _ver(s) -> tuple:
    parts = [int(x) for x in re.findall(r"\d+", str(s or ""))[:6]]
    while parts and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def newer(latest, installed: dict, build=None) -> bool:
    """latest: build row; installed: {version, build}; build: the library build it was installed from, if known."""
    if build is not None:
        return build["id"] != latest["id"] and latest["date"] > build["date"]
    a, b = _ver(latest["version"]), _ver(installed.get("version"))
    if a != b:
        return a > b
    return _ver(latest["build_version"]) > _ver(installed.get("build"))


def match(items: list, platform="ios") -> list:
    """items: [{bundle_id, name, version, build, build_id?}]"""
    apps = {a["bundle_id"]: a for a in db.all_("SELECT * FROM apps WHERE platform=?", platform)}
    by_id = {a["id"]: a for a in apps.values()}
    alias = {}
    for r in db.all_("SELECT s.bundle_id, b.app_id FROM signed s JOIN builds b ON b.id=s.build_id"):
        if r["app_id"] in by_id:
            alias[r["bundle_id"]] = r["app_id"]
    for s in db.all_("SELECT bundle_id, source FROM sideloads"):
        bid = jloads(s["source"], {}).get("build_id")
        b = db.one("SELECT app_id FROM builds WHERE id=?", bid) if bid else None
        if b and s["bundle_id"] and b["app_id"] in by_id:
            alias[s["bundle_id"]] = b["app_id"]
    for r in db.all_("SELECT d.bundle_id, b.app_id FROM device_installs d JOIN builds b ON b.id=d.build_id"):
        if r["app_id"] in by_id:
            alias[r["bundle_id"]] = r["app_id"]
    out = []
    for it in items:
        bid = str(it.get("bundle_id") or "")
        b = None
        if it.get("build_id"):
            b = db.one("SELECT * FROM builds WHERE id=?", int(it["build_id"]))
        a = by_id.get(b["app_id"]) if b else None
        a = a or apps.get(bid) or by_id.get(alias.get(bid)) or (apps.get(_SUFFIX.sub("", bid)) if _SUFFIX.search(bid) else None)
        latest = db.one("SELECT * FROM builds WHERE app_id=? ORDER BY date DESC LIMIT 1", a["id"]) if a else None
        out.append({
            "bundle_id": bid, "name": str(it.get("name") or ""), "version": str(it.get("version") or ""),
            "build": str(it.get("build") or ""), "app_id": a["id"] if a else None,
            "latest": {k: latest[k] for k in ("id", "version", "build_version", "date", "size")} if latest else None,
            "update": bool(latest) and newer(latest, it, b),
        })
    return out


# ------------------------------------------------------------- Apple TV
BUNDLE_RE = re.compile(r"^[A-Za-z0-9._-]{1,200}$")


def _tv(pid) -> dict:
    from . import appleid, pairing
    r = pairing._row(pid)
    if not appleid.is_appletv(r["udid"]):
        raise ValueError("Das geht nur beim Apple TV – die Apps auf dem iPhone liest die ipa-source-App selbst")
    return r


def _not_busy():
    from . import appleid
    if any(j["status"] == "läuft" and j["kind"] in ("install", "cert-install", "refresh-all") for j in appleid._jobs.values()):
        raise ValueError("Es läuft gerade eine Installation – bitte warten")


def _origins(udid) -> dict:
    """bundle_id -> how ipa-source installed it: {method, build_id, version, …}; the latest one wins."""
    out = []
    for s in db.all_("SELECT s.*, a.email FROM sideloads s JOIN apple_accounts a ON a.id=s.account_id WHERE s.udid=?", udid):
        src = jloads(s["source"], {})
        if s["bundle_id"] and src.get("kind") == "build":
            out.append((s["installed_at"] or "", s["bundle_id"], {
                "method": "appleid", "label": s["email"], "account_id": s["account_id"], "build_id": src.get("build_id"),
                "options": src.get("options") or {}, "auto_refresh": bool(s["auto_refresh"]), "version": s["version"],
                "expires_at": s["expires_at"]}))
    for d in db.all_("SELECT d.*, c.name FROM device_installs d JOIN certs c ON c.id=d.cert_id WHERE d.udid=?", udid):
        out.append((d["installed_at"], d["bundle_id"], {
            "method": "cert", "label": d["name"], "cert_id": d["cert_id"], "build_id": d["build_id"],
            "options": jloads(d["options"], {}), "version": d["version"], "expires_at": None}))
    return {bid: o for _, bid, o in sorted(out, key=lambda x: x[0])}


def device_list(pid) -> dict:
    """Last list read from the Apple TV, compared with today's library – works while the TV is off."""
    r = _tv(pid)
    row = db.one("SELECT * FROM device_apps WHERE udid=?", r["udid"])
    if not row:
        return {"device": r["name"], "checked_at": None, "apps": []}
    origins = _origins(r["udid"])
    items = []
    for a in jloads(row["apps"], []):
        o = origins.get(a["bundle_id"])
        # only while the installed version still is the one we put there
        items.append({**a, "build_id": o["build_id"]} if o and o["version"] == a["version"] else a)
    apps = match(items, "tvos")
    for a in apps:
        o = origins.get(a["bundle_id"])
        a["origin"] = {k: o[k] for k in ("method", "label", "expires_at")} if o else None
    apps.sort(key=lambda a: (not a["update"], a["app_id"] is None, a["name"].lower()))
    return {"device": r["name"], "checked_at": row["checked_at"], "apps": apps}


def _save(udid, apps, checked_at=None):
    db.execute("INSERT INTO device_apps(udid, apps, checked_at) VALUES(?,?,?) ON CONFLICT(udid) DO UPDATE SET "
               "apps=excluded.apps, checked_at=excluded.checked_at", udid, json.dumps(apps), checked_at or db.now())


def device_refresh(pid) -> dict:
    from . import pairing
    r = _tv(pid)
    if pairing._is_tmp_udid(r["udid"]):
        pairing.identify_rp(pid)
        r = pairing._row(pid)
    apps = pairing.apps(pid, via="wifi", show_all=True)
    _save(r["udid"], [{"bundle_id": a["bundle_id"], "name": a.get("name") or a.get("bundle_name") or a["bundle_id"],
                       "version": a.get("version", ""), "build": a.get("build", "")} for a in apps])
    return device_list(pid)


def note_installed(udid, bundle_id, build):
    """After an install: keep the saved list right without asking the device again."""
    row = db.one("SELECT * FROM device_apps WHERE udid=?", udid)
    if not row or not bundle_id:
        return
    old = jloads(row["apps"], [])
    name = next((a["name"] for a in old if a["bundle_id"] == bundle_id), build["app_name"])
    _save(udid, [a for a in old if a["bundle_id"] != bundle_id]
          + [{"bundle_id": bundle_id, "name": name, "version": build["version"], "build": build["build_version"]}],
          row["checked_at"])


def device_update(pid, bundle_id: str) -> str:
    """Install the newest library build the same way as last time -> job id."""
    from . import appleid
    r = _tv(pid)
    a = next((x for x in device_list(pid)["apps"] if x["bundle_id"] == bundle_id), None)
    o = _origins(r["udid"]).get(bundle_id)
    if not a or not a["latest"]:
        raise LookupError("Diese App ist nicht in der Bibliothek")
    if not o:
        raise ValueError("ipa-source hat diese App nicht selbst installiert – bitte einmal über „Installieren“ auswählen, womit signiert wird")
    _not_busy()
    if o["method"] == "cert":
        return appleid.start_cert_install(a["latest"]["id"], o["cert_id"], pid, o["options"])
    return appleid.start_install(o["account_id"], pid, {"kind": "build", "build_id": a["latest"]["id"], "options": o["options"]},
                                 "wifi", o["auto_refresh"])


def device_uninstall(pid, bundle_id: str) -> dict:
    from . import appleid, pairing
    r = _tv(pid)
    if not BUNDLE_RE.match(bundle_id or ""):
        raise ValueError("Ungültige Bundle-ID")
    _not_busy()
    pairing.uninstall(pid, bundle_id)
    # without this the auto-refresh would put the app back
    for s in db.all_("SELECT id FROM sideloads WHERE udid=? AND bundle_id=?", r["udid"], bundle_id):
        appleid.delete_sideload(s["id"])
    db.execute("DELETE FROM device_installs WHERE udid=? AND bundle_id=?", r["udid"], bundle_id)
    row = db.one("SELECT * FROM device_apps WHERE udid=?", r["udid"])
    if row:
        _save(r["udid"], [a for a in jloads(row["apps"], []) if a["bundle_id"] != bundle_id], row["checked_at"])
    db.log_event("info", f"{bundle_id} von {r['name'] or r['udid']} deinstalliert")
    return device_list(pid)
