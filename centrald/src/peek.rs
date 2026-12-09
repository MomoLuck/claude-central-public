// --- read one file of a session for the app: only inside its cwd, text, a small image or raw bytes
use serde_json::{json, Value};
use std::path::Path;

pub const MAX_TEXT: usize = 512 << 10;
pub const MAX_IMAGE: u64 = 2 << 20;

// --- never shown, even inside the cwd
const SECRET: [&str; 3] = [".ssh", ".gnupg", ".credentials.json"];

fn mime(p: &Path) -> Option<&'static str> {
    match p.extension()?.to_str()?.to_ascii_lowercase().as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "gif" => Some("image/gif"),
        "webp" => Some("image/webp"),
        _ => None,
    }
}

// --- bare name like `x.docx` -> newest file with that name below the folder, bounded walk
const SKIP: [&str; 5] = ["node_modules", "target", "build", "venv", "__pycache__"];
const WALK_MAX: usize = 20_000;
fn find(root: &Path, name: &str) -> Option<std::path::PathBuf> {
    let mut best: Option<(std::time::SystemTime, std::path::PathBuf)> = None;
    let mut todo = vec![(root.to_path_buf(), 0u8)];
    let mut seen = 0;
    while let Some((dir, depth)) = todo.pop() {
        for e in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            seen += 1;
            if seen > WALK_MAX {
                return best.map(|b| b.1);
            }
            let n = e.file_name();
            let n = n.to_string_lossy();
            // --- file_type does not follow symlinks
            let Ok(t) = e.file_type() else { continue };
            if t.is_dir() {
                if depth < 6 && !n.starts_with('.') && !SKIP.contains(&n.as_ref()) {
                    todo.push((e.path(), depth + 1));
                }
            } else if t.is_file() && n == name {
                let m = e.metadata().and_then(|m| m.modified()).unwrap_or(std::time::UNIX_EPOCH);
                if best.as_ref().is_none_or(|b| m > b.0) {
                    best = Some((m, e.path()));
                }
            }
        }
    }
    best.map(|b| b.1)
}

// --- path from the transcript -> real file inside the session folder, or why not
fn resolve(cwd: &str, rel: &str) -> Result<(std::path::PathBuf, std::path::PathBuf), (u16, String)> {
    let root = std::fs::canonicalize(cwd).map_err(|_| (404, "session folder is gone".to_string()))?;
    if root.parent().is_none() {
        return Err((403, "session runs in /".into()));
    }
    let rel = rel.trim();
    let p = match std::fs::canonicalize(root.join(rel)) {
        Ok(p) => p,
        Err(_) if !rel.contains('/') && !rel.starts_with('.') => {
            let f = find(&root, rel).ok_or_else(|| (404, format!("{rel} does not exist")))?;
            std::fs::canonicalize(f).map_err(|_| (404, format!("{rel} does not exist")))?
        }
        Err(_) => return Err((404, format!("{rel} does not exist"))),
    };
    if !p.starts_with(&root) {
        return Err((403, "outside the session folder".into()));
    }
    if p.strip_prefix(&root).unwrap().components().any(|c| SECRET.contains(&c.as_os_str().to_str().unwrap_or(""))) {
        return Err((403, "not shown".into()));
    }
    Ok((root, p))
}

pub const MAX_RAW: u64 = 50 << 20;

// --- whole file as bytes, for opening docx/pdf/... on the device
pub fn raw(cwd: &str, rel: &str) -> Result<(String, Vec<u8>), (u16, String)> {
    let (_, p) = resolve(cwd, rel)?;
    let md = std::fs::metadata(&p).map_err(|e| (404, e.to_string()))?;
    if !md.is_file() {
        return Err((400, "not a file".into()));
    }
    if md.len() > MAX_RAW {
        return Err((413, "file is larger than 50 MB".into()));
    }
    let name = p.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_else(|| "file".into());
    Ok((name, std::fs::read(&p).map_err(|e| (500, e.to_string()))?))
}

