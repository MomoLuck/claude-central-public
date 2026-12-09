mod accounts;
mod alerts;
mod apps;
mod apps_api;
mod approvals;
mod ckpt;
mod devices;
mod frcheck;
mod hosts;
mod imgs;
mod local;
mod log;
mod map;
mod net;
mod outage;
mod pace;
mod pages;
mod peek;
mod quiet;
mod reach;
mod resume;
mod session;
mod session_api;
mod ssh;
mod tokens;
mod update;
mod usage;
mod util;

use axum::{
    extract::{
        FromRequestParts, State,
    },
    http::{request::Parts, StatusCode},
    routing::{delete, get, post},
    Json, Router,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use session::{Meta, Session};
use ssh::Host;
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex, RwLock},
    time::{Duration, Instant},
};
use tokio::sync::broadcast;

type Res = Result<Json<Value>, (StatusCode, String)>;

pub use util::{now_ms, put_private};

fn bad(s: &str) -> (StatusCode, String) {
    (StatusCode::BAD_REQUEST, s.to_string())
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Device {
    id: String,
    name: String,
    role: String,
    #[serde(default)]
    kind: String,
    token: String,
    created: u64,
    // guest account (accounts.rs), role "guest"
    #[serde(default, skip_serializing_if = "String::is_empty")]
    account: String,
    // ms, 0 = never
    #[serde(default, skip_serializing_if = "is_zero")]
    exp: u64,
}

fn is_zero(n: &u64) -> bool {
    *n == 0
}

pub struct App {
    pub data: PathBuf,
    pub home: PathBuf,
    pub claude: String,
    pub tx: broadcast::Sender<String>,
    sessions: RwLock<HashMap<String, Arc<Session>>>,
    devices: Mutex<Vec<Device>>,
    disk: Mutex<()>,
    // last usage and token sums, refreshed in the background (usage.rs)
    usage: usage::Cached,
    tokens: Arc<tokens::Tokens>,
    tokens_last: usage::Cached,
    helper: Arc<Session>,
    pair_fails: Mutex<u32>,
    login_guard: Mutex<accounts::Guard>,
    argon: tokio::sync::Semaphore,
    // account -> times of its requests to the owner (accounts::guest_request)
    guest_reqs: Mutex<HashMap<String, Vec<u64>>>,
    // guest instance: (ms, the owner's limits) from the owner's central
    owner_usage: Mutex<(u64, Value)>,
    apps: Arc<apps::Apps>,
    reach: Arc<reach::Reach>,
    map: Arc<map::Map>,
    pages: pages::Pages,
    web: PathBuf,
    update_last: Mutex<String>,
    // one update at a time: button + 30 min loop would both write web.new and the binary
    updating: tokio::sync::Mutex<()>,
    // sha256 of tls.crt, clients pin it
    fp: String,
    // slash commands per cwd, from claude's initialize response
    pub cmds: Mutex<HashMap<String, Value>>,
    pub cmds_new: tokio::sync::Notify,
    // how claude processes on this box reach the api (async questions)
    pub self_url: String,
    // device id -> (kind, last ping = tab open, last input)
    seen: Mutex<HashMap<String, (String, u64, u64)>>,
    // device id -> phone | laptop | pc, from its last presence ping
    forms: Mutex<HashMap<String, String>>,
    // session -> (device id, ms) that opened or touched it last
    touch: Mutex<HashMap<String, (String, u64)>>,
    // outbox per device, acks, pc catch-up (alerts.rs)
    pub alerts: alerts::Alerts,
}

pub use alerts::{alert, alert_open};
pub use session_api::add_session;
pub use usage::usage_get;

impl App {
    // --- broken file: moved aside instead of being overwritten with an empty list on the next save
    pub fn read<T: serde::de::DeserializeOwned>(&self, f: &str) -> Option<T> {
        let p = self.data.join(f);
        let b = std::fs::read(&p).ok()?;
        match serde_json::from_slice(&b) {
            Ok(v) => Some(v),
            Err(e) => {
                let aside = self.data.join(format!("{f}.broken-{}", now_ms()));
                eprintln!("{f} unreadable ({e}), moved to {}", aside.display());
                let _ = std::fs::rename(&p, aside);
                None
            }
        }
    }

    // --- one writer at a time, the snapshot is taken inside -> an older state can't land last
    fn save<T: Serialize>(&self, f: &str, make: impl FnOnce() -> T) {
        let _g = self.disk.lock().unwrap();
        let body = serde_json::to_vec_pretty(&make()).unwrap_or_default();
        if let Err(e) = put_private(&self.data.join(f), &body) {
            eprintln!("write {f}: {e}");
        }
    }

    // --- read, change, write under the same lock
    fn edit<T: serde::de::DeserializeOwned + Serialize + Default>(&self, f: &str, change: impl FnOnce(&mut T)) -> T {
        let _g = self.disk.lock().unwrap();
        let mut v: T = self.read(f).unwrap_or_default();
        change(&mut v);
        if let Err(e) = put_private(&self.data.join(f), &serde_json::to_vec_pretty(&v).unwrap_or_default()) {
            eprintln!("write {f}: {e}");
        }
        v
    }

    pub fn save_sessions(&self) {
        self.save("sessions.json", || {
            let mut v: Vec<Meta> = self.sessions.read().unwrap().values().map(|s| s.meta.lock().unwrap().clone()).collect();
            v.sort_by_key(|m| m.created);
            v
        });
    }

    fn save_devices(&self) {
        self.save("devices.json", || self.devices.lock().unwrap().clone());
    }

    fn get(&self, id: &str) -> Result<Arc<Session>, (StatusCode, String)> {
        self.sessions.read().unwrap().get(id).cloned().ok_or((StatusCode::NOT_FOUND, "no such session".into()))
    }

    fn list(&self) -> Vec<Arc<Session>> {
        self.sessions.read().unwrap().values().cloned().collect()
    }
}

fn bearer(h: &axum::http::HeaderMap) -> Option<&str> {
    h.get("authorization").and_then(|v| v.to_str().ok()).and_then(|v| v.strip_prefix("Bearer "))
}

// --- auth: bearer header; ?token= only on the websocket, a browser can't set headers there.
// anywhere else a token in the url would end up in logs and history
pub struct Dev(Device);

impl Dev {
    fn phone(&self) -> Result<(), (StatusCode, String)> {
        if self.0.role == "phone" {
            Ok(())
        } else {
            Err((StatusCode::FORBIDDEN, "only a paired phone can do this".into()))
        }
    }

    // --- acceptEdits and auto skip the phone's ok, so only a phone may pick them
    fn may_mode(&self, mode: &str) -> bool {
        self.0.role == "phone" || self.guest() || matches!(mode, "default" | "plan")
    }

    fn guest(&self) -> bool {
        self.0.role == "guest"
    }
}

// --- what a guest token may call; anything not listed here (and every new route) is owner only.
// session routes only for sessions of that account
fn guest_may(app: &App, method: &axum::http::Method, path: &str, account: &str) -> bool {
    use axum::http::Method as M;
    let seg: Vec<&str> = path.trim_start_matches('/').split('/').collect();
    let own = |sid: &str| app.sessions.read().unwrap().get(sid).is_some_and(|s| s.meta.lock().unwrap().owner == account);
    match (method, seg.as_slice()) {
        (&M::GET, ["api", "status" | "usage" | "ws" | "dirs" | "devices"]) => true,
        (&M::POST, ["api", "presence" | "images"]) => true,
        (&M::GET, ["api", "images", _]) => true,
        (&M::GET | &M::POST, ["api", "guest-hosts"]) => true,
        (&M::DELETE, ["api", "guest-hosts", _]) => true,
        (&M::GET, ["api", "guest-app"]) => true,
        (&M::GET, ["api", "guest-app", "apk"]) => true,
        (&M::GET | &M::POST, ["api", "sessions"]) => true,
        (&M::DELETE, ["api", "devices", _]) => true,
        (&M::DELETE | &M::PATCH, ["api", "sessions", sid]) => own(sid),
        (&M::GET, ["api", "sessions", sid, "events" | "commands" | "file" | "diff"]) => own(sid),
        (&M::GET, ["api", "sessions", sid, "file", "raw"]) => own(sid),
        (&M::POST, ["api", "sessions", sid, "message" | "interrupt" | "send_now" | "unqueue" | "hold" | "unhold" | "answer" | "undo"]) => own(sid),
        (&M::POST, ["api", "sessions", sid, "asks", _]) => own(sid),
        _ => false,
    }
}

// --- model name from a client: what claude and ollama names look like, never something that reads as a flag
fn model_ok(m: &str) -> bool {
    m.is_empty() || (m.len() <= 64 && !m.starts_with('-') && m.chars().all(|c| c.is_ascii_alphanumeric() || "._:[]-".contains(c)))
}

fn same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0u8, |x, (p, q)| x | (p ^ q)) == 0
}

