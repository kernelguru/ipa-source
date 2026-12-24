"""
"Semi-local" installs for the iOS app: the app serves the IPA itself on 127.0.0.1, iOS only needs the
manifest over trusted HTTPS – that part comes from here (short-lived token, local URLs only).
"""
import plistlib
import secrets
import threading
import time
import urllib.parse

TTL = 3600
_store: dict = {}
_lock = threading.Lock()


def create(url: str, bundle_id: str, version: str, title: str) -> str:
    u = urllib.parse.urlparse(url)
    if u.scheme not in ("http", "https") or u.hostname not in ("127.0.0.1", "localhost", "::1"):
        raise ValueError("Nur lokale Adressen (127.0.0.1) erlaubt")
    if not bundle_id:
        raise ValueError("bundle_id fehlt")
    token = "lm-" + secrets.token_urlsafe(18)
    with _lock:
        now = time.time()
        for k in [k for k, v in _store.items() if v["expires"] < now]:
            _store.pop(k, None)
        _store[token] = {"url": url, "bundle_id": bundle_id, "version": version or "1.0",
                         "title": title or bundle_id, "expires": now + TTL}
    return token


def get(token: str):
    with _lock:
        e = _store.get(token)
    return e if e and e["expires"] >= time.time() else None


def manifest(e) -> bytes:
    return plistlib.dumps({"items": [{
        "assets": [{"kind": "software-package", "url": e["url"]}],
        "metadata": {"bundle-identifier": e["bundle_id"], "bundle-version": e["version"],
                     "kind": "software", "title": e["title"]},
    }]})
