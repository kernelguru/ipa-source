// Minimal Mach-O editing (64-bit, thin or fat): read/rename/remove/add dylib load commands,
// rpaths and the SDK version. The file keeps its size; new commands go into the header padding.
// Any existing signature becomes invalid – the app is signed afterwards anyway.

type Res<T> = Result<T, String>;

const MH_MAGIC_64: u32 = 0xfeed_facf;
const FAT_MAGIC: u32 = 0xcafe_babe;
const FAT_MAGIC_64: u32 = 0xcafe_babf;
const CPU_ARM64: u32 = 0x0100_000c;

const LC_SEGMENT_64: u32 = 0x19;
const LC_LOAD_DYLIB: u32 = 0xc;
const LC_ID_DYLIB: u32 = 0xd;
const LC_LOAD_WEAK_DYLIB: u32 = 0x8000_0018;
const LC_REEXPORT_DYLIB: u32 = 0x8000_001f;
const LC_LAZY_LOAD_DYLIB: u32 = 0x20;
const LC_LOAD_UPWARD_DYLIB: u32 = 0x8000_0023;
const LC_RPATH: u32 = 0x8000_001c;
const LC_BUILD_VERSION: u32 = 0x32;
const LC_VERSION_MIN_IPHONEOS: u32 = 0x25;
const LC_ENCRYPTION_INFO_64: u32 = 0x2c;

fn u32le(d: &[u8], o: usize) -> Res<u32> {
    d.get(o..o + 4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]])).ok_or("Mach-O abgeschnitten".into())
}
fn u32be(d: &[u8], o: usize) -> Res<u32> {
    u32le(d, o).map(u32::swap_bytes)
}
fn u64be(d: &[u8], o: usize) -> Res<u64> {
    Ok(((u32be(d, o)? as u64) << 32) | u32be(d, o + 4)? as u64)
}

pub fn is_macho(d: &[u8]) -> bool {
    if d.len() < 32 {
        return false;
    }
    let (le, be) = (u32le(d, 0).unwrap_or(0), u32be(d, 0).unwrap_or(0));
    // 0xcafebabe is also a Java class file: there the next word is a version > 40
    le == MH_MAGIC_64 || ((be == FAT_MAGIC || be == FAT_MAGIC_64) && u32be(d, 4).unwrap_or(99) < 20)
}

struct Slice {
    offset: usize,
    size: usize,
    cputype: u32,
    subtype: u32,
}

fn slices(d: &[u8]) -> Res<Vec<Slice>> {
    if u32le(d, 0)? == MH_MAGIC_64 {
        return Ok(vec![Slice { offset: 0, size: d.len(), cputype: u32le(d, 4)?, subtype: u32le(d, 8)? }]);
    }
    let magic = u32be(d, 0)?;
    if magic != FAT_MAGIC && magic != FAT_MAGIC_64 {
        return Err("keine Mach-O-Datei".into());
    }
    let wide = magic == FAT_MAGIC_64;
    let mut out = Vec::new();
    for i in 0..u32be(d, 4)? as usize {
        let o = 8 + i * if wide { 32 } else { 20 };
        let (offset, size) = if wide {
            (u64be(d, o + 8)? as usize, u64be(d, o + 16)? as usize)
        } else {
            (u32be(d, o + 8)? as usize, u32be(d, o + 12)? as usize)
        };
        if offset.checked_add(size).is_none_or(|e| e > d.len()) {
            return Err("Mach-O abgeschnitten".into());
        }
        // 32-bit slices are left alone
        if u32le(d, offset)? == MH_MAGIC_64 {
            out.push(Slice { offset, size, cputype: u32be(d, o)?, subtype: u32be(d, o + 4)? });
        }
    }
    Ok(out)
}

