// pages: small web apps of their own that show up in the menu next to Network.
// a page is a folder /etc/claude-central/pages/<id>/ with a page.json {"name": "...", "dir": "/abs/path"}.
// the files in `dir` are served under /pages/<id>/<ticket>/..., the ticket comes from an authed call
// and sits in the path so every relative url of the page carries it (an <img> can't send a header)
use serde_json::{json, Value};
use std::collections::HashMap;
use crate::util::{id_ok, now_ms, root_only};
use crate::{put_private, usage_get, App, Dev, Res};
use axum::{extract::State, http::StatusCode, response::IntoResponse, Json};
use std::sync::Arc;

#[cfg(test)]
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

const TICKET_HOURS: u64 = 12;

pub struct Pages {
    dir: PathBuf,
    tickets: Mutex<HashMap<String, (String, Instant)>>,
    // tickets are written here, so an open page keeps working across a restart or update of centrald
    keep: Option<PathBuf>,
}

// --- only root may decide what gets served
fn safe(p: &Path) -> bool {
    root_only(p).is_ok()
}

fn ok_id(id: &str) -> bool {
    id_ok(id, 40)
}

impl Pages {
    pub fn new(dir: PathBuf) -> Self {
        Self { dir, tickets: Mutex::new(HashMap::new()), keep: None }
    }

    // --- load the tickets that were still good when centrald stopped
    pub fn keep(mut self, f: PathBuf) -> Self {
        let max = TICKET_HOURS * 3600 * 1000;
        let now = now_ms();
        if let Ok(v) = std::fs::read_to_string(&f).map(|t| serde_json::from_str::<HashMap<String, (String, u64)>>(&t).unwrap_or_default()) {
            let mut g = self.tickets.lock().unwrap();
            for (t, (id, at)) in v {
                let age = now.saturating_sub(at);
                if age < max {
                    if let Some(i) = Instant::now().checked_sub(Duration::from_millis(age)) {
                        g.insert(t, (id, i));
                    }
                }
            }
        }
        self.keep = Some(f);
        self
    }

    fn save(&self, g: &HashMap<String, (String, Instant)>) {
        let Some(f) = &self.keep else { return };
        let now = now_ms();
        let out: HashMap<&String, (&String, u64)> = g.iter().map(|(t, (id, at))| (t, (id, now.saturating_sub(at.elapsed().as_millis() as u64)))).collect();
        if let Err(e) = crate::put_private(f, serde_json::to_string(&out).unwrap_or_default().as_bytes()) {
            eprintln!("page tickets: {e}");
        }
    }

    // --- (name, folder with the files, page.json) of one page
    fn read(&self, id: &str) -> Option<(String, PathBuf, Value)> {
        if !ok_id(id) {
            return None;
        }
        let d = self.dir.join(id);
        let f = d.join("page.json");
        if !safe(&self.dir) || !safe(&d) || !safe(&f) {
            return None;
        }
        let v: Value = serde_json::from_str(&std::fs::read_to_string(f).ok()?).ok()?;
        let root = PathBuf::from(v["dir"].as_str()?);
        if !root.is_absolute() || !root.is_dir() {
            return None;
        }
        Some((v["name"].as_str().unwrap_or(id).chars().take(40).collect(), root, v))
    }

    pub fn list(&self) -> Value {
        let mut out = vec![];
        if let Ok(rd) = std::fs::read_dir(&self.dir) {
            for e in rd.flatten() {
                let id = e.file_name().to_string_lossy().to_string();
                if let Some((name, _, v)) = self.read(&id) {
                    let icon: String = v["icon"].as_str().unwrap_or("").chars().take(20).collect();
                    out.push(json!({"id": id, "name": name, "icon": icon}));
                }
            }
        }
        out.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
        json!(out)
    }

    // --- new ticket for a page, old ones run out on their own
    pub fn open(&self, id: &str) -> Option<String> {
        self.read(id)?;
        let t = format!("{}{}", uuid::Uuid::new_v4().simple(), uuid::Uuid::new_v4().simple());
        let mut g = self.tickets.lock().unwrap();
        g.retain(|_, (_, at)| at.elapsed() < Duration::from_secs(TICKET_HOURS * 3600));
        g.insert(t.clone(), (id.to_string(), Instant::now()));
        self.save(&g);
        Some(format!("/pages/{id}/{t}/index.html"))
    }

