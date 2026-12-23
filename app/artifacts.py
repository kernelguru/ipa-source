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