impl FromRequestParts<Arc<App>> for Dev {
    type Rejection = (StatusCode, String);
    async fn from_request_parts(parts: &mut Parts, app: &Arc<App>) -> Result<Self, Self::Rejection> {
        let hdr = bearer(&parts.headers);
        let qry = parts.uri.query().filter(|_| parts.uri.path() == "/api/ws").and_then(|q| q.split('&').find_map(|kv| kv.strip_prefix("token=")));
        let tok = hdr.or(qry).unwrap_or("");
        let d = app.devices.lock().unwrap().iter().find(|d| same(&d.token, tok)).cloned();
        let d = d.filter(|d| d.exp == 0 || d.exp > now_ms()).ok_or((StatusCode::UNAUTHORIZED, "not paired".to_string()))?;
        // --- deleted account (guest instance: the owner removed it from ETC) = token dead at once
        if d.role == "guest" && (d.account.is_empty() || !guest_may(app, &parts.method, parts.uri.path(), &d.account) || !accounts::book(app).accounts.iter().any(|a| a.name == d.account)) {
            return Err((StatusCode::FORBIDDEN, "not for guest accounts".into()));
        }
        Ok(Dev(d))
    }
}

impl App {
    fn drop_device(&self, id: &str) {
        self.devices.lock().unwrap().retain(|x| x.id != id);
        self.save_devices();
        let _ = self.tx.send(json!({"k": "revoke", "dev": id}).to_string());
    }

