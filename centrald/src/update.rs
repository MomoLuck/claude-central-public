// --- auto update from github releases, read-only fine grained token
// bundle = centrald + web/ -> sha256 check, web replaced, binary swapped, restart
use crate::{shutdown, App, Dev, Res};
use axum::{extract::State, Json};
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
const BUNDLE: &str = "claude-central-linux-x86_64.tar.gz";
const BIN: &str = "centrald";
const MAX: u64 = 300 * 1024 * 1024;

#[derive(Clone, Serialize, Deserialize)]
pub struct Cfg {
    #[serde(default)]
    pub token: String,
    #[serde(default = "repo")]
    pub repo: String,
}
// --- owner/repo with the releases, set by deploy/setup.sh (or in Settings > Updates)
fn repo() -> String {
    std::env::var("CENTRAL_UPDATE_REPO").unwrap_or_default()
}
impl Default for Cfg {
    fn default() -> Self {
        Cfg { token: String::new(), repo: repo() }
    }
}

#[derive(Deserialize)]
struct Release {
    tag_name: String,
    #[serde(default)]
    assets: Vec<Asset>,
}

#[derive(Deserialize)]
struct Asset {
    name: String,
    url: String,
}

pub struct Report {
    pub updated: bool,
    pub message: String,
}

fn agent() -> ureq::Agent {
    ureq::AgentBuilder::new().timeout(std::time::Duration::from_secs(120)).user_agent("claude-central-updater").build()
}

fn latest(cfg: &Cfg) -> Result<Release, String> {
    if cfg.token.trim().is_empty() {
        return Err("no github token set".into());
    }
    let ok = !cfg.repo.is_empty() && cfg.repo.split('/').count() == 2 && cfg.repo.chars().all(|c| c.is_ascii_alphanumeric() || "-_./".contains(c));
    if !ok {
        return Err("invalid repo".into());
    }
    agent()
        .get(&format!("https://api.github.com/repos/{}/releases/latest", cfg.repo))
        .set("Accept", "application/vnd.github+json")
        .set("Authorization", &format!("Bearer {}", cfg.token.trim()))
        .call()
        .map_err(|e| format!("github: {}", short(e)))?
        .into_json()
        .map_err(|e| e.to_string())
}

fn short(e: ureq::Error) -> String {
    match e {
        ureq::Error::Status(c, _) => format!("status {c}"),
        e => e.to_string(),
    }
}

// --- one release asset by name, github https only
fn download(cfg: &Cfg, rel: &Release, name: &str) -> Result<Vec<u8>, String> {
    let a = rel.assets.iter().find(|a| a.name == name).ok_or_else(|| format!("{name} missing in release {}", rel.tag_name))?;
    if !github_https(&a.url) {
        return Err("asset url is not a github https url".into());
    }
    let r = agent()
        .get(&a.url)
        .set("Accept", "application/octet-stream")
        .set("Authorization", &format!("Bearer {}", cfg.token.trim()))
        .call()
        .map_err(|e| format!("download {name}: {}", short(e)))?;
    let mut out = Vec::new();
    r.into_reader().take(MAX).read_to_end(&mut out).map_err(|e| e.to_string())?;
    Ok(out)
}

fn verify(bytes: &[u8], sum: &str) -> Result<(), String> {
    let want = sum.split_whitespace().next().unwrap_or("").to_lowercase();
    let have = crate::util::hex(&Sha256::digest(bytes));
    if want.len() != 64 || want != have {
        return Err("checksum mismatch, update aborted".into());
    }
    Ok(())
}

// --- check once, apply if newer; caller restarts when updated
pub fn check_and_update(cfg: &Cfg, web: &Path) -> Result<Report, String> {
    let rel = latest(cfg)?;
    let v = rel.tag_name.trim_start_matches('v').to_string();
    if !is_newer(&v, VERSION) {
        return Ok(Report { updated: false, message: format!("up to date ({VERSION})") });
    }
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    if skipped(&exe).as_deref() == Some(v.as_str()) {
        return Ok(Report { updated: false, message: format!("{v} did not start, rolled back ({VERSION})") });
    }
    let bytes = download(cfg, &rel, BUNDLE)?;
    let sum = download(cfg, &rel, &format!("{BUNDLE}.sha256"))?;
    verify(&bytes, &String::from_utf8_lossy(&sum))?;
    apply(&bytes, web, &exe)?;
    let _ = std::fs::write(exe.with_file_name(PENDING), format!("{v}\n"));
    Ok(Report { updated: true, message: format!("updated to {v}, restarting") })
}

