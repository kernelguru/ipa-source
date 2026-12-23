"""Sync logic against a mocked GitHub API: python tests/test_sync.py"""
import os
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
tmp = Path(tempfile.mkdtemp())
os.environ["DATA_DIR"] = str(tmp / "data")
sys.path.insert(0, str(ROOT)); sys.path.insert(0, str(ROOT / "tests"))
from make_ipa import make  # noqa: E402
from app import db, feed, github, sync  # noqa: E402

db.init()
files = {}
for v, bnum in [("1.0", "1"), ("1.1", "5"), ("1.1", "6"), ("1.2", "7"), ("1.2", "8")]:
    p = tmp / f"{v}-{bnum}.ipa"; make(p, "de.x.app", v, bnum, "X"); files[f"ipa-{v}-{bnum}"] = p
    z = tmp / f"{v}-{bnum}.zip"
    with zipfile.ZipFile(z, "w") as zz: zz.write(p, "X.ipa")
    files[f"art-{v}-{bnum}"] = z

rel = lambda tag, date, key: {"tag_name": tag, "published_at": date, "body": f"Notes {tag}",
                              "assets": [{"name": "X.ipa", "url": key}]}
art = lambda i, date, key, br="main": {"id": i, "name": "X-ipa", "expired": False, "created_at": date,
                                       "archive_download_url": key, "workflow_run": {"head_branch": br, "head_sha": "abc1234"}}
RELEASES = [rel("v1.1", "2026-11-05T00:00:00Z", "ipa-1.1-6"), rel("v1.0", "2026-11-01T00:00:00Z", "ipa-1.0-1")]
ARTS = [art(9, "2026-11-10T00:00:00Z", "art-1.2-8"), art(8, "2026-11-08T00:00:00Z", "art-1.2-7", "dev"),
        art(7, "2026-11-04T23:00:00Z", "art-1.1-6"), art(6, "2026-11-03T00:00:00Z", "art-1.1-5")]
github.releases = lambda repo: RELEASES
OTHER = {}
github.artifacts = lambda repo: list(OTHER.get(repo, ARTS))
github.download = lambda url, dest, accept=None: (dest.parent.mkdir(parents=True, exist_ok=True), shutil.copy(files[url], dest))

sid = db.execute("INSERT INTO sources(kind, repo, use_artifacts, artifact_branch, keep_releases, keep_artifacts, created_at) "
                 "VALUES('github','me/x',1,'main',5,2,?)", db.now())
sync.sync_source(sid)
src = db.one("SELECT * FROM sources WHERE id=?", sid)
print("status:", src["last_status"], "| error:", src["last_error"] or "-")
builds = db.all_("SELECT origin, origin_ref, version, build_version FROM builds ORDER BY date DESC")
for b in builds: print("  ", b)
ok = [(b["origin"], b["version"], b["build_version"]) for b in builds] == [
    ("artifact", "1.2", "8"), ("release", "1.1", "6"), ("artifact", "1.1", "6"), ("release", "1.0", "1")]
versions = [(v["version"], v["buildVersion"]) for v in feed.build_source()["apps"][0]["versions"]]
print("feed:", versions)
ok &= versions == [("1.2", "8"), ("1.1", "6"), ("1.0", "1")]

# artifact 9 expires on GitHub, a new one arrives -> retention keeps 2 newest artifacts locally
ARTS[0]["expired"] = True
ARTS.insert(0, art(10, "2026-11-12T00:00:00Z", "art-1.2-8"))
files["art-1.2-8b"] = files["art-1.2-8"]
sync.sync_source(sid)
arts = [b["origin_ref"] for b in db.all_("SELECT origin_ref FROM builds WHERE origin='artifact' ORDER BY date DESC")]
print("artifacts after expiry+new:", arts)
ok &= arts == ["10", "9"]

# artifacts without an app: symbols (zip w/o IPA), Docker build record, non-zip -> ignored, not retried
sym = tmp / "sym.zip"
with zipfile.ZipFile(sym, "w") as zz: zz.writestr("X.app.dSYM/Contents/Info.plist", "x")
junk = tmp / "junk.bin"; junk.write_bytes(b"not a zip")
files.update({"sym": sym, "junk": junk})
mk = lambda i, name, key, date: {"id": i, "name": name, "expired": False, "created_at": date,
                                 "archive_download_url": key, "workflow_run": {"head_branch": "main"}}
