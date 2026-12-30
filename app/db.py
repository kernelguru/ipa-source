"""SQLite storage. One short-lived connection per operation; WAL for concurrency."""
import json
import sqlite3
import threading
from contextlib import contextmanager
from datetime import datetime, timezone

from . import config

_write_lock = threading.RLock()

SCHEMA = [
    # v1
    """
    CREATE TABLE IF NOT EXISTS users (
        id INTEGER PRIMARY KEY,
        username TEXT UNIQUE NOT NULL,
        password_hash TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS api_tokens (
        id INTEGER PRIMARY KEY,
        user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        scope TEXT NOT NULL DEFAULT 'full',      -- full | upload | read
        prefix TEXT NOT NULL,
        token_hash TEXT UNIQUE NOT NULL,
        created_at TEXT NOT NULL,
        last_used_at TEXT
    );
    CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY,
        value TEXT
    );
    CREATE TABLE IF NOT EXISTS apps (
        id INTEGER PRIMARY KEY,
        bundle_id TEXT UNIQUE NOT NULL,
        name TEXT NOT NULL,
        subtitle TEXT NOT NULL DEFAULT '',
        description TEXT NOT NULL DEFAULT '',
        developer TEXT NOT NULL DEFAULT '',
        tint TEXT NOT NULL DEFAULT '',
        category TEXT NOT NULL DEFAULT 'other',
        icon_url TEXT NOT NULL DEFAULT '',        -- external override
        has_icon INTEGER NOT NULL DEFAULT 0,      -- icon.png in storage
        screenshots TEXT NOT NULL DEFAULT '[]',
        entitlements TEXT NOT NULL DEFAULT '[]',  -- extra entitlements (merged)
        privacy TEXT NOT NULL DEFAULT '{}',       -- extra usage descriptions (merged)
        visible INTEGER NOT NULL DEFAULT 1,
        sort_order INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS sources (
        id INTEGER PRIMARY KEY,
        kind TEXT NOT NULL DEFAULT 'github',
        repo TEXT NOT NULL,
        use_releases INTEGER NOT NULL DEFAULT 1,
        use_artifacts INTEGER NOT NULL DEFAULT 0,
        include_prereleases INTEGER NOT NULL DEFAULT 0,
        asset_pattern TEXT NOT NULL DEFAULT '*.ipa',
        artifact_name TEXT NOT NULL DEFAULT '*',
        artifact_branch TEXT NOT NULL DEFAULT '',
        keep_releases INTEGER NOT NULL DEFAULT 5,
        keep_artifacts INTEGER NOT NULL DEFAULT 3,
        enabled INTEGER NOT NULL DEFAULT 1,
        last_sync_at TEXT,
        last_status TEXT NOT NULL DEFAULT '',
        last_error TEXT NOT NULL DEFAULT '',
        created_at TEXT NOT NULL,
        UNIQUE(kind, repo)
    );
    CREATE TABLE IF NOT EXISTS builds (
        id INTEGER PRIMARY KEY,
        app_id INTEGER NOT NULL REFERENCES apps(id) ON DELETE CASCADE,
        source_id INTEGER REFERENCES sources(id) ON DELETE SET NULL,
        origin TEXT NOT NULL,                     -- release | artifact | upload | webdav
        origin_ref TEXT NOT NULL,                 -- e.g. tag, artifact id, upload uuid
        version TEXT NOT NULL,
        build_version TEXT NOT NULL,
        min_os TEXT NOT NULL DEFAULT '',
        size INTEGER NOT NULL,
        sha256 TEXT NOT NULL,
        date TEXT NOT NULL,
        notes TEXT NOT NULL DEFAULT '',
        filename TEXT NOT NULL,
        path TEXT NOT NULL,                       -- relative to STORAGE_DIR
        permissions TEXT NOT NULL DEFAULT '{}',
        visible INTEGER NOT NULL DEFAULT 1,
        pinned INTEGER NOT NULL DEFAULT 0,        -- never removed by retention
        created_at TEXT NOT NULL,
        UNIQUE(source_id, origin, origin_ref)
    );
    CREATE INDEX IF NOT EXISTS builds_app ON builds(app_id, date);
    CREATE TABLE IF NOT EXISTS events (
        id INTEGER PRIMARY KEY,
        ts TEXT NOT NULL,
        level TEXT NOT NULL,
        message TEXT NOT NULL
    );
    """,
    # v2: icon handling
    """
    ALTER TABLE apps ADD COLUMN icon_blank INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE apps ADD COLUMN icon_custom INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE apps ADD COLUMN auto_inject INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE builds ADD COLUMN icon_injected INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE builds ADD COLUMN icon_state TEXT NOT NULL DEFAULT '';
    """,
    # v3: server-side signing
    """
    CREATE TABLE IF NOT EXISTS certs (
        id INTEGER PRIMARY KEY,
        name TEXT NOT NULL,
        team_id TEXT NOT NULL DEFAULT '',
        team_name TEXT NOT NULL DEFAULT '',
        cert_cn TEXT NOT NULL DEFAULT '',
        cert_expires TEXT NOT NULL DEFAULT '',
        cert_type TEXT NOT NULL DEFAULT '',          -- development | distribution
        profile_name TEXT NOT NULL DEFAULT '',
        profile_uuid TEXT NOT NULL DEFAULT '',
        profile_expires TEXT NOT NULL DEFAULT '',
        profile_type TEXT NOT NULL DEFAULT '',       -- development | adhoc | enterprise | appstore
        app_id TEXT NOT NULL DEFAULT '',             -- e.g. ABCDE12345.* or ABCDE12345.com.x.y
        devices TEXT NOT NULL DEFAULT '[]',
        entitlements TEXT NOT NULL DEFAULT '{}',
        password_enc TEXT NOT NULL DEFAULT '',
        is_default INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS signed (
        id INTEGER PRIMARY KEY,
        build_id INTEGER NOT NULL REFERENCES builds(id) ON DELETE CASCADE,
        cert_id INTEGER NOT NULL REFERENCES certs(id) ON DELETE CASCADE,
        bundle_id TEXT NOT NULL DEFAULT '',
        build_sha256 TEXT NOT NULL DEFAULT '',
        path TEXT NOT NULL DEFAULT '',
        size INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'wartet',      -- wartet | läuft | fertig | fehler
        error TEXT NOT NULL DEFAULT '',
        log TEXT NOT NULL DEFAULT '',
        token TEXT UNIQUE NOT NULL,
        created_at TEXT NOT NULL,
        finished_at TEXT
    );
    CREATE INDEX IF NOT EXISTS signed_build ON signed(build_id, cert_id);
    """,
    # v4: other git hosts + link downloader
    """
    ALTER TABLE sources ADD COLUMN host TEXT NOT NULL DEFAULT '';
    ALTER TABLE sources ADD COLUMN token_enc TEXT NOT NULL DEFAULT '';
    ALTER TABLE sources ADD COLUMN label TEXT NOT NULL DEFAULT '';
    CREATE TABLE IF NOT EXISTS downloads (
        id INTEGER PRIMARY KEY,
        url TEXT NOT NULL,
        current_url TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL DEFAULT 'wartet',    -- wartet | läuft | auswahl | fertig | fehler | abgebrochen
        received INTEGER NOT NULL DEFAULT 0,
        total INTEGER NOT NULL DEFAULT 0,
        error TEXT NOT NULL DEFAULT '',
        candidates TEXT NOT NULL DEFAULT '[]',
        repo_hint TEXT NOT NULL DEFAULT '',
        build_id INTEGER REFERENCES builds(id) ON DELETE SET NULL,
        notes TEXT NOT NULL DEFAULT '',
        via TEXT NOT NULL DEFAULT 'web',
        created_at TEXT NOT NULL,
        finished_at TEXT
    );
    """,
    # v5: bundle ID policy per certificate
    """
    ALTER TABLE certs ADD COLUMN adapt_bundle_id INTEGER NOT NULL DEFAULT 0;
    """,
    # v6: signing options (injected fixes), remembered per app
    """
    ALTER TABLE apps ADD COLUMN sign_options TEXT NOT NULL DEFAULT '{}';
    ALTER TABLE signed ADD COLUMN options TEXT NOT NULL DEFAULT '{}';
    """,
    # v7: pairing files (lockdown / RPPairing), encrypted, for StikDebug & co.
    """
    CREATE TABLE IF NOT EXISTS pairings (
        id INTEGER PRIMARY KEY,
        udid TEXT NOT NULL,
        kind TEXT NOT NULL,                        -- lockdown | rp
        name TEXT NOT NULL DEFAULT '',
        ios TEXT NOT NULL DEFAULT '',
        model TEXT NOT NULL DEFAULT '',
        wifi_mac TEXT NOT NULL DEFAULT '',
        ip TEXT NOT NULL DEFAULT '',
        rp_port INTEGER NOT NULL DEFAULT 0,
        host_name TEXT NOT NULL DEFAULT '',
        data_enc TEXT NOT NULL,
        targets TEXT NOT NULL DEFAULT '[]',        -- [{bundle_id, name, path}] last written into
        wifi_debugging INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        verified_at TEXT,
        last_error TEXT NOT NULL DEFAULT '',
        UNIQUE (udid, kind)
    );
    """,
    # v8: Apple-ID sideloading (free developer account) and installed apps to refresh
    """
    CREATE TABLE IF NOT EXISTS apple_accounts (
        id INTEGER PRIMARY KEY,
        email TEXT NOT NULL UNIQUE,
        password_enc TEXT NOT NULL,
        name TEXT NOT NULL DEFAULT '',
        team_id TEXT NOT NULL DEFAULT '',
        team_name TEXT NOT NULL DEFAULT '',
        created_at TEXT NOT NULL,
        last_login TEXT,
        last_error TEXT NOT NULL DEFAULT ''
    );
    CREATE TABLE IF NOT EXISTS sideloads (
        id INTEGER PRIMARY KEY,
        account_id INTEGER NOT NULL REFERENCES apple_accounts(id) ON DELETE CASCADE,
        udid TEXT NOT NULL,
        device TEXT NOT NULL DEFAULT '',
        source TEXT NOT NULL,                      -- {"kind": "lc-sidestore"|"sidestore"|"build"|"url", ...}
        app_name TEXT NOT NULL DEFAULT '',
        bundle_id TEXT NOT NULL DEFAULT '',
        via TEXT NOT NULL DEFAULT 'wifi',
        auto_refresh INTEGER NOT NULL DEFAULT 1,
        installed_at TEXT,
        expires_at TEXT,
        last_error TEXT NOT NULL DEFAULT '',
        UNIQUE (account_id, udid, source)
    );
    """,
    # v9: Apple-ID apps installed via Safari (signed IPA + OTA link)
    """
    ALTER TABLE sideloads ADD COLUMN ota_token TEXT NOT NULL DEFAULT '';
    ALTER TABLE sideloads ADD COLUMN ota_path TEXT NOT NULL DEFAULT '';
    ALTER TABLE sideloads ADD COLUMN ota_size INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE sideloads ADD COLUMN version TEXT NOT NULL DEFAULT '';
    """,
    # v10: platforms (iOS / tvOS) – apps are unique per (bundle_id, platform)
    lambda c: _v10_platforms(c),
    # v11: artifacts without an app (symbols, logs …) are remembered; exact artifact names -> patterns
    lambda c: _v11_artifacts(c),
    # v12: tweak library (.dylib/.deb) for signing
    """
    CREATE TABLE IF NOT EXISTS tweaks (
        id INTEGER PRIMARY KEY,
        name TEXT NOT NULL,
        filename TEXT NOT NULL,
        file TEXT NOT NULL,
        size INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL
    );
    """,
    # v13: apps on an Apple TV: last list read from the device, and what was installed with an own certificate
    """
    CREATE TABLE IF NOT EXISTS device_apps (
        udid TEXT PRIMARY KEY,
        apps TEXT NOT NULL DEFAULT '[]',
        checked_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS device_installs (
        udid TEXT NOT NULL,
        bundle_id TEXT NOT NULL,
        build_id INTEGER NOT NULL,
        cert_id INTEGER NOT NULL,
        options TEXT NOT NULL DEFAULT '{}',
        version TEXT NOT NULL DEFAULT '',
        installed_at TEXT NOT NULL,
        PRIMARY KEY (udid, bundle_id)
    );
    """,
    # v14: Apple Watches paired with an iPhone (udid = iPhone)
    """
    CREATE TABLE IF NOT EXISTS device_watches (
        udid TEXT PRIMARY KEY,
        watches TEXT NOT NULL DEFAULT '[]',
        checked_at TEXT,
        last_error TEXT NOT NULL DEFAULT ''
    );
    """,
]