// --- start guard (deploy/centrald-guard.sh) counts starts in PENDING, rolls back to .bak and writes SKIP
const PENDING: &str = ".update-pending";
const SKIP: &str = ".update-skip";

fn skipped(exe: &Path) -> Option<String> {
    std::fs::read_to_string(exe.with_file_name(SKIP)).ok().map(|s| s.trim().to_string())
}

// --- up long enough: the guard leaves this binary alone
pub fn healthy() {
    if let Ok(exe) = std::env::current_exe() {
        let _ = std::fs::remove_file(exe.with_file_name(PENDING));
    }
}

fn plain_rel(path: &Path) -> Option<PathBuf> {
    let mut out = PathBuf::new();
    for c in path.components() {
        match c {
            Component::Normal(s) => out.push(s),
            Component::CurDir => {}
            _ => return None,
        }
    }
    (!out.as_os_str().is_empty()).then_some(out)
}

// --- whole archive is checked in ram first, nothing is written before
fn apply(bytes: &[u8], web: &Path, exe: &Path) -> Result<(), String> {
    let mut bin: Option<Vec<u8>> = None;
    let mut files: Vec<(PathBuf, Vec<u8>)> = Vec::new();
    let mut ar = tar::Archive::new(flate2::read::GzDecoder::new(bytes));
    for entry in ar.entries().map_err(|e| format!("bundle: {e}"))? {
        let mut entry = entry.map_err(|e| format!("bundle: {e}"))?;
        let path = entry.path().map_err(|e| format!("bundle: {e}"))?.into_owned();
        let kind = entry.header().entry_type();
        if kind.is_dir() {
            continue;
        }
        if !kind.is_file() {
            return Err(format!("bundle: {} is not a regular file", path.display()));
        }
        let rel = plain_rel(&path).ok_or_else(|| format!("bundle: unsafe path {}", path.display()))?;
        let mut data = Vec::new();
        entry.read_to_end(&mut data).map_err(|e| format!("bundle: {e}"))?;
        if rel == Path::new(BIN) {
            bin = Some(data);
        } else if let Ok(w) = rel.strip_prefix("web") {
            files.push((w.to_path_buf(), data));
        } else {
            return Err(format!("bundle: unexpected entry {}", rel.display()));
        }
    }
    if !files.iter().any(|(p, _)| p == Path::new("index.html")) {
        return Err("bundle: web/index.html missing".into());
    }
    let bin = bin.filter(|b| b.len() >= 1024).ok_or("bundle: binary missing or too small")?;

    let new = web.with_extension("new");
    let old = web.with_extension("old");
    let _ = std::fs::remove_dir_all(&new);
    for (rel, data) in &files {
        let t = new.join(rel);
        if let Some(p) = t.parent() {
            std::fs::create_dir_all(p).map_err(|e| format!("write web: {e}"))?;
        }
        std::fs::write(&t, data).map_err(|e| format!("write web: {e}"))?;
    }
    let _ = std::fs::remove_dir_all(&old);
    let had = std::fs::rename(web, &old).is_ok();
    if let Err(e) = std::fs::rename(&new, web) {
        if had {
            let _ = std::fs::rename(&old, web);
        }
        return Err(format!("write web: {e}"));
    }
    if let Err(e) = swap_binary(exe, &bin) {
        if had {
            let _ = std::fs::remove_dir_all(web);
            let _ = std::fs::rename(&old, web);
        }
        return Err(e);
    }
    let _ = std::fs::remove_dir_all(&old);
    Ok(())
}

