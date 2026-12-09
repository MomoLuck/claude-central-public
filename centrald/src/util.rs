// small helpers more than one module needs: time, files, ids, encodings
use serde_json::Value;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

// --- local time of the box
pub fn local_tm(ms: u64) -> libc::tm {
    let t = (ms / 1000) as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe {
        libc::localtime_r(&t, &mut tm);
    }
    tm
}

// --- tokens, keys, codes, state: atomic and only readable by us, no matter the umask.
// own tmp name per write, two writers at once never share one
pub fn put_private(p: &Path, body: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let name = p.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    let tmp = p.with_file_name(format!(".{name}.{}.tmp", &uuid::Uuid::new_v4().simple().to_string()[..8]));
    let mut o = std::fs::OpenOptions::new();
    o.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut o, 0o600);
    let r = o.open(&tmp).and_then(|mut f| {
        f.write_all(body)?;
        #[cfg(unix)]
        std::fs::set_permissions(&tmp, std::os::unix::fs::PermissionsExt::from_mode(0o600))?;
        std::fs::rename(&tmp, p)
    });
    if r.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    r
}

// --- jsonl with a "t" in ms, lossy (a torn line after a crash must not wipe the rest), newer than cut
pub fn read_jsonl_since(p: &Path, cut: u64) -> Vec<Value> {
    String::from_utf8_lossy(&std::fs::read(p).unwrap_or_default()).lines().filter_map(|l| serde_json::from_str::<Value>(l).ok()).filter(|v| v["t"].as_u64().is_some_and(|t| t >= cut)).collect()
}

// --- only root may be able to change what root runs or serves
pub fn root_only(p: &Path) -> Result<(), String> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let m = std::fs::symlink_metadata(p).map_err(|e| format!("{}: {e}", p.display()))?;
    if m.file_type().is_symlink() {
        return Err(format!("{} is a symlink", p.display()));
    }
    if m.uid() != 0 || m.permissions().mode() & 0o022 != 0 {
        return Err(format!("{} must be owned by root and not group/other writable", p.display()));
    }
    Ok(())
}

// --- folder names of apps and pages: letters, digits, - and _
pub fn id_ok(id: &str, max: usize) -> bool {
    !id.is_empty() && id.len() <= max && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

pub fn hex(b: &[u8]) -> String {
    b.iter().map(|b| format!("{b:02x}")).collect()
}

// --- base64, no crate for 30 lines
pub fn b64(b: &[u8]) -> String {
    const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut s = String::with_capacity(b.len().div_ceil(3) * 4);
    for c in b.chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            s.push(if i <= c.len() { A[(n >> (18 - 6 * i) & 63) as usize] as char } else { '=' });
        }
    }
    s
}

// --- padding and line breaks are skipped (pem), anything else that isn't base64 = broken upload
pub fn unb64(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len() / 4 * 3);
    let (mut acc, mut bits) = (0u32, 0);
    for ch in s.bytes() {
        let v = match ch {
            b'A'..=b'Z' => ch - b'A',
            b'a'..=b'z' => ch - b'a' + 26,
            b'0'..=b'9' => ch - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            b'=' | b' ' | b'\n' | b'\r' | b'\t' => continue,
            _ => return None,
        };
        acc = (acc << 6) | v as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64() {
        assert_eq!(b64(b""), "");
        assert_eq!(b64(b"f"), "Zg==");
        assert_eq!(b64(b"fo"), "Zm8=");
        assert_eq!(b64(b"foo"), "Zm9v");
        assert_eq!(b64(b"foobar"), "Zm9vYmFy");
        for s in [&b""[..], b"f", b"fo", b"foo", b"foobar", &[0, 255, 7, 128]] {
            assert_eq!(unb64(&b64(s)).unwrap(), s);
        }
        assert_eq!(unb64("Zm9v\nYmFy\r\n").unwrap(), b"foobar");
        assert!(unb64("Zm9v*").is_none());
        assert!(unb64("data:image/png;base64,Zm9v").is_none());
    }

    #[test]
    fn ids_and_hex() {
        assert!(id_ok("space-haven", 40) && id_ok("pve", 64));
        assert!(!id_ok("", 40) && !id_ok("../x", 40) && !id_ok("a b", 40) && !id_ok(&"a".repeat(41), 40));
        assert_eq!(hex(&[0, 15, 255]), "000fff");
    }

    #[test]
    fn private_write() {
        let d = std::env::temp_dir().join(format!("cc-util-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&d).unwrap();
        let p = d.join("x.json");
        put_private(&p, b"1").unwrap();
        put_private(&p, b"22").unwrap();
        assert_eq!(std::fs::read(&p).unwrap(), b"22");
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&p).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::read_dir(&d).unwrap().count(), 1);
        std::fs::remove_dir_all(d).unwrap();
    }
}