    fn add_guest(&self, name: &str, kind: &str, account: &str, exp: u64) -> Device {
        let mut d = self.add_device(name, "guest", kind);
        d.account = account.into();
        d.exp = exp;
        if let Some(x) = self.devices.lock().unwrap().iter_mut().find(|x| x.id == d.id) {
            *x = d.clone();
        }
        self.save_devices();
        d
    }

    fn add_device(&self, name: &str, role: &str, kind: &str) -> Device {
        let d = Device {
            id: uuid::Uuid::new_v4().simple().to_string()[..8].into(),
            name: if name.is_empty() { role.to_string() } else { name.chars().take(40).collect() },
            role: role.into(),
            kind: if matches!(kind, "phone" | "pc") { kind.into() } else { String::new() },
            token: format!("{}{}", uuid::Uuid::new_v4().simple(), uuid::Uuid::new_v4().simple()),
            created: now_ms(),
            account: String::new(),
            exp: 0,
        };
        self.devices.lock().unwrap().push(d.clone());
        self.save_devices();
        d
    }
}

// --- status
async fn status(State(app): State<Arc<App>>, d: Dev) -> Res {
    if d.guest() {
        let u = if accounts::shared() { accounts::owner_usage(&app).await } else { usage_get(&app, Duration::from_millis(1500)).await };
        return Ok(Json(json!({"version": env!("CARGO_PKG_VERSION"), "host": "", "home": accounts::home(&d.0.account), "role": "guest", "name": d.0.name, "account": d.0.account,
            "logged_in": !u["limits"].is_null() || u["plan"].is_string(), "fingerprint": app.fp})));
    }
    let host = std::fs::read_to_string("/etc/hostname").unwrap_or_default().trim().to_string();
    let u = usage_get(&app, Duration::from_millis(1500)).await;
    Ok(Json(json!({"version": env!("CARGO_PKG_VERSION"), "host": host, "home": app.home, "role": d.0.role, "name": d.0.name,
        "logged_in": !u["limits"].is_null() || u["plan"].is_string(), "plan": u["plan"], "fingerprint": app.fp})))
}

// --- stop idle claude processes, they come back with --resume
async fn reaper(app: Arc<App>) {
    let idle = Duration::from_secs(std::env::var("CENTRAL_IDLE_SECS").ok().and_then(|s| s.parse().ok()).unwrap_or(1800));
    // a running turn without a single line from claude for this long counts as hung (long tools stay under 10 min)
    let hang = Duration::from_secs(std::env::var("CENTRAL_HANG_SECS").ok().and_then(|s| s.parse().ok()).unwrap_or(3600));
    loop {
        tokio::time::sleep(Duration::from_secs(60)).await;
        for s in app.list().into_iter().chain([app.helper.clone()]) {
            let quiet = s.meta.lock().unwrap().status == "idle" && s.active.lock().unwrap().elapsed() > idle;
            if quiet && s.alive() && !s.has_tasks() {
                s.stop();
            }
            s.watch(hang);
        }
    }
}

