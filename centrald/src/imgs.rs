// pasted images are stored on central the moment they are pasted. the prompt then carries a token
// '[Image: <name>]' that is plain text: copy it, cut it, move it to another session, reload the page,
// the picture comes along because the server looks the name up when the message is sent.
// (before, the picture lived only in the tab's memory next to an '[Image #n]', so copied text lost it)
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

const KEEP_DAYS: u64 = 30;

fn dir(data: &Path) -> PathBuf {
    data.join("uploads").join("_img")
}

fn ext(media_type: &str) -> Option<&'static str> {
    match media_type {
        "image/png" => Some("png"),
        "image/jpeg" => Some("jpg"),
        "image/gif" => Some("gif"),
        "image/webp" => Some("webp"),
        _ => None,
    }
}

fn mime(name: &str) -> Option<&'static str> {
    match name.rsplit('.').next()? {
        "png" => Some("image/png"),
        "jpg" => Some("image/jpeg"),
        "gif" => Some("image/gif"),
        "webp" => Some("image/webp"),
        _ => None,
    }
}

// --- name = first 10 hex of the content hash + extension, so the same picture gets the same name
pub fn save(data: &Path, media_type: &str, raw: &[u8]) -> Result<String, String> {
    let e = ext(media_type).ok_or_else(|| format!("unsupported image type {media_type}"))?;
    if raw.is_empty() {
        return Err("empty image".into());
    }
    let d = dir(data);
    std::fs::create_dir_all(&d).map_err(|e| format!("images: {e}"))?;
    prune(&d);
    let hash: String = crate::util::hex(&Sha256::digest(raw)[..5]);
    let name = format!("{hash}.{e}");
    let p = d.join(&name);
    if !p.exists() {
        std::fs::write(&p, raw).map_err(|e| format!("images: {e}"))?;
    }
    Ok(name)
}

fn ok_name(n: &str) -> bool {
    let Some((h, e)) = n.split_once('.') else { return false };
    h.len() == 10 && h.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()) && matches!(e, "png" | "jpg" | "gif" | "webp")
}

// --- every '[Image: name]' that exists becomes '[Image #k]' (k counts up from `first`) and its picture
// is returned in the same order. unknown names stay as they are, the text still says what was meant
pub fn resolve(data: &Path, text: &str, first: usize, max: usize) -> (String, Vec<(String, Vec<u8>)>) {
    let d = dir(data);
    let (mut out, mut imgs, mut rest) = (String::new(), Vec::new(), text);
    const OPEN: &str = "[Image: ";
    while let Some(i) = rest.find(OPEN) {
        let after = &rest[i + OPEN.len()..];
        let hit = after.find(']').map(|j| (&after[..j], j)).filter(|(n, _)| ok_name(n));
        match hit.and_then(|(n, j)| std::fs::read(d.join(n)).ok().map(|b| (n, j, b))) {
            Some((n, j, bytes)) if imgs.len() < max => {
                out.push_str(&rest[..i]);
                out.push_str(&format!("[Image #{}]", first + imgs.len()));
                imgs.push((mime(n).unwrap_or("image/png").to_string(), bytes));
                rest = &after[j + 1..];
            }
            _ => {
                out.push_str(&rest[..i + OPEN.len()]);
                rest = after;
            }
        }
    }
    out.push_str(rest);
    (out, imgs)
}

// --- a stored picture by name, for the thumbnails in the history
pub fn load(data: &Path, name: &str) -> Option<(&'static str, Vec<u8>)> {
    if !ok_name(name) {
        return None;
    }
    Some((mime(name)?, std::fs::read(dir(data).join(name)).ok()?))
}

fn prune(d: &Path) {
    let Ok(rd) = std::fs::read_dir(d) else { return };
    let old = SystemTime::now() - Duration::from_secs(KEEP_DAYS * 86400);
    for e in rd.flatten() {
        if e.metadata().and_then(|m| m.modified()).map(|t| t < old).unwrap_or(false) {
            let _ = std::fs::remove_file(e.path());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn save_and_resolve() {
        let data = std::env::temp_dir().join(format!("cc-imgs-{}", uuid::Uuid::new_v4().simple()));
        let a = save(&data, "image/png", b"one").unwrap();
        let b = save(&data, "image/jpeg", b"two").unwrap();
        assert_eq!(save(&data, "image/png", b"one").unwrap(), a);
        assert!(ok_name(&a) && a.ends_with(".png") && b.ends_with(".jpg"));
        assert!(save(&data, "text/html", b"x").is_err());
        let text = format!("look [Image: {b}] and [Image: {a}] and again [Image: {a}], not [Image: 0000000000.png] nor [Image: ../x.png]");
        let (t, imgs) = resolve(&data, &text, 1, 10);
        assert_eq!(t, "look [Image #1] and [Image #2] and again [Image #3], not [Image: 0000000000.png] nor [Image: ../x.png]");
        assert_eq!(imgs.iter().map(|i| (i.0.as_str(), i.1.as_slice())).collect::<Vec<_>>(), vec![("image/jpeg", &b"two"[..]), ("image/png", &b"one"[..]), ("image/png", &b"one"[..])]);
        // numbering can start later (old style images in the same message), and stops at the limit
        let (t, imgs) = resolve(&data, &format!("[Image: {a}][Image: {b}]"), 3, 1);
        assert_eq!((t, imgs.len()), (format!("[Image #3][Image: {b}]"), 1));
        assert_eq!(resolve(&data, "nothing here [Image #1]", 1, 10).0, "nothing here [Image #1]");
        let _ = std::fs::remove_dir_all(data);
    }
}