// --- new binary next to the running one, old one stays as .bak
fn swap_binary(exe: &Path, bytes: &[u8]) -> Result<(), String> {
    let dir = exe.parent().ok_or("no exe dir")?;
    let tmp = dir.join(".centrald.new");
    let bak = exe.with_extension("bak");
    std::fs::write(&tmp, bytes).map_err(|e| format!("write binary: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o755)).map_err(|e| e.to_string())?;
    }
    let _ = std::fs::remove_file(&bak);
    let _ = std::fs::rename(exe, &bak);
    std::fs::rename(&tmp, exe).map_err(|e| {
        let _ = std::fs::rename(&bak, exe);
        format!("write binary: {e}")
    })
}

fn github_https(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else { return false };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = host.rsplit('@').next().unwrap_or(host);
    let host = host.split(':').next().unwrap_or("").to_ascii_lowercase();
    host == "github.com" || host.ends_with(".github.com") || host == "githubusercontent.com" || host.ends_with(".githubusercontent.com")
}

fn is_newer(cand: &str, cur: &str) -> bool {
    let parse = |s: &str| -> Vec<u64> { s.split('.').map(|x| x.chars().take_while(|c| c.is_ascii_digit()).collect::<String>().parse().unwrap_or(0)).collect() };
    let (c, o) = (parse(cand), parse(cur));
    for i in 0..c.len().max(o.len()) {
        let (a, b) = (c.get(i).copied().unwrap_or(0), o.get(i).copied().unwrap_or(0));
        if a != b {
            return a > b;
        }
    }
    false
}

// --- auto update: token comes from the phone, never goes back out
pub(crate) fn update_cfg(app: &App) -> Cfg {
    app.read("update.json").unwrap_or_default()
}

pub(crate) async fn update_get(State(app): State<Arc<App>>, _d: Dev) -> Res {
    let c = update_cfg(&app);
    Ok(Json(json!({"version": VERSION, "repo": c.repo, "token_set": !c.token.trim().is_empty(), "last": *app.update_last.lock().unwrap()})))
}

#[derive(Deserialize)]
pub(crate) struct UpdateSet {
    token: Option<String>,
    repo: Option<String>,
}

pub(crate) async fn update_set(State(app): State<Arc<App>>, d: Dev, Json(b): Json<UpdateSet>) -> Res {
    d.phone()?;
    app.edit("update.json", |c: &mut Cfg| {
        if let Some(t) = b.token {
            c.token = t.trim().chars().take(400).collect();
        }
        if let Some(r) = b.repo {
            c.repo = r.trim().chars().take(100).collect();
        }
    });
    Ok(Json(json!({"ok": true})))
}

pub(crate) async fn update_run(app: &Arc<App>) -> Result<Report, String> {
    let _one = app.updating.try_lock().map_err(|_| "update already running".to_string())?;
    let (c, web) = (update_cfg(app), app.web.clone());
    let r = tokio::task::spawn_blocking(move || check_and_update(&c, &web)).await.map_err(|e| e.to_string())?;
    *app.update_last.lock().unwrap() = match &r {
        Ok(rep) => rep.message.clone(),
        Err(e) => e.clone(),
    };
    if matches!(&r, Ok(rep) if rep.updated) {
        println!("auto update: {}", app.update_last.lock().unwrap());
        let app = app.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(2)).await;
            shutdown(&app).await;
        });
    }
    r
}

pub(crate) async fn update_check(State(app): State<Arc<App>>, d: Dev) -> Res {
    d.phone()?;
    match update_run(&app).await {
        Ok(rep) => Ok(Json(json!({"ok": true, "updated": rep.updated, "message": rep.message}))),
        Err(e) => Ok(Json(json!({"ok": false, "updated": false, "message": e}))),
    }
}

// --- every 30 min, waits while a session is working
pub(crate) async fn update_loop(app: Arc<App>) {
    tokio::time::sleep(Duration::from_secs(60)).await;
    loop {
        let busy = app.list().iter().any(|s| s.meta.lock().unwrap().status != "idle");
        if !update_cfg(&app).token.trim().is_empty() && !busy {
            if let Err(e) = update_run(&app).await {
                eprintln!("auto update: {e}");
            }
        }
        tokio::time::sleep(Duration::from_secs(if busy { 120 } else { 1800 })).await;
    }
}


