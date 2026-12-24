// Unpacks the data archive of a Debian package (tweaks are shipped as .deb).
use std::{
    io::{Cursor, Read},
    path::{Component, Path, PathBuf},
};

type Res<T> = Result<T, String>;
const MAX_UNPACKED: u64 = 1 << 30;

fn read_all(r: impl Read) -> Res<Vec<u8>> {
    let mut out = Vec::new();
    r.take(MAX_UNPACKED).read_to_end(&mut out).map_err(|e| format!(".deb entpacken: {e}"))?;
    Ok(out)
}

fn unpack(name: &str, data: &[u8]) -> Res<Vec<u8>> {
    if name.ends_with(".tar") {
        Ok(data.to_vec())
    } else if name.ends_with(".gz") {
        read_all(flate2::read::MultiGzDecoder::new(data))
    } else if name.ends_with(".xz") {
        let mut out = Vec::new();
        lzma_rs::xz_decompress(&mut Cursor::new(data), &mut out).map_err(|e| format!(".deb (xz): {e:?}"))?;
        Ok(out)
    } else if name.ends_with(".lzma") {
        let mut out = Vec::new();
        lzma_rs::lzma_decompress(&mut Cursor::new(data), &mut out).map_err(|e| format!(".deb (lzma): {e:?}"))?;
        Ok(out)
    } else if name.ends_with(".zst") {
        read_all(ruzstd::decoding::StreamingDecoder::new(data).map_err(|e| format!(".deb (zstd): {e}"))?)
    } else {
        Err(format!(".deb mit unbekannter Kompression ({name})"))
    }
}

/// Extracts all regular files below `dest`; links and paths leaving `dest` are skipped.
pub fn extract(deb: &[u8], dest: &Path) -> Res<()> {
    if !deb.starts_with(b"!<arch>\n") {
        return Err("keine .deb-Datei".into());
    }
    let mut p = 8;
    while p + 60 <= deb.len() {
        let name = String::from_utf8_lossy(&deb[p..p + 16]).trim().trim_end_matches('/').to_string();
        let size: usize = String::from_utf8_lossy(&deb[p + 48..p + 58]).trim().parse().map_err(|_| ".deb beschädigt")?;
        let body = deb.get(p + 60..p + 60 + size).ok_or(".deb abgeschnitten")?;
        if name.starts_with("data.tar") {
            let tarball = unpack(&name, body)?;
            let mut ar = tar::Archive::new(Cursor::new(tarball));
            for e in ar.entries().map_err(|e| format!(".deb: {e}"))? {
                let mut e = e.map_err(|e| format!(".deb: {e}"))?;
                if !e.header().entry_type().is_file() {
                    continue;
                }
                let path = e.path().map_err(|e| format!(".deb: {e}"))?.into_owned();
                let mut rel = PathBuf::new();
                for c in path.components() {
                    match c {
                        Component::Normal(n) => rel.push(n),
                        Component::CurDir | Component::RootDir => {}
                        _ => return Err(".deb enthält ungültige Pfade".into()),
                    }
                }
                let target = dest.join(rel);
                if let Some(d) = target.parent() {
                    std::fs::create_dir_all(d).map_err(|e| e.to_string())?;
                }
                let mut f = std::fs::File::create(&target).map_err(|e| e.to_string())?;
                std::io::copy(&mut e, &mut f).map_err(|e| format!(".deb: {e}"))?;
            }
            return Ok(());
        }
        p += 60 + size + (size & 1);
    }
    Err(".deb ohne Daten".into())
}