/// Fat library -> plain arm64 slice, if there is one. Old arm64e slices make newer iOS reject a library.
pub fn thin_arm64(d: Vec<u8>) -> Vec<u8> {
    if u32le(&d, 0) == Ok(MH_MAGIC_64) {
        return d;
    }
    let Ok(sl) = slices(&d) else { return d };
    match sl.iter().find(|s| s.cputype == CPU_ARM64 && s.subtype & 0x00ff_ffff == 0) {
        Some(s) => d[s.offset..s.offset + s.size].to_vec(),
        None => d,
    }
}

pub fn has_arm64(d: &[u8]) -> bool {
    slices(d).map(|s| s.iter().any(|s| s.cputype == CPU_ARM64)).unwrap_or(false)
}

type Cmd = Vec<u8>;

/// Load commands of one slice plus the room available for them.
fn commands(s: &[u8]) -> Res<(Vec<Cmd>, usize)> {
    let (n, total) = (u32le(s, 16)? as usize, u32le(s, 20)? as usize);
    let (mut p, end) = (32usize, 32 + total);
    if end > s.len() {
        return Err("Mach-O abgeschnitten".into());
    }
    let mut out = Vec::with_capacity(n);
    let mut first = s.len();
    for _ in 0..n {
        let (cmd, size) = (u32le(s, p)?, u32le(s, p + 4)? as usize);
        if size < 8 || p + size > end {
            return Err("ungültiges Ladekommando".into());
        }
        let c = s[p..p + size].to_vec();
        if cmd == LC_SEGMENT_64 && size >= 72 {
            for i in 0..u32le(&c, 64)? as usize {
                let sec = 72 + i * 80;
                let kind = u32le(&c, sec + 64)? & 0xff;
                let off = u32le(&c, sec + 48)? as usize;
                // zero-fill sections have no bytes in the file
                if off > 0 && !matches!(kind, 0x1 | 0xc | 0x12) {
                    first = first.min(off);
                }
            }
        }
        out.push(c);
        p += size;
    }
    Ok((out, first.saturating_sub(32)))
}

fn is_dylib_load(cmd: u32) -> bool {
    matches!(cmd, LC_LOAD_DYLIB | LC_LOAD_WEAK_DYLIB | LC_REEXPORT_DYLIB | LC_LAZY_LOAD_DYLIB | LC_LOAD_UPWARD_DYLIB)
}

fn cmd_id(c: &[u8]) -> u32 {
    u32le(c, 0).unwrap_or(0)
}

fn cmd_str(c: &[u8]) -> String {
    let o = u32le(c, 8).unwrap_or(0) as usize;
    let b = c.get(o..).unwrap_or(&[]);
    String::from_utf8_lossy(&b[..b.iter().position(|x| *x == 0).unwrap_or(b.len())]).to_string()
}

fn with_str(head: &[u8], s: &str) -> Cmd {
    let size = (head.len() + s.len() + 1).next_multiple_of(8);
    let mut c = head.to_vec();
    c.extend_from_slice(s.as_bytes());
    c.resize(size, 0);
    c[4..8].copy_from_slice(&(size as u32).to_le_bytes());
    c[8..12].copy_from_slice(&(head.len() as u32).to_le_bytes());
    c
}

fn dylib_cmd(cmd: u32, path: &str) -> Cmd {
    let mut head = [0u8; 24];
    head[0..4].copy_from_slice(&cmd.to_le_bytes());
    head[12..16].copy_from_slice(&2u32.to_le_bytes()); // timestamp
    head[16..20].copy_from_slice(&0x1_0000u32.to_le_bytes()); // current version 1.0
    head[20..24].copy_from_slice(&0x1_0000u32.to_le_bytes()); // compatibility version 1.0
    with_str(&head, path)
}

/// What to change in every 64-bit slice of a file.
#[derive(Default)]
pub struct Edit<'a> {
    /// maps an existing dylib path to a new one (None = keep)
    pub rename: Option<&'a dyn Fn(&str) -> Option<String>>,
    /// true = drop this dylib load command
    pub remove: Option<&'a dyn Fn(&str) -> bool>,
    /// new install name
    pub id: Option<String>,
    /// dylibs to load (weak: a missing file does not stop the app from starting)
    pub add: Vec<String>,
    pub rpath: Option<String>,
    /// packed version, e.g. 26.0 = 0x001a0000
    pub sdk: Option<u32>,
}