def _v11_artifacts(c):
    from .artifacts import is_pattern, name_glob
    c.executescript("""
    CREATE TABLE IF NOT EXISTS ignored_artifacts (
        source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
        ref TEXT NOT NULL,
        name TEXT NOT NULL DEFAULT '',
        reason TEXT NOT NULL DEFAULT '',
        created_at TEXT NOT NULL,
        PRIMARY KEY (source_id, ref)
    );
    """)
    # older versions suggested the concrete artifact name (incl. version/run number) – make it a pattern
    for r in c.execute("SELECT id, artifact_name FROM sources").fetchall():
        name = r[1] or ""
        if name and not is_pattern(name) and any(ch.isdigit() for ch in name):
            c.execute("UPDATE sources SET artifact_name = ? WHERE id = ?", (name_glob(name), r[0]))


def _v10_platforms(c):
    """Rebuild 'apps' with UNIQUE(bundle_id, platform) instead of UNIQUE(bundle_id) (SQLite's
    documented 12-step table change; foreign keys off so builds are not cascaded away)."""
    import re as _re
    sql = c.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='apps'").fetchone()[0]
    cols = [r[1] for r in c.execute("PRAGMA table_info(apps)").fetchall()]
    new = _re.sub(r"CREATE TABLE (IF NOT EXISTS )?\"?apps\"?", "CREATE TABLE apps_new", sql, count=1)
    new = new.replace("bundle_id TEXT UNIQUE NOT NULL", "bundle_id TEXT NOT NULL")
    new = new.rstrip().rstrip(")").rstrip() + ",\n    platform TEXT NOT NULL DEFAULT 'ios',\n    UNIQUE (bundle_id, platform)\n)"
    colist = ", ".join(cols)
    c.execute("PRAGMA foreign_keys = OFF")
    try:
        c.execute("BEGIN IMMEDIATE")
        c.execute(new)
        c.execute(f"INSERT INTO apps_new ({colist}) SELECT {colist} FROM apps")
        c.execute("DROP TABLE apps")
        c.execute("ALTER TABLE apps_new RENAME TO apps")
        c.execute("ALTER TABLE builds ADD COLUMN platform TEXT NOT NULL DEFAULT ''")
        c.execute("ALTER TABLE certs ADD COLUMN platforms TEXT NOT NULL DEFAULT ''")
        c.execute("ALTER TABLE pairings ADD COLUMN device_class TEXT NOT NULL DEFAULT ''")
        bad = c.execute("PRAGMA foreign_key_check").fetchall()
        if bad:
            raise RuntimeError(f"foreign key check failed after apps rebuild: {bad[:3]}")
        c.execute("COMMIT")
    except BaseException:
        c.execute("ROLLBACK")
        raise
    finally:
        c.execute("PRAGMA foreign_keys = ON")