OTHER["me/y"] = [mk(21, "x_ios_symbols", "sym", "2026-12-03T00:00:00Z"),
                 mk(22, "me~y~UC80FJ.dockerbuild", "junk", "2026-12-02T00:00:00Z"),
                 mk(23, "build-output", "junk", "2026-12-01T12:00:00Z"),
                 mk(24, "X-1.2-8-unsigned.ipa", "art-1.2-8", "2026-12-01T00:00:00Z")]
sid2 = db.execute("INSERT INTO sources(kind, repo, use_releases, use_artifacts, keep_artifacts, created_at) "
                  "VALUES('github','me/y',0,1,1,?)", db.now())
downloads = []
_dl = github.download
github.download = lambda url, dest, accept=None: (downloads.append(url), _dl(url, dest, accept))
sync.sync_source(sid2)
s2 = db.one("SELECT * FROM sources WHERE id=?", sid2)
print("me/y:", s2["last_status"], "| error:", s2["last_error"] or "-", "| downloads:", downloads)
ok &= not s2["last_error"] and db.one("SELECT COUNT(*) n FROM builds WHERE source_id=?", sid2)["n"] == 1
ok &= "sym" not in downloads                     # symbols skipped by name
downloads.clear(); sync.sync_source(sid2)
print("second sync downloads:", downloads)
ok &= downloads == []                            # junk remembered as 'no app'

# pattern hint + old exact names become patterns
from app.artifacts import name_glob
ok &= name_glob("PangolinAdmin-0.1.0-13-unsigned.ipa") == "PangolinAdmin-*-unsigned.ipa"
sid3 = db.execute("INSERT INTO sources(kind, repo, use_releases, use_artifacts, artifact_name, created_at) "
                  "VALUES('github','me/z',0,1,'X-1.2-7-unsigned.ipa',?)", db.now())
OTHER["me/z"] = [mk(31, "X-1.2-8-unsigned.ipa", "art-1.2-8", "2026-12-05T00:00:00Z")]
sync.sync_source(sid3)
st3 = db.one("SELECT last_status FROM sources WHERE id=?", sid3)["last_status"]
print("me/z:", st3)
ok &= "passen nicht zum Muster" in st3
with db.conn() as c:
    db._v11_artifacts(c)
ok &= db.one("SELECT artifact_name FROM sources WHERE id=?", sid3)["artifact_name"] == "X-*-unsigned.ipa"
sync.sync_source(sid3)
ok &= db.one("SELECT COUNT(*) n FROM builds WHERE source_id=?", sid3)["n"] == 1

# IPA zipped again inside the artifact (zip in zip), and a release asset that is a ZIP with the IPA
inner = tmp / "inner.zip"
with zipfile.ZipFile(inner, "w") as zz: zz.write(files["ipa-1.2-8"], "build/X.ipa")
outer = tmp / "outer.zip"
with zipfile.ZipFile(outer, "w") as zz: zz.write(inner, "X-ipa.zip"); zz.writestr("README.txt", "hi")
files["nested"] = outer
OTHER["me/n"] = [mk(41, "X-ipa", "nested", "2026-12-06T00:00:00Z")]
sid4 = db.execute("INSERT INTO sources(kind, repo, use_releases, use_artifacts, created_at) VALUES('github','me/n',0,1,?)", db.now())
sync.sync_source(sid4)
s4 = db.one("SELECT * FROM sources WHERE id=?", sid4)
print("me/n (zip in zip):", s4["last_status"], "|", s4["last_error"] or "-")
ok &= db.one("SELECT COUNT(*) n FROM builds WHERE source_id=?", sid4)["n"] == 1

relzip = tmp / "rel.zip"
with zipfile.ZipFile(relzip, "w") as zz: zz.write(files["ipa-1.1-6"], "X.ipa")
files["relzip"] = relzip
_rel = github.releases
github.releases = lambda repo: ([{"tag_name": "v9", "published_at": "2026-12-07T00:00:00Z", "body": "",
                                  "assets": [{"name": "X-ios.zip", "url": "relzip"}]}] if repo == "me/r" else _rel(repo))
sid5 = db.execute("INSERT INTO sources(kind, repo, use_releases, use_artifacts, asset_pattern, created_at) "
                  "VALUES('github','me/r',1,0,'*.zip',?)", db.now())
sync.sync_source(sid5)
s5 = db.one("SELECT * FROM sources WHERE id=?", sid5)
print("me/r (release zip):", s5["last_status"], "|", s5["last_error"] or "-")
ok &= db.one("SELECT COUNT(*) n FROM builds WHERE source_id=?", sid5)["n"] == 1
print("\nOK" if ok else "\nFAIL"); sys.exit(0 if ok else 1)