/// Applies the edit; returns whether something changed.
pub fn edit(d: &mut [u8], e: &Edit) -> Res<bool> {
    let mut changed = false;
    for sl in slices(d)? {
        let s = &mut d[sl.offset..sl.offset + sl.size];
        let (cmds, room) = commands(s)?;
        let mut new: Vec<Cmd> = Vec::with_capacity(cmds.len() + e.add.len());
        for mut c in cmds.iter().cloned() {
            let id = cmd_id(&c);
            if is_dylib_load(id) {
                let path = cmd_str(&c);
                if e.remove.is_some_and(|f| f(&path)) {
                    continue;
                }
                if let Some(np) = e.rename.and_then(|f| f(&path)) {
                    c = with_str(&c[..24], &np);
                }
            } else if id == LC_ID_DYLIB {
                if let Some(np) = &e.id {
                    c = with_str(&c[..24], np);
                }
            } else if let Some(sdk) = e.sdk {
                let at = match id {
                    LC_BUILD_VERSION => Some(16),
                    LC_VERSION_MIN_IPHONEOS => Some(12),
                    _ => None,
                };
                if let Some(at) = at {
                    if u32le(&c, at)? < sdk {
                        c[at..at + 4].copy_from_slice(&sdk.to_le_bytes());
                    }
                }
            }
            new.push(c);
        }
        for path in &e.add {
            if !new.iter().any(|c| is_dylib_load(cmd_id(c)) && cmd_str(c) == *path) {
                new.push(dylib_cmd(LC_LOAD_WEAK_DYLIB, path));
            }
        }
        if let Some(r) = &e.rpath {
            if !new.iter().any(|c| cmd_id(c) == LC_RPATH && cmd_str(c).trim_end_matches('/') == r) {
                let mut head = [0u8; 12];
                head[0..4].copy_from_slice(&LC_RPATH.to_le_bytes());
                new.push(with_str(&head, r));
            }
        }
        if new == cmds {
            continue;
        }
        let total: usize = new.iter().map(Vec::len).sum();
        let old: usize = cmds.iter().map(Vec::len).sum();
        if total > room {
            return Err(format!("kein Platz für weitere Ladekommandos (nötig {total}, frei {room} Byte)"));
        }
        s[16..20].copy_from_slice(&(new.len() as u32).to_le_bytes());
        s[20..24].copy_from_slice(&(total as u32).to_le_bytes());
        let mut p = 32;
        for c in &new {
            s[p..p + c.len()].copy_from_slice(c);
            p += c.len();
        }
        if total < old {
            s[32 + total..32 + old].fill(0);
        }
        changed = true;
    }
    Ok(changed)
}

/// Libraries a file loads (all slices, no duplicates).
pub fn dylibs(d: &[u8]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for sl in slices(d).unwrap_or_default() {
        if let Ok((cmds, _)) = commands(&d[sl.offset..sl.offset + sl.size]) {
            for c in cmds.iter().filter(|c| is_dylib_load(cmd_id(c))) {
                let p = cmd_str(c);
                if !out.contains(&p) {
                    out.push(p);
                }
            }
        }
    }
    out
}

/// App Store encryption still present (such an app never starts after re-signing).
pub fn is_encrypted(d: &[u8]) -> bool {
    slices(d).unwrap_or_default().iter().any(|sl| {
        commands(&d[sl.offset..sl.offset + sl.size])
            .map(|(c, _)| c.iter().any(|c| cmd_id(c) == LC_ENCRYPTION_INFO_64 && u32le(c, 16).unwrap_or(0) != 0))
            .unwrap_or(false)
    })
}