// --- SIGTERM/SIGINT or after an update: claude processes and adapters go first, then the daemon.
// outside systemd they were left running, with systemd they got killed hard at the same time
async fn shutdown(app: &Arc<App>) -> ! {
    let all: Vec<Arc<Session>> = app.list().into_iter().chain([app.helper.clone()]).collect();
    app.save_sessions();
    for s in &all {
        s.terminate();
    }
    apps::kill_all(libc::SIGTERM);
    let end = Instant::now() + Duration::from_secs(5);
    while Instant::now() < end && (all.iter().any(|s| s.alive()) || apps::running() > 0) {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    for s in all.iter().filter(|s| s.alive()) {
        s.stop();
    }
    apps::kill_all(libc::SIGKILL);
    let end = Instant::now() + Duration::from_secs(2);
    while Instant::now() < end && all.iter().any(|s| s.alive()) {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    std::process::exit(0)
}

async fn signals(app: Arc<App>) {
    use tokio::signal::unix::{signal, SignalKind};
    let (Ok(mut term), Ok(mut int)) = (signal(SignalKind::terminate()), signal(SignalKind::interrupt())) else { return };
    tokio::select! {
        _ = term.recv() => {}
        _ = int.recv() => {}
    }
    println!("shutting down");
    shutdown(&app).await;
}

// --- self-signed cert, clients pin the sha256 fingerprint
// --- nodelay: without it every new tls connection waited ~40 ms (nagle + delayed ack) before the first byte
fn tls_server(addr: std::net::SocketAddr, cfg: axum_server::tls_rustls::RustlsConfig) -> axum_server::Server<axum_server::tls_rustls::RustlsAcceptor<axum_server::accept::NoDelayAcceptor>> {
    axum_server::bind(addr).acceptor(axum_server::tls_rustls::RustlsAcceptor::new(cfg).acceptor(axum_server::accept::NoDelayAcceptor::new()))
}

fn tls_files(data: &std::path::Path) -> (PathBuf, PathBuf, String) {
    use sha2::Digest;
    let (c, k) = (data.join("tls.crt"), data.join("tls.key"));
    if !c.exists() || !k.exists() {
        let ck = rcgen::generate_simple_self_signed(vec!["claude-central".to_string()]).expect("cert");
        put_private(&k, ck.key_pair.serialize_pem().as_bytes()).expect("write key");
        std::fs::write(&c, ck.cert.pem()).expect("write cert");
    }
    let pem = std::fs::read_to_string(&c).unwrap_or_default();
    let b64: String = pem.lines().filter(|l| !l.starts_with("-----")).collect();
    let fp = util::hex(&sha2::Sha256::digest(util::unb64(&b64).unwrap_or_default()));
    (c, k, fp)
}

fn data_dir(home: &std::path::Path) -> PathBuf {
    std::env::var("CENTRAL_DATA").map(PathBuf::from).unwrap_or_else(|_| home.join(".local/share/claude-central"))
}

// --- all api routes, own fn so a test builds them: axum panics on a bad path only at runtime
fn routes() -> Router<Arc<App>> {
    Router::new()
        .route("/api/pair", post(devices::pair))
        .route("/api/login", post(accounts::login))
        .route("/api/fr-check", post(frcheck::check))
        .route("/api/accounts", get(accounts::list).post(accounts::create))
        .route("/api/accounts/{name}", delete(accounts::remove).patch(accounts::patch))
        .route("/api/guest-request", post(accounts::guest_request))
        .route("/api/guest-usage", get(accounts::guest_usage))
        .route("/api/guest-hosts", get(accounts::ghosts_get).post(accounts::ghosts_add))
        .route("/api/guest-hosts/{name}", delete(accounts::ghosts_del))
        .route("/api/guest-app", get(accounts::guest_app))
        .route("/api/guest-app/apk", get(accounts::guest_apk))
        .route("/api/sessions/{id}/request", post(accounts::request_post))
        .route("/api/apps", get(apps_api::apps_list))
        .route("/api/apps/{id}", get(apps_api::apps_one).delete(apps_api::apps_del))
        .route("/api/apps/{id}/review", post(apps_api::apps_review))
        .route("/api/apps/{id}/run", post(apps_api::apps_run))
        .route("/api/apps/{id}/planned", post(apps_api::apps_planned))
        .route("/api/apps/{id}/refresh", post(apps_api::apps_refresh))
        .route("/api/apps/{id}/diagnose", post(apps_api::apps_diagnose))
        .route("/api/apps/{id}/log", get(apps_api::apps_log))
        .route("/api/apps/{id}/chore", post(apps_api::apps_chore))
        .route("/api/pair/code", post(devices::pair_code))
        .route("/api/status", get(status))
        .route("/api/devices", get(devices::devices))
        .route("/api/devices/{id}", delete(devices::device_del))
        .route("/api/sessions", get(session_api::sessions).post(session_api::session_new))
        .route("/api/sessions/{id}", delete(session_api::session_del).patch(session_api::session_patch))
        .route("/api/reports", get(session_api::reports).post(session_api::report_new))
        .route("/api/reports/{id}/check", post(session_api::report_check))
        .route("/api/sessions/{id}/message", post(session_api::session_msg).layer(axum::extract::DefaultBodyLimit::max(40 << 20)))
        .route("/api/sessions/{id}/interrupt", post(session_api::session_interrupt))
        .route("/api/sessions/{id}/send_now", post(session_api::session_send_now))
        .route("/api/sessions/{id}/unqueue", post(session_api::session_unqueue))
        .route("/api/sessions/{id}/hold", post(session_api::session_hold))
        .route("/api/sessions/{id}/undo", post(session_api::session_undo))
        .route("/api/sessions/{id}/diff", get(session_api::session_diff))
        .route("/api/sessions/{id}/unhold", post(session_api::session_unhold))
        .route("/api/approvals", get(approvals::pending).post(approvals::create))
        .route("/api/approvals/{id}", get(approvals::state).post(approvals::answer))
        .route("/api/sessions/{id}/asks", post(session_api::ask_post))
        .route("/api/sessions/{id}/asks/{aid}", post(session_api::ask_answer))
        .route("/api/sessions/{id}/commands", get(session_api::session_cmds))
        .route("/api/sessions/{id}/answer", post(session_api::session_answer))
        .route("/api/sessions/{id}/events", get(session_api::session_events))
        .route("/api/sessions/{id}/file", get(session_api::session_file))
        .route("/api/sessions/{id}/file/raw", get(session_api::session_file_raw))
        .route("/api/usage", get(usage::usage))
        .route("/api/hosts", get(hosts::hosts).post(hosts::host_add))
        .route("/api/hosts/{name}", delete(hosts::host_del).put(hosts::host_edit))
        .route("/api/hosts/{name}/create-app", post(apps_api::host_create_app))
        .route("/api/map", get(hosts::map_get))
        .route("/api/map/check", post(hosts::map_check))
        .route("/api/map/events", get(hosts::map_events))
        .route("/api/map/incidents", get(hosts::map_incidents))
        .route("/api/dirs", get(session_api::dirs))
        .route("/api/update", get(update::update_get).post(update::update_set))
        .route("/api/update/check", post(update::update_check))
        .route("/api/ws", get(devices::ws))
        .route("/api/presence", post(devices::presence))
        .route("/api/quiet", get(quiet::quiet_get).post(quiet::quiet_set))
        .route("/api/morning", get(quiet::morning_get))
        .route("/api/images", post(session_api::image_put).layer(axum::extract::DefaultBodyLimit::max(40 << 20)))
        .route("/api/images/{name}", get(session_api::image_get))
        .route("/api/pages", get(pages::pages_list))
        .route("/api/pages/{id}/open", post(pages::pages_open))
        .route("/pages/{id}/{ticket}/_state", get(pages::pages_state))
        .route("/pages/{id}/{ticket}/_store", get(pages::pages_store_get).put(pages::pages_store_put).post(pages::pages_store_put).layer(axum::extract::DefaultBodyLimit::max(512 << 10)))
        .route("/pages/{id}/{ticket}/{*rest}", get(pages::pages_file))
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    // --- anything but 'pair' or no args: print and quit, never start a second daemon on the real data
    match args.first().map(String::as_str) {
        None | Some("pair") => {}
        // --- file helper for guest sessions, runs inside the guest's jail (accounts::peek)
        Some("peek") => {
            accounts::peek_main(&args[1..]);
            return;
        }
        Some("--version") | Some("-V") | Some("version") => {
            println!("centrald {}", env!("CARGO_PKG_VERSION"));
            return;
        }
        Some(a) => {
            eprintln!("centrald: unknown argument {a} (only: pair [bridge], --version)");
            std::process::exit(2);
        }
    }
    let home = PathBuf::from(std::env::var("HOME").or_else(|_| std::env::var("USERPROFILE")).expect("HOME"));
    let data = data_dir(&home);
    std::fs::create_dir_all(data.join("sessions")).expect("data dir");

    if args.first().map(String::as_str) == Some("pair") {
        let role = if args.get(1).map(String::as_str) == Some("bridge") { "bridge" } else { "phone" };
        let (code, _) = devices::new_code(&data, role).expect("write pair file");
        println!("code         {code}");
        println!("fingerprint  {}", tls_files(&data).2);
        return;
    }

    let (tx, _) = broadcast::channel(2048);
    let (outage_tx, outage_rx) = tokio::sync::mpsc::unbounded_channel();
    let app = Arc::new(App {
        helper: Session::new(Meta::new("usage".into(), "usage".into(), &data, "haiku".into(), "default".into(), String::new()), vec![], 0, None, true),
        claude: std::env::var("CENTRAL_CLAUDE").unwrap_or_else(|_| "claude".into()),
        tx,
        sessions: RwLock::new(HashMap::new()),
        devices: Mutex::new(vec![]),
        disk: Mutex::new(()),
        usage: Default::default(),
        tokens: Arc::new(tokens::Tokens::default()),
        tokens_last: Default::default(),
        pair_fails: Mutex::new(0),
        login_guard: Mutex::new(Default::default()),
        argon: tokio::sync::Semaphore::new(2),
        guest_reqs: Mutex::new(HashMap::new()),
        owner_usage: Mutex::new((0, Value::Null)),
        reach: reach::Reach::new(ssh::conf(&home), data.clone()),
        map: map::Map::new(&data),
        apps: apps::Apps::new(std::env::var("CENTRAL_APPS").map(PathBuf::from).unwrap_or_else(|_| PathBuf::from("/etc/claude-central/apps")), &data, outage_tx),
        pages: pages::Pages::new(std::env::var("CENTRAL_PAGES").map(PathBuf::from).unwrap_or_else(|_| PathBuf::from("/etc/claude-central/pages"))).keep(data.join("page-tickets.json")),
        web: std::env::var("CENTRAL_WEB").map(PathBuf::from).unwrap_or_else(|_| data.join("web")),
        update_last: Mutex::new(String::new()),
        updating: tokio::sync::Mutex::new(()),
        fp: tls_files(&data).2,
        cmds: Mutex::new(HashMap::new()),
        cmds_new: tokio::sync::Notify::new(),
        self_url: {
            // --- bound to one address: that one, 0.0.0.0 / [::] or a host name: loopback
            let bind = std::env::var("CENTRAL_BIND").unwrap_or_else(|_| "127.0.0.1:7878".into());
            let addr = match bind.parse::<std::net::SocketAddr>() {
                Ok(a) if !a.ip().is_unspecified() => a.to_string(),
                _ => format!("127.0.0.1:{}", bind.rsplit(':').next().unwrap_or("7878")),
            };
            let tls = std::env::var("CENTRAL_TLS").as_deref() != Ok("0");
            format!("{}://{addr}", if tls { "https" } else { "http" })
        },
        seen: Mutex::new(HashMap::new()),
        forms: Mutex::new(HashMap::new()),
        touch: Mutex::new(HashMap::new()),
        alerts: alerts::Alerts::new(Some(data.join("alerts.json"))),
        home,
        data,
    });
    *app.devices.lock().unwrap() = app.read("devices.json").unwrap_or_default();
    session_api::restore(&app);
    // --- skills shipped with the daemon so updates bring them along
    for (name, body) in [("ask-async", include_str!("ask-async.md")), ("app-adapter", include_str!("app-adapter.md"))] {
        let skill = app.home.join(".claude/skills").join(name);
        if std::fs::read_to_string(skill.join("SKILL.md")).ok().as_deref() != Some(body) {
            let _ = std::fs::create_dir_all(&skill);
            let _ = std::fs::write(skill.join("SKILL.md"), body);
        }
    }
    app.save_sessions();
    tokio::spawn(outage::run(app.clone(), outage_rx));
    app.apps.spawn();
    // --- rewrite on start: moves old blocks out of central.conf, brings new options to existing hosts
    let hl = app.read::<Vec<Host>>("hosts.json").unwrap_or_default();
    if !hl.is_empty() || ssh::conf(&app.home).exists() {
        if let Err(e) = ssh::sync(&app.home, &app.data, &hl) {
            eprintln!("ssh config: {e}");
        }
    }
    tokio::spawn(hosts::hosts_loop(app.clone()));
    tokio::spawn(map::run(app.clone()));
    tokio::spawn(session_api::trash_loop(app.clone()));
    tokio::spawn(reaper(app.clone()));
    tokio::spawn(accounts::sweep(app.clone()));
    tokio::spawn(signals(app.clone()));
    tokio::spawn(resume::run(app.clone()));
    tokio::spawn(net::run(app.clone()));
    tokio::spawn(alerts::run(app.clone()));

    tokio::spawn(update::update_loop(app.clone()));

    let web = app.web.clone();
    let r = routes()
        .fallback_service(
            tower::ServiceBuilder::new()
                .layer(tower_http::set_header::SetResponseHeaderLayer::overriding(axum::http::header::CACHE_CONTROL, axum::http::HeaderValue::from_static("no-cache")))
                .service(tower_http::services::ServeDir::new(web)),
        )
        .with_state(app.clone());
    tokio::spawn(async {
        tokio::time::sleep(Duration::from_secs(60)).await;
        update::healthy();
    });

    let bind = std::env::var("CENTRAL_BIND").unwrap_or_else(|_| "127.0.0.1:7878".into());
    println!("centrald {} on {bind}", env!("CARGO_PKG_VERSION"));
    if std::env::var("CENTRAL_TLS").as_deref() == Ok("0") {
        let l = tokio::net::TcpListener::bind(&bind).await.expect("bind");
        axum::serve(l, r.into_make_service_with_connect_info::<std::net::SocketAddr>()).await.unwrap();
    } else {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let (c, k, _) = tls_files(&app.data);
        println!("tls fingerprint {}", app.fp);
        let cfg = axum_server::tls_rustls::RustlsConfig::from_pem_file(c, k).await.expect("tls config");
        tls_server(bind.parse().expect("bind addr"), cfg).serve(r.into_make_service_with_connect_info::<std::net::SocketAddr>()).await.unwrap();
    }
}


#[cfg(test)]
mod tests {
    // --- 0.2.60 died on start with an old style `:name` path, cargo test never built the router
    #[test]
    fn routes_build() {
        let _ = super::routes();
    }

    // --- a bridge token must not start or switch to a mode that skips the phone's ok
    #[test]
    fn bridge_modes() {
        let dev = |role: &str| super::Dev(super::Device { id: "x".into(), name: "x".into(), role: role.into(), kind: String::new(), token: "t".into(), created: 0, account: String::new(), exp: 0 });
        let (b, p) = (dev("bridge"), dev("phone"));
        assert!(b.may_mode("default") && b.may_mode("plan"));
        assert!(!b.may_mode("acceptEdits") && !b.may_mode("auto") && !b.may_mode("bypassPermissions"));
        assert!(p.may_mode("acceptEdits") && p.may_mode("auto"));
    }

    #[test]
    fn model_names() {
        for m in ["", "opus", "sonnet", "default", "claude-opus-5-5[1m]", "gemma4:12b", "qwen3.5:35b-a3b"] {
            assert!(super::model_ok(m), "{m}");
        }
        for m in ["--dangerously-skip-permissions", "-x", "op us", "a;b", &"x".repeat(65)] {
            assert!(!super::model_ok(m), "{m}");
        }
    }

    // --- the tls server is only built on start, like the router: has to come up and take a connection
    #[tokio::test]
    async fn tls_server_serves() {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let d = std::env::temp_dir().join(format!("cc-tls-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&d).unwrap();
        let (c, k, _) = super::tls_files(&d);
        let cfg = axum_server::tls_rustls::RustlsConfig::from_pem_file(c, k).await.unwrap();
        let h = axum_server::Handle::new();
        let srv = super::tls_server("127.0.0.1:0".parse().unwrap(), cfg).handle(h.clone());
        tokio::spawn(srv.serve(axum::Router::new().into_make_service()));
        let addr = h.listening().await.expect("listening");
        tokio::net::TcpStream::connect(addr).await.unwrap();
        h.shutdown();
        std::fs::remove_dir_all(d).unwrap();
    }
}