#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("cc-update-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn add(tb: &mut tar::Builder<Vec<u8>>, path: &str, data: &[u8]) {
        let mut h = tar::Header::new_gnu();
        h.set_size(data.len() as u64);
        h.set_mode(0o644);
        h.set_cksum();
        tb.append_data(&mut h, path, data).unwrap();
    }

    fn gz(t: Vec<u8>) -> Vec<u8> {
        use std::io::Write;
        let mut e = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        e.write_all(&t).unwrap();
        e.finish().unwrap()
    }

    #[test]
    fn update_replaces_web_and_binary() {
        let d = tmp("full");
        let (web, exe) = (d.join("web"), d.join("centrald"));
        std::fs::create_dir_all(&web).unwrap();
        std::fs::write(web.join("index.html"), "old").unwrap();
        std::fs::write(web.join("stale.js"), "old").unwrap();
        std::fs::write(&exe, "old-binary").unwrap();
        let mut tb = tar::Builder::new(Vec::new());
        add(&mut tb, "centrald", &vec![7u8; 4096]);
        add(&mut tb, "web/index.html", b"new");
        add(&mut tb, "web/assets/a.js", b"x");

        apply(&gz(tb.into_inner().unwrap()), &web, &exe).unwrap();

        assert_eq!(std::fs::read(&exe).unwrap(), vec![7u8; 4096]);
        assert_eq!(std::fs::read_to_string(exe.with_extension("bak")).unwrap(), "old-binary");
        assert_eq!(std::fs::read_to_string(web.join("index.html")).unwrap(), "new");
        assert!(web.join("assets/a.js").exists());
        assert!(!web.join("stale.js").exists());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn bad_bundles_change_nothing() {
        let d = tmp("bad");
        let (web, exe) = (d.join("web"), d.join("centrald"));
        std::fs::create_dir_all(&web).unwrap();
        std::fs::write(web.join("index.html"), "old").unwrap();
        std::fs::write(&exe, "old-binary").unwrap();

        let mut tb = tar::Builder::new(Vec::new());
        add(&mut tb, "web/index.html", b"new");
        assert!(apply(&gz(tb.into_inner().unwrap()), &web, &exe).is_err());

        let mut tb = tar::Builder::new(Vec::new());
        add(&mut tb, "centrald", &vec![7u8; 4096]);
        add(&mut tb, "web/index.html", b"new");
        let mut h = tar::Header::new_gnu();
        h.set_entry_type(tar::EntryType::Symlink);
        h.set_size(0);
        tb.append_link(&mut h, "web/evil", "/etc/passwd").unwrap();
        assert!(apply(&gz(tb.into_inner().unwrap()), &web, &exe).is_err());

        let mut tb = tar::Builder::new(Vec::new());
        add(&mut tb, "centrald", &vec![7u8; 4096]);
        add(&mut tb, "web/index.html", b"new");
        add(&mut tb, "other.txt", b"x");
        assert!(apply(&gz(tb.into_inner().unwrap()), &web, &exe).is_err());

        assert_eq!(std::fs::read_to_string(&exe).unwrap(), "old-binary");
        assert_eq!(std::fs::read_to_string(web.join("index.html")).unwrap(), "old");
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn checks() {
        let sum: String = Sha256::digest(b"hello").iter().map(|b| format!("{b:02x}")).collect();
        assert!(verify(b"hello", &format!("{sum}  x.tar.gz\n")).is_ok());
        assert!(verify(b"hellO", &sum).is_err());
        assert!(verify(b"hello", "").is_err());
        assert!(is_newer("0.2.0", "0.1.9"));
        assert!(!is_newer("0.2.0", "0.2.0"));
        assert!(github_https("https://api.github.com/x"));
        assert!(!github_https("https://github.com.evil.io/x"));
        assert!(!github_https("http://github.com/x"));
    }
}