pub fn read(cwd: &str, rel: &str) -> Result<Value, (u16, String)> {
    let (root, p) = resolve(cwd, rel)?;
    let md = std::fs::metadata(&p).map_err(|e| (404, e.to_string()))?;
    if !md.is_file() {
        return Err((400, "not a file".into()));
    }
    let shown = p.strip_prefix(&root).unwrap().to_string_lossy().to_string();
    if mime(&p).is_some() {
        if md.len() > MAX_IMAGE {
            return Err((413, "image is larger than 2 MB".into()));
        }
        let b = std::fs::read(&p).map_err(|e| (500, e.to_string()))?;
        return Ok(show(&shown, md.len(), b));
    }
    let mut b = Vec::with_capacity(md.len().min(MAX_TEXT as u64) as usize);
    use std::io::Read;
    std::fs::File::open(&p).and_then(|f| f.take(MAX_TEXT as u64).read_to_end(&mut b)).map_err(|e| (500, e.to_string()))?;
    Ok(show(&shown, md.len(), b))
}

// --- bytes (whole image, or text cut at MAX_TEXT) -> what the app shows
fn show(shown: &str, size: u64, mut b: Vec<u8>) -> Value {
    if let Some(m) = mime(Path::new(shown)) {
        if size > MAX_IMAGE {
            return json!({"path": shown, "size": size, "binary": true});
        }
        return json!({"path": shown, "size": size, "image": m, "data": crate::util::b64(&b)});
    }
    b.truncate(MAX_TEXT);
    let md_len = size;
    if b.contains(&0) {
        return json!({"path": shown, "size": md_len, "binary": true});
    }
    // --- cut at the limit may split a utf-8 char, drop the broken tail only
    let text = match String::from_utf8(b) {
        Ok(t) => t,
        Err(e) if md_len > MAX_TEXT as u64 && e.utf8_error().error_len().is_none() => {
            let n = e.utf8_error().valid_up_to();
            String::from_utf8(e.into_bytes()[..n].to_vec()).unwrap()
        }
        Err(_) => return json!({"path": shown, "size": md_len, "binary": true}),
    };
    json!({"path": shown, "size": md_len, "text": text, "cut": md_len > MAX_TEXT as u64})
}

// --- not in the session folder -> maybe a file-reptile path like `Docs/x.docx` or `Vault/Docs/x.docx`
// only vaults with the claude-central switch on, same key as `fr`
const FR_KEY: &str = "/home/central/.config/fr-central/key";

fn fr_get(url: &str, key: &str, vault: &str, path: &str) -> Option<(String, Vec<u8>)> {
    use std::io::Read;
    let a = ureq::AgentBuilder::new().timeout(std::time::Duration::from_secs(10)).build();
    let r = a.get(&format!("{url}/api/download")).query("path", path).set("X-FR-Central", key).set("X-FR-Vault", vault).call().ok()?;
    if r.header("content-length").and_then(|l| l.parse::<u64>().ok()).is_some_and(|l| l > MAX_RAW) {
        return None;
    }
    let mut b = Vec::new();
    r.into_reader().take(MAX_RAW + 1).read_to_end(&mut b).ok()?;
    if b.len() as u64 > MAX_RAW {
        return None;
    }
    let name = path.rsplit('/').next().unwrap_or(path).to_string();
    Some((name, b))
}

fn fr_find(rel: &str) -> Option<(String, String, Vec<u8>)> {
    let rel = rel.trim().trim_start_matches('/');
    if !rel.contains('/') || rel.split('/').any(|c| c == ".." || c.is_empty()) {
        return None;
    }
    let url = std::env::var("CENTRAL_FR_URL").ok().filter(|u| !u.is_empty())?;
    let key = std::fs::read_to_string(std::env::var("CENTRAL_FR_KEY").unwrap_or_else(|_| FR_KEY.into())).ok()?;
    let key = key.trim();
    let a = ureq::AgentBuilder::new().timeout(std::time::Duration::from_secs(5)).build();
    let v: Value = a.get(&format!("{url}/api/central/vaults")).set("X-FR-Central", key).call().ok()?.into_json().ok()?;
    let vaults: Vec<(String, String)> = v["vaults"].as_array()?.iter().filter_map(|x| Some((x["id"].as_str()?.to_string(), x["name"].as_str()?.to_string()))).collect();
    // --- first component is a vault name -> that vault only
    let (head, rest) = rel.split_once('/').unwrap();
    for (id, name) in &vaults {
        if name.eq_ignore_ascii_case(head) {
            if let Some((n, b)) = fr_get(&url, key, id, rest) {
                return Some((format!("{name}/{rest}"), n, b));
            }
        }
    }
    vaults.iter().find_map(|(id, name)| fr_get(&url, key, id, rel).map(|(n, b)| (format!("{name}/{rel}"), n, b)))
}