    // --- ticket exists, belongs to this page and is younger than 12 h
    fn ticket_ok(&self, id: &str, ticket: &str) -> bool {
        let g = self.tickets.lock().unwrap();
        g.get(ticket).is_some_and(|(pid, at)| pid == id && at.elapsed() < Duration::from_secs(TICKET_HOURS * 3600))
    }

    // --- good ticket and page.json switched `key` on
    fn flag(&self, id: &str, ticket: &str, key: &str) -> bool {
        self.ticket_ok(id, ticket) && self.read(id).is_some_and(|(_, _, v)| v[key] == true)
    }

    // --- the page may read the live picture of central (page.json "feed": true), and the ticket is good
    pub fn feed_ok(&self, id: &str, ticket: &str) -> bool {
        self.flag(id, ticket, "feed")
    }

    // --- the page may keep a little state of its own at central (page.json "store": true), shared by every
    // device that opens it: so it looks the same after a reload or on another screen
    pub fn store_ok(&self, id: &str, ticket: &str) -> bool {
        self.flag(id, ticket, "store")
    }

    // --- file behind /pages/<id>/<ticket>/<rest>: ticket must belong to this page, path stays inside dir
    pub fn file(&self, id: &str, ticket: &str, rest: &str) -> Option<PathBuf> {
        if !self.ticket_ok(id, ticket) {
            return None;
        }
        let (_, root, _) = self.read(id)?;
        let rel = Path::new(rest);
        if rel.components().any(|c| !matches!(c, Component::Normal(_))) {
            return None;
        }
        let p = root.join(rel);
        let real = p.canonicalize().ok()?;
        (real.starts_with(root.canonicalize().ok()?) && real.is_file()).then_some(real)
    }
}

pub fn mime(p: &Path) -> &'static str {
    match p.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase().as_str() {
        "html" => "text/html; charset=utf-8",
        "js" => "text/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "json" => "application/json",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "svg" => "image/svg+xml",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "wasm" => "application/wasm",
        "mp3" => "audio/mpeg",
        "ogg" => "audio/ogg",
        _ => "application/octet-stream",
    }
}

// --- api: the pages there are, a fresh ticket for one
pub(crate) async fn pages_list(State(app): State<Arc<App>>, _d: Dev) -> Res {
    Ok(Json(app.pages.list()))
}

pub(crate) async fn pages_open(State(app): State<Arc<App>>, _d: Dev, axum::extract::Path(id): axum::extract::Path<String>) -> Res {
    let path = app.pages.open(&id).ok_or((StatusCode::NOT_FOUND, "no such page".to_string()))?;
    Ok(Json(json!({"path": path})))
}