def now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def _connect():
    conn = sqlite3.connect(config.DB_PATH, timeout=30, isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys = ON")
    conn.execute("PRAGMA busy_timeout = 30000")
    return conn


@contextmanager
def conn():
    c = _connect()
    try:
        yield c
    finally:
        c.close()


@contextmanager
def tx():
    """Serialized write transaction."""
    with _write_lock:
        c = _connect()
        try:
            c.execute("BEGIN IMMEDIATE")
            yield c
            c.execute("COMMIT")
        except BaseException:
            c.execute("ROLLBACK")
            raise
        finally:
            c.close()


def init():
    config.ensure_dirs()
    with _write_lock:
        c = _connect()
        try:
            c.execute("PRAGMA journal_mode = WAL")
            ver = c.execute("PRAGMA user_version").fetchone()[0]
            for i, script in enumerate(SCHEMA[ver:], start=ver + 1):
                if callable(script):
                    script(c)
                else:
                    c.executescript(script)
                c.execute(f"PRAGMA user_version = {i}")
        finally:
            c.close()


def one(sql, *args):
    with conn() as c:
        r = c.execute(sql, args).fetchone()
        return dict(r) if r else None


def all_(sql, *args):
    with conn() as c:
        return [dict(r) for r in c.execute(sql, args).fetchall()]


def execute(sql, *args):
    with tx() as c:
        cur = c.execute(sql, args)
        return cur.lastrowid


# ---------------------------------------------------------------- settings --
DEFAULT_SETTINGS = {
    "base_url": "",
    "feed_name": "My Apps",
    "feed_identifier": "local.ipa-source",
    "feed_subtitle": "",
    "feed_description": "",
    "feed_icon_url": "",
    "feed_header_url": "",
    "feed_website": "",
    "feed_tint": "#5C7AEA",
    "feed_private": "0",          # require feed key in URL
    "feed_key": "",
    "developer": "",
    "github_token": "",
    "github_user": "",
    "github_client_id": "",       # OAuth App client id for device flow
    "sync_interval": "900",
    "webhook_secret": "",
    "dedupe_prefer": "release",   # which origin wins on identical version+build
}


def get_setting(key: str) -> str:
    r = one("SELECT value FROM settings WHERE key = ?", key)
    if r is None or r["value"] is None:
        return DEFAULT_SETTINGS.get(key, "")
    return r["value"]


def get_settings() -> dict:
    out = dict(DEFAULT_SETTINGS)
    for r in all_("SELECT key, value FROM settings"):
        out[r["key"]] = r["value"]
    return out


def set_settings(values: dict):
    with tx() as c:
        for k, v in values.items():
            c.execute(
                "INSERT INTO settings(key, value) VALUES(?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (k, "" if v is None else str(v)),
            )


# ------------------------------------------------------------------ events --
def log_event(level: str, message: str):
    print(f"[{now()}] {level.upper():5} {message}", flush=True)
    try:
        with tx() as c:
            c.execute("INSERT INTO events(ts, level, message) VALUES(?,?,?)", (now(), level, message))
            c.execute("DELETE FROM events WHERE id <= (SELECT MAX(id) - 1000 FROM events)")
    except Exception:
        pass


def jloads(s, default):
    try:
        return json.loads(s) if s else default
    except Exception:
        return default