// --- own sessions: session folder first, then file-reptile
pub fn read_any(cwd: &str, rel: &str) -> Result<Value, (u16, String)> {
    match read(cwd, rel) {
        Err((404, e)) => fr_find(rel).map(|(shown, _, b)| show(&shown, b.len() as u64, b)).ok_or((404, e)),
        r => r,
    }
}

pub fn raw_any(cwd: &str, rel: &str) -> Result<(String, Vec<u8>), (u16, String)> {
    match raw(cwd, rel) {
        Err((404, e)) => fr_find(rel).map(|(_, n, b)| (n, b)).ok_or((404, e)),
        r => r,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp() -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("peek-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(d.join("src")).unwrap();
        std::fs::create_dir_all(d.join(".ssh")).unwrap();
        std::fs::write(d.join("src/a.md"), "# hi\n").unwrap();
        std::fs::write(d.join(".ssh/id"), "secret").unwrap();
        std::fs::write(d.join("bin"), [1u8, 0, 2]).unwrap();
        std::fs::write(d.join("p.png"), [137u8, 80, 78, 71]).unwrap();
        d
    }

    #[test]
    fn inside_only() {
        let d = tmp();
        let c = d.to_str().unwrap();
        assert_eq!(read(c, "src/a.md").unwrap()["text"], "# hi\n");
        assert_eq!(read(c, &d.join("src/a.md").to_string_lossy()).unwrap()["path"], "src/a.md");
        assert_eq!(read(c, "../").unwrap_err().0, 403);
        assert_eq!(read(c, "src/../../").unwrap_err().0, 403);
        assert_eq!(read(c, "/etc/passwd").unwrap_err().0, 403);
        assert_eq!(read(c, ".ssh/id").unwrap_err().0, 403);
        assert_eq!(read(c, "bin").unwrap()["binary"], true);
        assert_eq!(raw(c, "bin").unwrap().1, vec![1u8, 0, 2]);
        assert_eq!(raw(c, "../").unwrap_err().0, 403);
        assert_eq!(raw(c, ".ssh/id").unwrap_err().0, 403);
        assert_eq!(read(c, "src").unwrap_err().0, 400);
        assert_eq!(read(c, "nope").unwrap_err().0, 404);
        assert_eq!(read(c, "a.md").unwrap()["path"], "src/a.md");
        assert_eq!(read(c, "id").unwrap_err().0, 404);
        assert_eq!(read(c, "p.png").unwrap()["data"], "iVBORw==");
        std::os::unix::fs::symlink("/etc", d.join("out")).unwrap();
        assert_eq!(read(c, "out/hostname").unwrap_err().0, 403);
        assert_eq!(read(c, "hostname").unwrap_err().0, 404);
        assert_eq!(read("/", "etc/hostname").unwrap_err().0, 403);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn big_text_is_cut() {
        let d = tmp();
        let s = format!("a{}", "ä".repeat(MAX_TEXT));
        std::fs::write(d.join("big.txt"), &s).unwrap();
        let v = read(d.to_str().unwrap(), "big.txt").unwrap();
        assert_eq!(v["cut"], true);
        assert_eq!(v["text"].as_str().unwrap().len(), MAX_TEXT - 1);
        std::fs::remove_dir_all(d).unwrap();
    }
}