// --- no device auth here: the ticket in the path is the key. the page runs in a sandboxed frame
// (own throwaway origin), so its scripts load cross-origin -> allow-origin *, the ticket still guards it.
// csp sandbox: same throwaway origin when the url is opened on its own (new tab, phone webview), so a page
// script never sits on central's origin next to the web app's token
pub(crate) const PAGE_CSP: &str = "sandbox allow-scripts";
pub(crate) async fn pages_file(State(app): State<Arc<App>>, axum::extract::Path((id, ticket, rest)): axum::extract::Path<(String, String, String)>) -> axum::response::Response {
    use axum::http::header;
    let Some(p) = app.pages.file(&id, &ticket, &rest) else {
        return StatusCode::NOT_FOUND.into_response();
    };
    match tokio::fs::read(&p).await {
        Ok(b) => (
            [
                (header::CONTENT_TYPE, mime(&p)),
                (header::CACHE_CONTROL, "no-cache"),
                (header::ACCESS_CONTROL_ALLOW_ORIGIN, "*"),
                (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
                (header::REFERRER_POLICY, "no-referrer"),
                (header::CONTENT_SECURITY_POLICY, PAGE_CSP),
            ],
            b,
        )
            .into_response(),
        Err(_) => StatusCode::NOT_FOUND.into_response(),
    }
}

// --- ticket gone: the page sees the 404 (and reloads) only with allow-origin, from its opaque origin
pub(crate) fn gone() -> axum::response::Response {
    ([(axum::http::header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")], StatusCode::NOT_FOUND).into_response()
}

// --- live picture for a page that asked for it (page.json "feed": true), behind the same ticket as its files.
// only what can be shown without giving anything away: no commands, no file names, no text of the chat.
// a tool is reduced to its kind, an app to its id, name and up/down
pub(crate) fn tool_kind(t: &str) -> &'static str {
    match t {
        "Bash" | "BashOutput" | "KillShell" | "Monitor" => "shell",
        "Edit" | "Write" | "MultiEdit" | "NotebookEdit" => "edit",
        "Read" | "Grep" | "Glob" | "LS" => "read",
        "WebFetch" | "WebSearch" => "web",
        "Task" | "Agent" => "agent",
        _ => "think",
    }
}
pub(crate) async fn pages_state(State(app): State<Arc<App>>, axum::extract::Path((id, ticket)): axum::extract::Path<(String, String)>) -> axum::response::Response {
    use axum::http::header;
    if !app.pages.feed_ok(&id, &ticket) {
        return gone();
    }
    let now = now_ms();
    let apps: Vec<Value> = {
        let l: Vec<_> = app.apps.list.lock().unwrap().values().cloned().collect();
        l.iter().map(|a| { let v = crate::apps::view(&a.lock().unwrap(), false); json!({"id": v["id"], "name": v["name"], "state": match v["state"].as_str() { Some("down") => "down", Some("off") => "off", _ => "up" }}) }).collect()
    };
    // central itself is a rack on the ship too
    let mut apps = apps;
    apps.push(json!({"id": "claude-central", "name": "claude-central", "state": "up"}));
    let ids: Vec<String> = apps.iter().filter_map(|a| a["id"].as_str().map(|s| s.to_lowercase())).collect();
    let sessions: Vec<Value> = app
        .list()
        .iter()
        .filter(|s| !s.hidden)
        .map(|s| {
            let m = s.meta.lock().unwrap().clone();
            let tool = tool_kind(&s.tool.lock().unwrap()).to_string();
            let agents: Vec<Value> = s.agents.lock().unwrap().iter().filter(|a| a["kind"] != "shell").map(|a| json!({"id": a["id"], "status": if a["status"] == "running" { "running" } else if a["status"] == "failed" { "failed" } else { "done" }, "tool": tool_kind(a["last"].as_str().unwrap_or("").split('(').next().unwrap_or(""))})).collect();
            // which app it works on: the app named in its folder or session name, if any
            // the app whose folder the last tool reached into (a path segment, not just the word somewhere in
            // a command or a test), else the app named in the session's folder or name
            let reach = s.reach.lock().unwrap().replace("/scratch/cc/", "/claude-central/");
            let in_path = |id: &str| reach.match_indices(&format!("/{id}")).any(|(i, _)| !reach[i + id.len() + 1..].starts_with(|c: char| c.is_ascii_alphanumeric() || c == '_'));
            let own = format!("{} {}", m.cwd.rsplit('/').next().unwrap_or(""), m.name).to_lowercase();
            // the project folder the last tool reached into (first folder under the home), for racks without an app
            let home = app.home.to_string_lossy().to_lowercase();
            let project = reach.split(['"', ' ', '\'']).filter_map(|w| w.strip_prefix(&format!("{home}/"))).filter_map(|r| r.split('/').next()).find(|f| !f.is_empty() && !f.starts_with('.') && *f != "scratch" && f.len() <= 40).unwrap_or("").to_string();
            let on = if !m.fix.is_empty() { m.fix.clone() } else { ids.iter().find(|i| in_path(i)).or_else(|| ids.iter().find(|i| own.contains(i.as_str()))).cloned().unwrap_or_default() };
            json!({"id": m.id, "name": m.name.chars().take(40).collect::<String>(), "status": m.status, "tool": tool,
                "perm": !s.pending.lock().unwrap().is_empty(), "ask": !m.asks.is_empty(), "resume": m.resume.is_some(),
                "idle": if m.status == "idle" { now.saturating_sub(m.updated) / 1000 } else { 0 },
                "robot": m.unattended(), "fix": m.fix, "app": on, "project": project, "end": m.end, "created": m.created, "agents": agents})
        })
        .collect();
    let u = usage_get(&app, Duration::from_millis(50)).await;
    let pct = |k: &str| u["limits"].as_array().and_then(|l| l.iter().find(|x| x["kind"] == k)).and_then(|x| x["percent"].as_f64());
    let body = json!({"sessions": sessions, "apps": apps, "usage": {"session": pct("session"), "week": pct("weekly_all")}, "ts": now});
    ([(header::CONTENT_TYPE, "application/json"), (header::CACHE_CONTROL, "no-store"), (header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")], body.to_string()).into_response()
}

// --- a page's own little state (page.json "store": true): one json per page in data/pages, 512 kb at most
pub(crate) async fn pages_store_get(State(app): State<Arc<App>>, axum::extract::Path((id, ticket)): axum::extract::Path<(String, String)>) -> axum::response::Response {
    use axum::http::header;
    if !app.pages.store_ok(&id, &ticket) {
        return gone();
    }
    let body = std::fs::read_to_string(app.data.join("pages").join(format!("{id}.json"))).unwrap_or_else(|_| "null".into());
    ([(header::CONTENT_TYPE, "application/json"), (header::CACHE_CONTROL, "no-store"), (header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")], body).into_response()
}
pub(crate) async fn pages_store_put(State(app): State<Arc<App>>, axum::extract::Path((id, ticket)): axum::extract::Path<(String, String)>, body: axum::body::Bytes) -> axum::response::Response {
    use axum::http::header;
    if !app.pages.store_ok(&id, &ticket) {
        return gone();
    }
    if serde_json::from_slice::<Value>(&body).is_err() {
        return ([(header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")], StatusCode::BAD_REQUEST).into_response();
    }
    let dir = app.data.join("pages");
    let _ = std::fs::create_dir_all(&dir);
    let ok = put_private(&dir.join(format!("{id}.json")), &body).is_ok();
    ([(header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")], if ok { StatusCode::NO_CONTENT } else { StatusCode::INTERNAL_SERVER_ERROR }).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids() {
        assert!(ok_id("space-haven") && ok_id("a_1"));
        assert!(!ok_id("") && !ok_id("../x") && !ok_id("a/b") && !ok_id("a b"));
    }

    #[test]
    fn ticket_and_path() {
        // runs as root in ci and on the box; skip where it doesn't
        if unsafe { libc_geteuid() } != 0 {
            return;
        }
        let base = std::env::temp_dir().join(format!("cc-pages-{}", uuid::Uuid::new_v4().simple()));
        let (cfg, site) = (base.join("pages"), base.join("site"));
        std::fs::create_dir_all(cfg.join("demo")).unwrap();
        std::fs::create_dir_all(site.join("img")).unwrap();
        for d in [&cfg, &cfg.join("demo")] {
            std::fs::set_permissions(d, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        std::fs::write(site.join("index.html"), "hi").unwrap();
        std::fs::write(site.join("img/a.png"), "x").unwrap();
        std::fs::write(base.join("secret"), "no").unwrap();
        let pj = cfg.join("demo/page.json");
        std::fs::write(&pj, json!({"name": "Demo", "dir": site}).to_string()).unwrap();
        std::fs::set_permissions(&pj, std::fs::Permissions::from_mode(0o644)).unwrap();
        let p = Pages::new(cfg.clone());
        assert_eq!(p.list(), json!([{"id": "demo", "name": "Demo", "icon": ""}]));
        assert!(p.open("nope").is_none());
        let url = p.open("demo").unwrap();
        let t = url.split('/').nth(3).unwrap().to_string();
        assert!(p.file("demo", &t, "index.html").is_some());
        assert!(p.file("demo", &t, "img/a.png").is_some());
        assert!(p.file("demo", &t, "../secret").is_none());
        assert!(p.file("demo", &t, "/etc/passwd").is_none());
        assert!(p.file("demo", &t, "img").is_none());
        assert!(p.file("demo", "wrong", "index.html").is_none());
        assert!(p.file("other", &t, "index.html").is_none());
        // a symlink out of the folder is not followed
        std::os::unix::fs::symlink(base.join("secret"), site.join("link")).unwrap();
        assert!(p.file("demo", &t, "link").is_none());
        // page.json writable by others -> page is gone
        std::fs::set_permissions(&pj, std::fs::Permissions::from_mode(0o666)).unwrap();
        assert_eq!(p.list(), json!([]));
        assert!(p.file("demo", &t, "index.html").is_none());
        let _ = std::fs::remove_dir_all(base);
    }

    unsafe fn libc_geteuid() -> u32 {
        extern "C" {
            fn geteuid() -> u32;
        }
        geteuid()
    }
}
