"""
Read app icons from compiled asset catalogs (Assets.car) – stdlib only.

tvOS apps (and some iOS apps) carry their icon only inside Assets.car, tvOS even as a layered
image (back/middle/front). actool also stores a pre-composited "ZZZZFlattenedImage" of such a
stack, which is what we extract. Bitmaps are usually LZFSE-compressed; a small pure-Python
LZFSE/LZVN decoder is included. Formats we cannot decode (e.g. "deepmap2") are skipped.

Format notes: Assets.car is a BOM store (big-endian) with the trees FACETKEYS (name -> attributes
incl. identifier) and RENDITIONS (attribute key -> CSI rendition, little-endian).
"""
import struct
import zlib

# ============================================================== LZFSE / LZVN
_L_EXTRA = [0] * 16 + [2, 3, 5, 8]
_L_BASE = list(range(16)) + [16, 20, 28, 60]
_M_EXTRA = [0] * 16 + [3, 5, 8, 11]
_M_BASE = list(range(16)) + [16, 24, 56, 312]
_D_EXTRA = [i // 4 for i in range(64)]
_D_BASE = [0, 1, 2, 3, 4, 6, 8, 10, 12, 16, 20, 24, 28, 36, 44, 52, 60, 76, 92, 108, 124, 156, 188, 220,
           252, 316, 380, 444, 508, 636, 764, 892, 1020, 1276, 1532, 1788, 2044, 2556, 3068, 3580, 4092,
           5116, 6140, 7164, 8188, 10236, 12284, 14332, 16380, 20476, 24572, 28668, 32764, 40956, 49148,
           57340, 65532, 81916, 98300, 114684, 131068, 163836, 196604, 229372]
_FREQ_NBITS = [2, 3, 2, 5, 2, 3, 2, 8, 2, 3, 2, 5, 2, 3, 2, 14] * 2
_FREQ_VALUE = [0, 2, 1, 4, 0, 3, 1, -1, 0, 2, 1, 5, 0, 3, 1, -1, 0, 2, 1, 6, 0, 3, 1, -1, 0, 2, 1, 7, 0, 3, 1, -1]
_M64 = (1 << 64) - 1


class DecodeError(ValueError):
    pass


def _clz32(x):
    return 32 - x.bit_length()


def _fse_table(nstates, freqs, vbits=None, vbase=None):
    """Decoder table: list of (k, symbol_or_vbase, delta, value_bits)."""
    if sum(freqs) > nstates:
        raise DecodeError("FSE: Frequenzen zu groß")
    n_clz = _clz32(nstates)
    table = []
    for sym, f in enumerate(freqs):
        if not f:
            continue
        k = _clz32(f) - n_clz
        j0 = ((2 * nstates) >> k) - f
        vb = vbits[sym] if vbits else 0
        base = vbase[sym] if vbase else sym
        for j in range(f):
            if j < j0:
                table.append((k + vb, base, ((f + j) << k) - nstates, vb))
            else:
                table.append((k - 1 + vb, base, (j - j0) << (k - 1), vb))
    table.extend([(0, 0, 0, 0)] * (nstates - len(table)))
    return table


class _BitIn:
    """FSE backward bit stream (64-bit accumulator, like the reference decoder)."""
    __slots__ = ("buf", "pos", "start", "accum", "nbits")

    def __init__(self, buf, start, end, n):
        self.buf, self.start = buf, start
        if n:
            self.pos = end - 8
            self.accum = int.from_bytes(buf[self.pos:self.pos + 8], "little")
            self.nbits = n + 64
        else:
            self.pos = end - 7
            self.accum = int.from_bytes(buf[self.pos:self.pos + 7], "little")
            self.nbits = 56
        if self.pos < start:
            raise DecodeError("FSE: Datenstrom zu kurz")

    def flush(self):
        nbits = (63 - self.nbits) & ~7
        if not nbits:
            return
        nbytes = nbits >> 3
        self.pos -= nbytes
        if self.pos < self.start:
            raise DecodeError("FSE: Datenstrom zu kurz")
        incoming = int.from_bytes(self.buf[self.pos:self.pos + 8], "little") & ((1 << nbits) - 1)
        self.accum = ((self.accum << nbits) | incoming) & _M64
        self.nbits += nbits

    def pull(self, n):
        self.nbits -= n
        r = self.accum >> self.nbits
        self.accum &= (1 << self.nbits) - 1
        return r


def _read_freqs(buf, pos, end):
    """v2 header: frequency tables (20 L, 20 M, 64 D, 256 literal), variable-length coded."""
    out = []
    accum = nbits = 0
    for _ in range(20 + 20 + 64 + 256):
        while nbits <= 24 and pos < end:
            accum |= buf[pos] << nbits
            nbits += 8
            pos += 1
        b = accum & 31
        n = _FREQ_NBITS[b]
        if n == 8:
            v = 8 + ((accum >> 4) & 0xF)
        elif n == 14:
            v = 24 + ((accum >> 4) & 0x3FF)
        else:
            v = _FREQ_VALUE[b]
        if n > nbits:
            raise DecodeError("LZFSE: Header defekt")
        accum >>= n
        nbits -= n
        out.append(v)
    return out


def _field(v, off, n):
    return (v >> off) & ((1 << n) - 1)


def _lzfse_block_v2(buf, p, out):
    n_raw = struct.unpack_from("<I", buf, p + 4)[0]
    v0, v1, v2 = struct.unpack_from("<3Q", buf, p + 8)
    n_literals = _field(v0, 0, 20)
    n_lit_payload = _field(v0, 20, 20)
    n_matches = _field(v0, 40, 20)
    literal_bits = _field(v0, 60, 3) - 7
    lit_state = [_field(v1, 0, 10), _field(v1, 10, 10), _field(v1, 20, 10), _field(v1, 30, 10)]
    n_lmd_payload = _field(v1, 40, 20)
    lmd_bits = _field(v1, 60, 3) - 7
    header_size = _field(v2, 0, 32)
    l_state, m_state, d_state = _field(v2, 32, 10), _field(v2, 42, 10), _field(v2, 52, 10)

    freqs = _read_freqs(buf, p + 32, p + header_size) if header_size > 32 else [0] * 360
    l_tab = _fse_table(64, freqs[0:20], _L_EXTRA, _L_BASE)
    m_tab = _fse_table(64, freqs[20:40], _M_EXTRA, _M_BASE)
    d_tab = _fse_table(256, freqs[40:104], _D_EXTRA, _D_BASE)
    lit_tab = _fse_table(1024, freqs[104:360])

    # literals: 4 interleaved FSE states
    lit_start = p + header_size
    # refills may read ahead into the header bytes (never consumed) – only the buffer start is a limit
    bits = _BitIn(buf, 0, lit_start + n_lit_payload, literal_bits)
    lits = bytearray(n_literals + 4)
    s0, s1, s2, s3 = lit_state
    for i in range(0, n_literals, 4):
        bits.flush()
        k, sym, delta, _ = lit_tab[s0]; s0 = delta + bits.pull(k); lits[i] = sym
        k, sym, delta, _ = lit_tab[s1]; s1 = delta + bits.pull(k); lits[i + 1] = sym
        k, sym, delta, _ = lit_tab[s2]; s2 = delta + bits.pull(k); lits[i + 2] = sym
        k, sym, delta, _ = lit_tab[s3]; s3 = delta + bits.pull(k); lits[i + 3] = sym

    # L/M/D triples
    lmd_start = lit_start + n_lit_payload
    bits = _BitIn(buf, 0, lmd_start + n_lmd_payload, lmd_bits)
    target = len(out) + n_raw
    lp = 0
    d = 0
    for _ in range(n_matches):
        bits.flush()
        tb, vb, delta, vbits = l_tab[l_state]
        x = bits.pull(tb); l_state = delta + (x >> vbits); L = vb + (x & ((1 << vbits) - 1))
        tb, vb, delta, vbits = m_tab[m_state]
        x = bits.pull(tb); m_state = delta + (x >> vbits); M = vb + (x & ((1 << vbits) - 1))
        tb, vb, delta, vbits = d_tab[d_state]
        x = bits.pull(tb); d_state = delta + (x >> vbits); nd = vb + (x & ((1 << vbits) - 1))
        if nd:
            d = nd
        if L:
            out += lits[lp:lp + L]
            lp += L
        if M:
            _copy_match(out, d, M)
    if len(out) != target:
        raise DecodeError("LZFSE: falsche Ausgabelänge")
    return p + header_size + n_lit_payload + n_lmd_payload


def _copy_match(out, d, m):
    if d <= 0 or d > len(out):
        raise DecodeError("LZFSE: ungültige Distanz")
    start = len(out) - d
    if d >= m:
        out += out[start:start + m]
    else:
        pat = bytes(out[start:])
        out += (pat * (m // d + 1))[:m]


def _lzvn(buf, p, end, out, n_raw):
    target = len(out) + n_raw
    d = 0
    while p < end and len(out) < target:
        op = buf[p]
        L = M = 0
        lo = op & 7
        if op == 0x06:                      # end of stream
            break
        if op in (0x0E, 0x16):              # nop
            p += 1
            continue
        if 0xA0 <= op <= 0xBF:              # medium distance
            b1, b2 = buf[p + 1], buf[p + 2]
            L = (op >> 3) & 3
            M = (((op & 7) << 2) | (b1 & 3)) + 3
            d = (b1 >> 2) | (b2 << 6)
            p += 3
        elif op == 0xE0:                    # large literal
            L = buf[p + 1] + 16
            p += 2
        elif 0xE1 <= op <= 0xEF:            # small literal
            L = op & 0xF
            p += 1
        elif op == 0xF0:                    # large match, previous distance
            M = buf[p + 1] + 16
            p += 2
        elif 0xF1 <= op <= 0xFF:            # small match, previous distance
            M = op & 0xF
            p += 1
        elif 0x70 <= op <= 0x7F or (op < 0x40 and lo == 6):
            raise DecodeError("LZVN: unbekannter Befehl")
        else:
            L = op >> 6
            M = ((op >> 3) & 7) + 3
            if lo == 7:                     # large distance
                d = buf[p + 1] | (buf[p + 2] << 8)
                p += 3
            elif lo == 6:                   # previous distance
                p += 1
            else:                           # small distance
                d = (lo << 8) | buf[p + 1]
                p += 2
        if L:
            out += buf[p:p + L]
            p += L
        if M:
            _copy_match(out, d, M)
    if len(out) != target:
        raise DecodeError("LZVN: falsche Ausgabelänge")


def lzfse_decompress(buf: bytes) -> bytes:
    out = bytearray()
    p = 0
    while p + 4 <= len(buf):
        magic = buf[p:p + 4]
        if magic == b"bvx$":
            return bytes(out)
        if magic == b"bvx-":
            n = struct.unpack_from("<I", buf, p + 4)[0]
            out += buf[p + 8:p + 8 + n]
            p += 8 + n
        elif magic == b"bvxn":
            n_raw, n_payload = struct.unpack_from("<II", buf, p + 4)
            _lzvn(buf, p + 12, p + 12 + n_payload, out, n_raw)
            p += 12 + n_payload
        elif magic == b"bvx2":
            p = _lzfse_block_v2(buf, p, out)
        else:
            raise DecodeError(f"LZFSE: unbekannter Block {magic!r}")
    raise DecodeError("LZFSE: Ende fehlt")


# ================================================================ BOM / CAR
class _Bom:
    def __init__(self, data: bytes):
        if data[:8] != b"BOMStore":
            raise DecodeError("keine Asset-Katalog-Datei")
        _, _, idx_off, _, vars_off, _ = struct.unpack_from(">6I", data, 8)
        n = struct.unpack_from(">I", data, idx_off)[0]
        self.data = data
        self.blocks = [struct.unpack_from(">II", data, idx_off + 4 + i * 8) for i in range(n)]
        self.vars = {}
        nv = struct.unpack_from(">I", data, vars_off)[0]
        p = vars_off + 4
        for _ in range(nv):
            bi, ln = struct.unpack_from(">IB", data, p)
            self.vars[data[p + 5:p + 5 + ln].decode("latin-1")] = bi
            p += 5 + ln

    def block(self, i) -> bytes:
        a, ln = self.blocks[i]
        return self.data[a:a + ln]

    def tree(self, name):
        if name not in self.vars:
            return
        t = self.block(self.vars[name])
        if t[:4] != b"tree":
            return
        node = self.block(struct.unpack_from(">I", t, 8)[0])
        for _ in range(64):                          # walk down to the first leaf
            if struct.unpack_from(">H", node, 0)[0]:
                break
            node = self.block(struct.unpack_from(">I", node, 12)[0])
        seen = 0
        while node and seen < 100000:
            _, cnt, fwd, _ = struct.unpack_from(">HHII", node, 0)
            for i in range(cnt):
                vi, ki = struct.unpack_from(">II", node, 12 + i * 8)
                seen += 1
                yield self.block(ki), self.block(vi)
            node = self.block(fwd) if fwd else None


ATTR_IDENTIFIER = 17
ATTR_SCALE = 12


def _facets(bom):
    """facet name -> identifier"""
    out = {}
    for k, v in bom.tree("FACETKEYS"):
        name = k.decode("utf-8", "replace")
        if len(v) < 6:
            continue
        cnt = struct.unpack_from("<H", v, 4)[0]
        for i in range(cnt):
            a, val = struct.unpack_from("<HH", v, 6 + i * 4)
            if a == ATTR_IDENTIFIER:
                out[name] = val
    return out


def _renditions(bom):
    kf = bom.block(bom.vars["KEYFORMAT"])
    n = struct.unpack_from("<I", kf, 8)[0]
    attrs = struct.unpack_from(f"<{n}I", kf, 12)
    for k, v in bom.tree("RENDITIONS"):
        if len(v) < 184 or v[:4] != b"ISTC":
            continue
        keys = dict(zip(attrs, struct.unpack_from(f"<{min(n, len(k) // 2)}H", k)))
        _, _, _, w, h, scale, pixfmt, _ = struct.unpack_from("<4sIIIIIII", v, 0)
        name = v[40:168].split(b"\0")[0].decode("utf-8", "replace")
        tlv_len, _, _, r_len = struct.unpack_from("<4I", v, 168)
        tlv = v[184:184 + tlv_len]
        yield {"keys": keys, "name": name, "w": w, "h": h, "scale": scale,
               "fmt": pixfmt.to_bytes(4, "little")[::-1], "tlv": tlv,
               "data": v[184 + tlv_len:184 + tlv_len + r_len]}


def _bytes_per_row(r):
    tlv, p = r["tlv"], 0
    while p + 8 <= len(tlv):
        t, ln = struct.unpack_from("<II", tlv, p)
        if t == 1007 and ln >= 4:
            return struct.unpack_from("<I", tlv, p + 8)[0]
        p += 8 + ln
    return r["w"] * 4


def _decompress(kind, payload):
    if kind == 0:
        return payload
    if kind == 4:
        return lzfse_decompress(payload)
    if kind == 2:
        return zlib.decompress(payload)
    raise DecodeError(f"Kompression {kind} nicht unterstützt")


def _pixels(r):
    """BGRA (premultiplied) rows of an ARGB rendition."""
    d = r["data"]
    if d[:4] != b"MLEC":
        raise DecodeError("kein Bitmap")
    flags, kind, n = struct.unpack_from("<III", d, 4)
    if d[16:20] == b"KCBC":                          # chunked: n chunks follow
        out, p = bytearray(), 16
        for _ in range(n):
            if d[p:p + 4] != b"KCBC":
                raise DecodeError("Chunk defekt")
            ln = struct.unpack_from("<I", d, p + 16)[0]
            out += _decompress(kind, d[p + 20:p + 20 + ln])
            p += 20 + ln
        return bytes(out)
    return _decompress(kind, d[16:16 + n])


def _png(w, h, bgra, stride) -> bytes:
    rows = bytearray()
    for y in range(h):
        row = bytearray(bgra[y * stride:y * stride + w * 4])
        rgba = bytearray(len(row))
        rgba[0::4], rgba[1::4], rgba[2::4], rgba[3::4] = row[2::4], row[1::4], row[0::4], row[3::4]
        if rgba[3::4].count(255) != w:               # undo premultiplied alpha
            for i in range(3, len(rgba), 4):
                a = rgba[i]
                if 0 < a < 255:
                    for c in (i - 3, i - 2, i - 1):
                        rgba[c] = min(255, rgba[c] * 255 // a)
        rows += b"\0" + rgba

    def chunk(t, body):
        return struct.pack(">I", len(body)) + t + body + struct.pack(">I", zlib.crc32(t + body) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b""))


def icon_png(car: bytes, names, max_width=1024):
    """
    Best icon for one of the asset names (e.g. "AppIcon", tvOS "App Icon") as PNG, or None.
    Prefers the flattened image of a layered (tvOS) icon, then the largest plain bitmap.
    """
    bom = _Bom(car)
    facets = _facets(bom)
    ids = {facets[n] for n in names if n in facets}
    if not ids:
        # tvOS: "App Icon" facet may only exist as its layers ("App Icon/Back/Content")
        ids = {v for k, v in facets.items() if any(k == n or k.startswith(n + "/") for n in names)}
    if not ids:
        return None
    cands = []
    for r in _renditions(bom):
        if r["keys"].get(ATTR_IDENTIFIER) not in ids or r["fmt"] != b"ARGB" or not r["w"] or not r["h"]:
            continue
        flat = r["name"].startswith("ZZZZFlattenedImage")
        if r["name"].startswith(("ZZZZRadiosity", "ZZZZPackedAsset")):
            continue
        fits = r["w"] <= max_width
        cands.append(((flat, fits, r["w"] if fits else -r["w"]), r))
    cands.sort(key=lambda c: c[0], reverse=True)
    for _, r in cands:
        try:
            px = _pixels(r)
            stride = _bytes_per_row(r)
            if len(px) < stride * (r["h"] - 1) + r["w"] * 4:
                continue
            return _png(r["w"], r["h"], px, stride)
        except (DecodeError, IndexError, struct.error, zlib.error):
            continue
    return None
