"""Helpers for CI artifacts: turn concrete names into patterns, spot artifacts without an IPA."""
import re

_NUM = re.compile(r"\d+(?:[._-]\d+)*")
_NON_IPA = re.compile(r"(symbol|dsym|\.dockerbuild$|(^|[-_.])logs?($|[-_.])|coverage|test-?results|sbom|provenance"
                      r"|xcresult|junit|report)", re.I)


def name_glob(name: str) -> str:
    """'PangolinAdmin-0.1.0-13-unsigned.ipa' -> 'PangolinAdmin-*-unsigned.ipa' (versions/run numbers vary)."""
    g = _NUM.sub("*", name or "")
    return re.sub(r"\*+", "*", g) or "*"


def is_pattern(s: str) -> bool:
    return any(ch in (s or "") for ch in "*?[")


def looks_non_ipa(name: str) -> bool:
    """Debug symbols, logs, Docker build records … – never contain an installable app."""
    n = name or ""
    return bool(_NON_IPA.search(n)) and not n.lower().endswith(".ipa")


def looks_ipa(name: str) -> bool:
    n = (name or "").lower()
    return ("ipa" in n or "ios" in n or "tvos" in n) and not looks_non_ipa(name)


# ------------------------------------------------------------ unpacking --
import fnmatch  # noqa: E402
import os  # noqa: E402
import shutil  # noqa: E402
import uuid  # noqa: E402
import zipfile  # noqa: E402

_APP_PLIST = re.compile(r"^Payload/[^/]+\.app/Info\.plist$")


def is_ipa(path) -> bool:
    try:
        with zipfile.ZipFile(path) as z:
            return any(_APP_PLIST.match(n) for n in z.namelist())
    except (zipfile.BadZipFile, OSError):
        return False


def extract_app(src, dest, pattern: str = "*.ipa", depth: int = 3) -> bool:
    """
    Find the app in a download: the file itself is an IPA, or a ZIP holds one – also nested
    (IPA zipped again inside the artifact, 'App.zip' with Payload/ …). Writes the IPA to dest.
    """
    src, dest = os.fspath(src), os.fspath(dest)
    if is_ipa(src):
        if src != dest:
            shutil.copyfile(src, dest)
        return True
    if depth <= 0:
        return False
    try:
        z = zipfile.ZipFile(src)
    except (zipfile.BadZipFile, OSError):
        return False
    with z:
        files = [i for i in z.infolist() if not i.is_dir() and not i.filename.startswith("__MACOSX/")]
        base = lambda i: i.filename.rsplit("/", 1)[-1]
        tiers = [
            [i for i in files if fnmatch.fnmatch(base(i), pattern or "*.ipa")],
            [i for i in files if base(i).lower().endswith(".ipa")],
            [i for i in files if base(i).lower().endswith(".zip")],
        ]
        seen = set()
        for tier in tiers:
            for info in sorted(tier, key=lambda i: -i.file_size):
                if info.filename in seen:
                    continue
                seen.add(info.filename)
                tmp = f"{dest}.{uuid.uuid4().hex[:8]}.part"
                try:
                    with z.open(info) as s, open(tmp, "wb") as f:
                        shutil.copyfileobj(s, f, length=1024 * 1024)
                    if extract_app(tmp, dest, pattern, depth - 1):
                        return True
                finally:
                    if os.path.exists(tmp):
                        os.unlink(tmp)
    return False
