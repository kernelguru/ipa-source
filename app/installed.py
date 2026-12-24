"""Compare the apps installed on a device with the library: which ones are known, which have an update?"""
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
        alias[r["bundle_id"]] = r["app_id"]
    for s in db.all_("SELECT bundle_id, source FROM sideloads"):
        bid = jloads(s["source"], {}).get("build_id")
        b = db.one("SELECT app_id FROM builds WHERE id=?", bid) if bid else None
        if b and s["bundle_id"]:
            alias[s["bundle_id"]] = b["app_id"]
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
