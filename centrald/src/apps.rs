// --- connected apps: a script per app (`adapter status|action <id>`), central polls it, keeps 7 days of up/down
// contract v1 lives in app-adapter.md (installed as a skill), the code here knows nothing about any app
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::io::AsyncReadExt;

const KEEP: u64 = 7 * 86_400_000;
const OUT_MAX: u64 = 64 * 1024;
const STATUS_TIMEOUT: u64 = 25;
const ACTION_TIMEOUT: u64 = 600;

// --- process groups of adapters running right now, killed when the daemon goes down
static RUNNING: Mutex<Vec<i32>> = Mutex::new(Vec::new());
static CLOSING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn kill_all(sig: i32) {
    CLOSING.store(true, std::sync::atomic::Ordering::SeqCst);
    for pg in RUNNING.lock().unwrap().iter() {
        unsafe {
            libc::killpg(*pg, sig);
        }
    }
}

pub fn running() -> usize {
    RUNNING.lock().unwrap().len()
}

#[derive(Deserialize, Clone)]
pub struct Action {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub confirm: String,
    #[serde(default)]
    pub danger: bool,
}

#[derive(Deserialize, Clone)]
pub struct Cfg {
    pub name: String,
    #[serde(default = "minute")]
    pub interval: u64,
    #[serde(default)]
    pub actions: Vec<Action>,
    // down -> central starts a fix session on its own
    #[serde(default)]
    pub autofix: bool,
    #[serde(default)]
    pub autofix_hint: String,
    // 0 = no pause: an app can break again soon for another reason
    #[serde(default)]
    pub autofix_cooldown_min: u64,
    // --- name from hosts.json, the hosts page groups the app under that machine
    #[serde(default)]
    pub host: String,
}

fn minute() -> u64 {
    60
}


// --- what was last alerted, kept in <id>.alert.json so a restart neither repeats nor misses one
#[derive(Serialize, Deserialize, Default, Clone, PartialEq, Debug)]
pub struct Alerted {
    pub down: bool,
    // first down sample of this outage
    pub since: u64,
    #[serde(default)]
    pub fix_at: u64,
    #[serde(default)]
    pub fix_sid: String,
    // stopped on purpose (stop action or marked by hand) since then: no alert, no autofix, state "off"; the next up clears it
    #[serde(default)]
    pub planned: u64,
}

// --- an outage starts or ends, for the alert routing in main
#[derive(Debug, Clone, PartialEq)]
pub enum Outage {
    Down { id: String, name: String, note: String },
    Back { id: String, name: String, after: u64 },
    // a fix session ended, its verdict goes to the fix sessions still at work
    Fixed { sid: String, name: String, verdict: String },
}

// --- one check: 1 up, 0 down, -1 unknown (adapter broke, not the app), -2 off (down but planned)
#[derive(Clone, Copy)]
struct Sample {
    t: u64,
    s: i8,
    ms: Option<u64>,
}

#[derive(Default, Clone)]
pub struct Job {
    action: String,
    started: u64,
    done: Option<u64>,
    ok: bool,
    output: String,
}

pub struct App {
    pub id: String,
    dir: PathBuf,
    pub cfg: Cfg,
    pub last: Value,
    last_at: u64,
    err: String,
    hist: Vec<Sample>,
    // lines in <id>.jsonl, rewritten from hist once it is twice as long
    lines: usize,
    busy: bool,
    due: Instant,
    job: Option<Job>,
    pub alerted: Alerted,
    // what the last logged state looked like (up/down/unknown + notes), a new event only when it changes
    sig: String,
    // last time <id>.log.jsonl was cut back to 7 days
    ev_cut: u64,
}

pub struct Apps {
    pub root: PathBuf,
    data: PathBuf,
    pub list: Mutex<HashMap<String, Arc<Mutex<App>>>>,
    tx: tokio::sync::mpsc::UnboundedSender<Outage>,
}

// --- only root may be able to change what root runs
fn safe(p: &Path) -> Result<(), String> {
    crate::util::root_only(p)
}

// --- run the adapter: no shell, own process group (timeout kills children too), capped output
async fn exec(dir: &Path, args: &[&str], secs: u64) -> (bool, String, String) {
    let exe = dir.join("adapter");
    for p in [dir.parent().unwrap_or(dir), dir, &exe] {
        if let Err(e) = safe(p) {
            return (false, String::new(), e);
        }
    }
    let mut cmd = tokio::process::Command::new(&exe);
    cmd.args(args).current_dir(dir).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped()).kill_on_drop(true).process_group(0);
    // same lock as kill_all: nothing new starts once the daemon is going down
    let spawned = {
        let mut run = RUNNING.lock().unwrap();
        if CLOSING.load(std::sync::atomic::Ordering::SeqCst) {
            Err("central is shutting down".to_string())
        } else {
            cmd.spawn().inspect(|c| run.extend(c.id().map(|p| p as i32))).map_err(|e| format!("start: {e}"))
        }
    };
    let mut child = match spawned {
        Ok(c) => c,
        Err(e) => return (false, String::new(), e),
    };
    let pid = child.id();
    let (so, se) = (child.stdout.take().unwrap(), child.stderr.take().unwrap());
    let (mut a, mut b) = (Vec::new(), Vec::new());
    let end = tokio::time::Instant::now() + Duration::from_secs(secs);
    let st = {
        let rd = async { tokio::join!(capped(so, &mut a), capped(se, &mut b)) };
        tokio::pin!(rd);
        let mut read = false;
        // --- the adapter's exit counts, not the pipes: a restarted service may keep them open
        let st = loop {
            tokio::select! {
                _ = &mut rd, if !read => read = true,
                st = child.wait() => break Some(st),
                _ = tokio::time::sleep_until(end) => break None,
            }
        };
        if st.is_some() && !read {
            let _ = tokio::time::timeout(Duration::from_secs(2), &mut rd).await;
        }
        st
    };
    if let Some(p) = pid {
        // a timed out group is killed below, before that its pgid can't be reused
        if st.is_some() {
            RUNNING.lock().unwrap().retain(|x| *x != p as i32);
        }
    }
    match st {
        Some(st) => (st.map(|s| s.success()).unwrap_or(false), String::from_utf8_lossy(&a).into_owned(), tail(&String::from_utf8_lossy(&b))),
        // only signal the group while its leader still runs, an exited one's pgid may be reused
        None => {
            if let Some(pid) = pid {
                unsafe {
                    libc::killpg(pid as i32, libc::SIGKILL);
                }
                RUNNING.lock().unwrap().retain(|x| *x != pid as i32);
            }
            (false, String::new(), format!("timed out after {secs}s"))
        }
    }
}

// --- keep the first 64 kb, keep draining the rest so the adapter never blocks on a full pipe
async fn capped(mut r: impl tokio::io::AsyncRead + Unpin, out: &mut Vec<u8>) {
    let mut buf = [0u8; 8192];
    while let Ok(n) = r.read(&mut buf).await {
        if n == 0 {
            break;
        }
        let room = (OUT_MAX as usize).saturating_sub(out.len());
        out.extend_from_slice(&buf[..n.min(room)]);
    }
}

fn body(h: &[Sample]) -> String {
    h.iter().map(|s| format!("{}\n", json!({"t": s.t, "s": s.s, "ms": s.ms}))).collect()
}

fn tail(s: &str) -> String {
    let s = s.trim();
    let start = s.char_indices().rev().nth(600).map(|(i, _)| i).unwrap_or(0);
    s[start..].to_string()
}

impl Apps {
    pub fn new(root: PathBuf, data: &Path, tx: tokio::sync::mpsc::UnboundedSender<Outage>) -> Arc<Self> {
        let data = data.join("apps");
        let _ = std::fs::create_dir_all(&data);
        Arc::new(Apps { root, data, list: Mutex::new(HashMap::new()), tx })
    }

    fn alert_file(&self, id: &str) -> PathBuf {
        self.data.join(format!("{id}.alert.json"))
    }

    pub fn save_alerted(&self, a: &App) {
        let _ = crate::put_private(&self.alert_file(&a.id), serde_json::to_string(&a.alerted).unwrap_or_default().as_bytes());
    }

    pub fn tell(&self, o: Outage) {
        let _ = self.tx.send(o);
    }

    // --- remember the fix session of the running outage (cooldown + "up again" note)
    pub fn set_fix(&self, id: &str, at: u64, sid: &str) {
        if let Some(a) = self.get(id) {
            let mut g = a.lock().unwrap();
            g.alerted.fix_at = at;
            g.alerted.fix_sid = sid.into();
            self.save_alerted(&g);
        }
    }

    // --- pick up new/removed adapters without a restart
    fn rescan(&self) {
        let mut seen = vec![];
        if let Ok(rd) = std::fs::read_dir(&self.root) {
            for e in rd.flatten() {
                let id = e.file_name().to_string_lossy().to_string();
                if !crate::util::id_ok(&id, 64) {
                    continue;
                }
                let Some(cfg) = std::fs::read(e.path().join("app.json")).ok().and_then(|b| serde_json::from_slice::<Cfg>(&b).ok()) else { continue };
                seen.push(id.clone());
                let mut l = self.list.lock().unwrap();
                if let Some(a) = l.get(&id) {
                    a.lock().unwrap().cfg = cfg;
                    continue;
                }
                let hist = self.load(&id);
                let lines = hist.len();
                let alerted = std::fs::read(self.alert_file(&id)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
                let sig = self.load_events(&id);
                l.insert(id.clone(), Arc::new(Mutex::new(App { id, dir: e.path(), cfg, last: Value::Null, last_at: 0, err: String::new(), hist, lines, busy: false, due: Instant::now(), job: None, alerted, sig, ev_cut: crate::now_ms() })));
            }
        }
        self.list.lock().unwrap().retain(|id, _| seen.contains(id));
    }

    // --- history file: one line per check, compacted to 7 days on load
    fn load(&self, id: &str) -> Vec<Sample> {
        let p = self.data.join(format!("{id}.jsonl"));
        let cut = crate::now_ms().saturating_sub(KEEP);
        let h: Vec<Sample> = std::fs::read_to_string(&p)
            .unwrap_or_default()
            .lines()
            .filter_map(|l| serde_json::from_str::<Value>(l).ok())
            .filter_map(|v| Some(Sample { t: v["t"].as_u64()?, s: v["s"].as_i64()? as i8, ms: v["ms"].as_u64() }))
            .filter(|s| s.t >= cut)
            .collect();
        let _ = crate::put_private(&p, body(&h).as_bytes());
        h
    }

    fn record(&self, a: &mut App, s: Sample) {
        a.hist.push(s);
        let cut = crate::now_ms().saturating_sub(KEEP);
        if a.hist.first().is_some_and(|x| x.t < cut) {
            a.hist.retain(|x| x.t >= cut);
        }
        let p = self.data.join(format!("{}.jsonl", a.id));
        // --- the file only got cut on load, a daemon running for months kept every check
        if a.lines >= 2 * a.hist.len() + 100 {
            if crate::put_private(&p, body(&a.hist).as_bytes()).is_ok() {
                a.lines = a.hist.len();
            }
        } else if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&p) {
            if writeln!(f, "{}", json!({"t": s.t, "s": s.s, "ms": s.ms})).is_ok() {
                a.lines += 1;
            }
        }
    }

    fn ev_file(&self, id: &str) -> PathBuf {
        self.data.join(format!("{id}.log.jsonl"))
    }

    // --- event log cut to 7 days, the last state signature so a restart does not log the same state again
    fn load_events(&self, id: &str) -> String {
        let p = self.ev_file(id);
        let ev = read_events(&p);
        if !ev.is_empty() {
            let _ = crate::put_private(&p, ev.iter().map(|v| format!("{v}\n")).collect::<String>().as_bytes());
        }
        ev.iter().rev().find(|v| v["k"] == "state").map(sig_of).unwrap_or_default()
    }

    // --- one line in <id>.log.jsonl: state changes, alerts, actions, fix sessions
    fn event(&self, a: &mut App, mut v: Value) {
        let now = crate::now_ms();
        v["t"] = json!(now);
        let p = self.ev_file(&a.id);
        if now.saturating_sub(a.ev_cut) > 86_400_000 {
            a.ev_cut = now;
            let ev = read_events(&p);
            let _ = crate::put_private(&p, ev.iter().map(|v| format!("{v}\n")).collect::<String>().as_bytes());
        }
        match std::fs::OpenOptions::new().create(true).append(true).open(&p) {
            Ok(mut f) => {
                let _ = writeln!(f, "{v}");
            }
            Err(e) => eprintln!("app log {}: {e}", a.id),
        }
    }

    pub fn log_event(&self, id: &str, v: Value) {
        if let Some(a) = self.get(id) {
            self.event(&mut a.lock().unwrap(), v);
        }
    }

    // --- newest first, for the app and for diagnose/fix prompts
    pub fn events(&self, id: &str) -> Option<Vec<Value>> {
        self.get(id)?;
        let mut ev = read_events(&self.ev_file(id));
        ev.reverse();
        Some(ev)
    }

    // --- state + notes changed since the last check -> one event
    fn note_state(&self, a: &mut App) {
        let v = if !a.err.is_empty() {
            json!({"k": "state", "s": "unknown", "notes": [{"level": "error", "text": a.err}]})
        } else {
            let notes: Vec<Value> = a.last["notes"].as_array().into_iter().flatten().filter(|n| n["level"] != "info").map(|n| json!({"level": n["level"], "text": n["text"]})).collect();
            json!({"k": "state", "s": state(a), "notes": notes})
        };
        let sig = sig_of(&v);
        if sig != a.sig {
            a.sig = sig;
            self.event(a, v);
        }
    }

    pub async fn status(self: &Arc<Self>, a: Arc<Mutex<App>>) {
        let dir = {
            let mut g = a.lock().unwrap();
            if g.busy {
                return;
            }
            g.busy = true;
            g.due = Instant::now() + Duration::from_secs(g.cfg.interval.max(15));
            g.dir.clone()
        };
        let asked = crate::now_ms();
        let (ok, out, err) = exec(&dir, &["status"], STATUS_TIMEOUT).await;
        let v = serde_json::from_str::<Value>(out.trim()).ok().filter(|v| v.is_object());
        let mut g = a.lock().unwrap();
        g.busy = false;
        let now = crate::now_ms();
        match (ok, v) {
            (true, Some(v)) => {
                let up = v["up"] == true;
                // --- up again after a planned stop: watched again (a check that began before the mark doesn't count)
                if up && g.alerted.planned > 0 && asked > g.alerted.planned {
                    g.alerted.planned = 0;
                    self.save_alerted(&g);
                    self.event(&mut g, json!({"k": "planned", "text": "running again, planned stop over"}));
                }
                let s = Sample { t: now, s: if up { 1 } else if g.alerted.planned > 0 { -2 } else { 0 }, ms: v["ms"].as_u64() };
                g.last = v;
                g.last_at = now;
                g.err.clear();
                self.record(&mut g, s);
                let before = g.alerted.clone();
                self.note_state(&mut g);
                if let Some(o) = transition(&mut g) {
                    let text = match &o {
                        Outage::Down { note, .. } => format!("alert: down, {note}"),
                        Outage::Back { after, .. } => format!("alert: back after {}", span(*after)),
                        Outage::Fixed { .. } => String::new(),
                    };
                    self.event(&mut g, json!({"k": "alert", "text": text}));
                    let _ = self.tx.send(o);
                }
                if g.alerted != before {
                    self.save_alerted(&g);
                }
            }
            (_, v) => {
                g.err = if err.is_empty() { if v.is_none() && ok { "adapter printed no json".into() } else { "adapter failed".into() } } else { err };
                self.record(&mut g, Sample { t: now, s: -1, ms: None });
                self.note_state(&mut g);
            }
        }
    }

    // --- poll loop: due apps get a status run, each in its own task
    pub fn spawn(self: &Arc<Self>) {
        let me = self.clone();
        tokio::spawn(async move {
            loop {
                me.rescan();
                let due: Vec<_> = me.list.lock().unwrap().values().filter(|a| { let g = a.lock().unwrap(); !g.busy && g.due <= Instant::now() }).cloned().collect();
                for a in due {
                    let m = me.clone();
                    tokio::spawn(async move { m.status(a).await });
                }
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
        });
    }

    pub fn get(&self, id: &str) -> Option<Arc<Mutex<App>>> {
        self.list.lock().unwrap().get(id).cloned()
    }

    // --- what central knows about an app + the output of its "logs" action, for diagnose and autofix
    pub async fn gather(&self, id: &str) -> Result<Facts, String> {
        let a = self.get(id).ok_or("no such app")?;
        let (name, dir, state, err, status, logs) = {
            let g = a.lock().unwrap();
            (g.cfg.name.clone(), g.dir.clone(), state(&g), g.err.clone(), g.last.clone(), g.cfg.actions.iter().any(|x| x.id == "logs"))
        };
        let log = if logs {
            let (_, out, e) = exec(&dir, &["action", "logs"], 60).await;
            [out.trim(), e.trim()].iter().filter(|s| !s.is_empty()).cloned().collect::<Vec<_>>().join("\n")
        } else {
            String::new()
        };
        let history = self.events(id).unwrap_or_default().iter().take(40).map(event_line).collect();
        Ok(Facts { name, adapter: dir.join("adapter"), state, err, status, log, history })
    }

    // --- prefill for a diagnose session, starts nothing
    pub async fn diagnose(&self, id: &str) -> Result<Value, String> {
        let f = self.gather(id).await?;
        Ok(json!({"name": format!("diagnose {}", f.name).chars().take(40).collect::<String>(), "prompt": diagnose_prompt(&f)}))
    }

    // --- name, folder, host and last status, for a review session
    pub fn about(&self, id: &str) -> Option<(String, PathBuf, String, Value)> {
        let a = self.get(id)?;
        let g = a.lock().unwrap();
        Some((g.cfg.name.clone(), g.dir.clone(), g.cfg.host.clone(), g.last.clone()))
    }

    // --- ids in use, so a new app doesn't take one
    // --- host renamed: apps on it follow, in memory and in their app.json
    pub fn rename_host(&self, old: &str, new: &str) {
        for a in self.list.lock().unwrap().values() {
            let mut g = a.lock().unwrap();
            if g.cfg.host != old {
                continue;
            }
            g.cfg.host = new.to_string();
            let f = g.dir.join("app.json");
            if let Some(mut v) = std::fs::read(&f).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok()) {
                v["host"] = json!(new);
                let _ = std::fs::write(&f, serde_json::to_vec_pretty(&v).unwrap_or_default());
            }
        }
    }

    pub fn ids(&self) -> Vec<String> {
        let mut v: Vec<String> = self.list.lock().unwrap().keys().cloned().collect();
        v.sort();
        v
    }

    // --- not deleted: the folder moves to apps-removed/<id>-<date> next to the apps root, history stays
    pub fn remove(&self, id: &str) -> Result<PathBuf, String> {
        let dir = self.get(id).ok_or("no such app")?.lock().unwrap().dir.clone();
        if dir.parent() != Some(self.root.as_path()) {
            return Err("app folder is not under the apps root".into());
        }
        let keep = self.root.parent().ok_or("apps root has no parent")?.join("apps-removed");
        std::fs::create_dir_all(&keep).map_err(|e| format!("{}: {e}", keep.display()))?;
        let _ = std::fs::set_permissions(&keep, std::fs::Permissions::from_mode(0o700));
        let mut to = keep.join(format!("{id}-{}", stamp(crate::now_ms())));
        let mut n = 2;
        while to.exists() {
            to = keep.join(format!("{id}-{}-{n}", stamp(crate::now_ms())));
            n += 1;
        }
        std::fs::rename(&dir, &to).map_err(|e| format!("move to {}: {e}", to.display()))?;
        self.list.lock().unwrap().remove(id);
        Ok(to)
    }

    // --- planned stop on/off: an outage that is already alerted ends quietly (no "back" when it starts again)
    fn mark(&self, a: &mut App, on: bool, why: &str) {
        if on == (a.alerted.planned > 0) {
            return;
        }
        a.alerted.planned = if on { crate::now_ms() } else { 0 };
        if on {
            a.alerted.down = false;
        }
        self.save_alerted(a);
        self.event(a, json!({"k": "planned", "text": format!("{} ({why})", if on { "planned stop" } else { "planned stop over" })}));
    }

    pub fn set_planned(&self, id: &str, on: bool) -> Result<(), String> {
        let a = self.get(id).ok_or("no such app")?;
        let mut g = a.lock().unwrap();
        self.mark(&mut g, on, "marked by hand");
        g.due = Instant::now();
        Ok(())
    }

    // --- action from app.json only, one job per app, runs in the background
    pub fn start(self: &Arc<Self>, id: &str, action: &str) -> Result<(), String> {
        let a = self.get(id).ok_or("no such app")?;
        let dir = {
            let mut g = a.lock().unwrap();
            if !g.cfg.actions.iter().any(|x| x.id == action) {
                return Err("unknown action".into());
            }
            if g.job.as_ref().is_some_and(|j| j.done.is_none()) {
                return Err("another action is still running".into());
            }
            g.job = Some(Job { action: action.into(), started: crate::now_ms(), ..Default::default() });
            g.dir.clone()
        };
        let (me, action) = (self.clone(), action.to_string());
        tokio::spawn(async move {
            let (ok, out, err) = exec(&dir, &["action", &action], ACTION_TIMEOUT).await;
            {
                let mut g = a.lock().unwrap();
                if let Some(j) = g.job.as_mut() {
                    j.done = Some(crate::now_ms());
                    j.ok = ok;
                    j.output = [out.trim(), err.trim()].iter().filter(|s| !s.is_empty()).cloned().collect::<Vec<_>>().join("\n");
                }
                if let Some(j) = g.job.clone() {
                    let label = g.cfg.actions.iter().find(|x| x.id == j.action).map_or(j.action.clone(), |x| x.label.clone());
                    let secs = j.done.unwrap_or(j.started).saturating_sub(j.started) / 1000;
                    me.event(&mut g, json!({"k": "action", "text": label, "ok": ok, "secs": secs, "out": last_bytes(&j.output, 8000)}));
                }
                // --- stopped from here = on purpose; start/restart watches it again
                match action.as_str() {
                    "stop" if ok => me.mark(&mut g, true, "stopped from central"),
                    "start" | "restart" => me.mark(&mut g, false, "started from central"),
                    _ => {}
                }
                g.due = Instant::now();
            }
            me.status(a).await;
        });
        Ok(())
    }
}

// --- 2 real downs in a row (unknown skipped, it neither counts nor resets) = down, the first up after = back
fn transition(a: &mut App) -> Option<Outage> {
    if a.alerted.planned > 0 {
        return None;
    }
    let real: Vec<&Sample> = a.hist.iter().rev().filter(|s| s.s >= 0).collect();
    let last = real.first()?;
    if last.s == 1 {
        if !a.alerted.down {
            return None;
        }
        let after = last.t.saturating_sub(a.alerted.since);
        a.alerted.down = false;
        return Some(Outage::Back { id: a.id.clone(), name: a.cfg.name.clone(), after });
    }
    if a.alerted.down || real.get(1).is_none_or(|s| s.s != 0) {
        return None;
    }
    let first = real.iter().take_while(|s| s.s == 0).last()?;
    a.alerted = Alerted { down: true, since: first.t, ..a.alerted.clone() };
    Some(Outage::Down { id: a.id.clone(), name: a.cfg.name.clone(), note: note_text(&a.last) })
}

// --- what the adapter says is wrong: first error note, else the first warning
pub fn note_text(status: &Value) -> String {
    let n = status["notes"].as_array();
    let pick = |lv: &str| n.and_then(|n| n.iter().find(|x| x["level"] == lv)).and_then(|x| x["text"].as_str()).map(String::from);
    pick("error").or_else(|| pick("warn")).unwrap_or_else(|| "not reachable".into())
}

// --- "1h 16m", "5m", "40s"
pub fn span(ms: u64) -> String {
    let s = ms / 1000;
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m", s / 60),
        _ => format!("{}h {}m", s / 3600, s % 3600 / 60),
    }
}

// --- uptime over the known samples, buckets oldest first (null = no data / only unknown)
fn buckets(h: &[Sample], now: u64, span: u64, n: u64) -> Vec<Value> {
    let w = span / n;
    let start = now.saturating_sub(span);
    let mut b = vec![(0u32, 0u32, 0u32); n as usize];
    for s in h.iter().filter(|s| s.t >= start) {
        let i = (((s.t - start) / w).min(n - 1)) as usize;
        match s.s {
            1 => b[i].0 += 1,
            0 => b[i].1 += 1,
            _ => b[i].2 += 1,
        }
    }
    b.iter().map(|(u, d, _)| if u + d == 0 { Value::Null } else { json!(*u as f64 / (*u + *d) as f64) }).collect()
}

fn pct(h: &[Sample], since: u64) -> Value {
    let (u, d) = h.iter().filter(|s| s.t >= since).fold((0u32, 0u32), |(u, d), s| match s.s {
        1 => (u + 1, d),
        0 => (u, d + 1),
        _ => (u, d),
    });
    if u + d == 0 { Value::Null } else { json!((u as f64 * 1000.0 / (u + d) as f64).round() / 10.0) }
}

// --- response time: average per slot over 24h
fn latency(h: &[Sample], now: u64, n: u64) -> Vec<Value> {
    let span = 86_400_000;
    let w = span / n;
    let start = now - span;
    let mut b = vec![(0u64, 0u64); n as usize];
    for s in h.iter().filter(|s| s.t >= start && s.s == 1) {
        if let Some(ms) = s.ms {
            let i = (((s.t - start) / w).min(n - 1)) as usize;
            b[i].0 += ms;
            b[i].1 += 1;
        }
    }
    b.iter().map(|(sum, c)| if *c == 0 { Value::Null } else { json!(sum / c) }).collect()
}

pub fn state(a: &App) -> &'static str {
    match a.hist.last().map(|s| s.s) {
        Some(1) => "up",
        Some(0) => "down",
        Some(-2) => "off",
        _ => "unknown",
    }
}

// --- last n bytes on a char boundary
fn last_bytes(s: &str, n: usize) -> &str {
    let mut at = s.len().saturating_sub(n);
    while !s.is_char_boundary(at) {
        at += 1;
    }
    &s[at..]
}

// --- events of the last 7 days, oldest first
fn read_events(p: &Path) -> Vec<Value> {
    crate::util::read_jsonl_since(p, crate::now_ms().saturating_sub(KEEP))
}

fn sig_of(v: &Value) -> String {
    format!("{}|{}", v["s"], v["notes"])
}

// --- one event as a plain line, for prompts
pub fn event_line(v: &Value) -> String {
    let t = stamp(v["t"].as_u64().unwrap_or(0));
    let notes = || v["notes"].as_array().into_iter().flatten().map(|n| format!("{}: {}", n["level"].as_str().unwrap_or(""), n["text"].as_str().unwrap_or(""))).collect::<Vec<_>>().join("; ");
    match v["k"].as_str().unwrap_or("") {
        "state" => format!("{t} {} {}", v["s"].as_str().unwrap_or(""), notes()),
        "action" => format!("{t} action {} {} ({}s)", v["text"].as_str().unwrap_or(""), if v["ok"] == true { "ok" } else { "failed" }, v["secs"]),
        _ => format!("{t} {}", v["text"].as_str().unwrap_or("")),
    }
    .trim_end()
    .to_string()
}

pub struct Facts {
    pub name: String,
    pub adapter: PathBuf,
    pub state: &'static str,
    pub err: String,
    pub status: Value,
    pub log: String,
    // central's own event log of this app, newest first
    pub history: Vec<String>,
}

fn facts(f: &Facts) -> String {
    let mut p = format!("Adapter (how central checks it, also shows the host): {}\n\n", f.adapter.display());
    if !f.err.is_empty() {
        p += &format!("Adapter error: {}\n\n", f.err);
    }
    p += &format!("Last status:\n```json\n{}\n```\n", serde_json::to_string_pretty(&f.status).unwrap_or_default());
    if !f.history.is_empty() {
        p += &format!("\nCentral's history of this app (7 days, newest first):\n```\n{}\n```\n", f.history.join("\n"));
    }
    if !f.log.trim().is_empty() {
        p += &format!("\nRecent log:\n```\n{}\n```\n", last_bytes(f.log.trim(), 8000));
    }
    p
}

// --- first message of a diagnose session: what central knows + what the log says, read-only by wording
pub fn diagnose_prompt(f: &Facts) -> String {
    format!("The app \"{}\" is {}. Find the cause. Read-only: look at logs, configs and status, but do not restart, stop, update or edit anything. At the end propose a fix as concrete commands I can approve.\n\n{}", f.name, f.state, facts(f))
}

// --- first message of a "fix warnings" session: the app works, something on the side wants care
pub fn chore_prompt(f: &Facts, level: &str) -> String {
    let warns: Vec<String> = f.status["notes"].as_array().into_iter().flatten().filter(|n| n["level"] == level).filter_map(|n| n["text"].as_str().map(|t| format!("- {t}"))).collect();
    let what = if level == "error" { "errors" } else { "warnings" };
    format!("The app \"{}\" shows {what} in claude-central:\n{}\n\nLook at each one and fix it if it is safe and on our machines. Work autonomously, no questions. Follow CLAUDE.md (read first, backup with date before changes, prefer reload over restart, check afterwards). Don't do anything that takes something public offline, can't be undone, costs money or touches systems that aren't ours (upstream proxy, router): list those instead. After your changes run `{} status` and check they are gone. Final message: what you fixed, what is left and why.\n\n{}", f.name, warns.join("\n"), f.adapter.display(), facts(f))
}

// --- first message of an autofix session: the goal, the rules, then the same facts
pub fn fix_prompt(f: &Facts, hint: &str, others: &str) -> String {
    let url = f.status["subtitle"].as_str().filter(|s| !s.is_empty()).unwrap_or(&f.name);
    let a = f.adapter.display();
    let mut p = format!("The app \"{}\" is down: {}\n\nBring {url} back online. Work autonomously, no questions. Follow CLAUDE.md. Before any change: backup with date. After each change: run `{a} status` and check up=true. If the cause is outside our machines (e.g. an upstream proxy refusing), don't touch it: write a short diagnosis and stop. When up again or you've stopped: final message = what was wrong, what you did, current state. You are an autofix session: you are EXEMPT from the usage reserve rule in CLAUDE.md and may use the reserve.\n\n", f.name, note_text(&f.status));
    if !hint.trim().is_empty() {
        p += &format!("Note for this app: {}\n\n", hint.trim());
    }
    p + others + &facts(f)
}

// --- 20261123-1912, local time of the box
fn stamp(ms: u64) -> String {
    let tm = crate::util::local_tm(ms);
    format!("{:04}{:02}{:02}-{:02}{:02}", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min)
}

const VALUES: &str = "values short and calm: no \"·\" chains, no em dashes, no filler like \"ok\", red (level error) only for a real problem, yellow (warn) for something to do soon, pct for a bar instead of \"49% used\"";

// --- first message of a review session: is the adapter still the right one for what runs there now
pub fn review_prompt(name: &str, dir: &Path, host: &str, status: &Value) -> String {
    let d = dir.display();
    format!(
        "Review the claude-central app adapter in {d}/ (app \"{name}\", {host}) against the current state of the app and its host. Work autonomously, no questions. Follow CLAUDE.md and the app-adapter skill.\n\n\
1. Read {d}/app.json and {d}/adapter, run `{d}/adapter status`.\n\
2. Look read-only at what runs there now: services, containers, websites, endpoints, health routes. What is new or changed since the adapter was written?\n\
3. Judge whether its checks, metrics, actions and autofix_hint are still the smart ones: does `up` test what users reach, is anything missing, stale or useless? UI rules: {VALUES}.\n\
4. Improve it. Stay read-only on the target host except what the checks need. Back up the old folder with date first, install the new files root-owned 755 (`install -m 755 -o root`), then run `{d}/adapter status` and check it prints valid json with the right up state.\n\n\
Final message = what changed and why, short. If nothing needed a change, say so.\n\n\
Last status:\n```json\n{}\n```\n",
        serde_json::to_string_pretty(status).unwrap_or_default()
    )
}

// --- first message of a new-app session for a host without one
pub fn create_prompt(root: &Path, host: &str, addr: &str, taken: &[String]) -> String {
    let r = root.display();
    let taken = if taken.is_empty() { "none".to_string() } else { taken.join(", ") };
    format!(
        "Write a claude-central app connector for host {host} ({addr}) following the app-adapter skill. Work autonomously, no questions. Follow CLAUDE.md.\n\n\
1. Explore read-only what runs there (`ssh {host}`): websites, services, containers. Pick what matters to the owner.\n\
2. Anything public is checked through its public URL (proxy, DNS, TLS included), not only on the box.\n\
3. Turn autofix on with a sensible autofix_hint (where it runs, how to restart it, what not to touch).\n\
4. UI rules: {VALUES}.\n\
5. Pick a short id (letters, digits, -, _), taken: {taken}. Install under {r}/<id>/ root-owned 755 with \"host\": \"{host}\" in app.json, run `{r}/<id>/adapter status` and check it prints valid json.\n\n\
Final message = what the app shows and which actions it has, short.\n"
    )
}

pub fn view(a: &App, full: bool) -> Value {
    let now = crate::now_ms();
    let state = state(a);
    let mut v = json!({"id": a.id, "name": a.cfg.name, "state": state, "host": (!a.cfg.host.is_empty()).then_some(&a.cfg.host), "version": a.last["version"], "subtitle": a.last["subtitle"],
        "checked": a.last_at, "error": a.err, "up24": pct(&a.hist, now - 86_400_000), "bars": buckets(&a.hist, now, 86_400_000, 48),
        "warns": a.last["notes"].as_array().map_or(0, |n| n.iter().filter(|x| x["level"] == "warn").count()),
        "errs": a.last["notes"].as_array().map_or(0, |n| n.iter().filter(|x| x["level"] == "error").count()),
        "note": a.last["notes"].as_array().and_then(|n| n.iter().find(|x| x["level"] == "error").or_else(|| n.iter().find(|x| x["level"] == "warn"))).cloned(),
        "planned": (a.alerted.planned > 0).then_some(a.alerted.planned)});
    // --- off on purpose: the adapter's "stopped" error is just how it is now
    if state == "off" {
        v["errs"] = json!(0);
        if v["note"].is_object() {
            v["note"]["level"] = json!("info");
        }
    }
    if full {
        v["status"] = a.last.clone();
        v["up7"] = pct(&a.hist, now - KEEP);
        v["bars7"] = json!(buckets(&a.hist, now, KEEP, 28));
        v["ms"] = json!(latency(&a.hist, now, 96));
        v["actions"] = json!(a.cfg.actions.iter().map(|x| json!({"id": x.id, "label": x.label, "confirm": x.confirm, "danger": x.danger})).collect::<Vec<_>>());
        v["job"] = a.job.as_ref().map(|j| json!({"action": j.action, "started": j.started, "done": j.done, "ok": j.ok, "output": j.output})).unwrap_or(Value::Null);
    }
    v
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diagnose_text() {
        let f = |state, status: Value, log: String| Facts { name: if state == "up" { "a".into() } else { "file-reptile".into() }, adapter: "/etc/claude-central/apps/fr/adapter".into(), state, err: String::new(), status, log, history: vec![] };
        let p = diagnose_prompt(&f("down", json!({"up": false}), format!("{}ende", "x".repeat(9000))));
        assert!(p.starts_with("The app \"file-reptile\" is down."));
        assert!(p.contains("/etc/claude-central/apps/fr/adapter"));
        assert!(p.contains("\"up\": false"));
        assert!(p.contains("ende\n```"));
        assert!(p.len() < 9000);
        assert!(!diagnose_prompt(&f("up", Value::Null, " ".into())).contains("Recent log"));
        let fx = fix_prompt(&f("down", json!({"up": false, "subtitle": "files.example.com", "notes": [{"level": "error", "text": "502 from proxy"}]}), "log".into()), "service fr on the file server", "Other outages right now:\n- shop is down too\n\n");
        assert!(fx.starts_with("The app \"file-reptile\" is down: 502 from proxy\n\nBring files.example.com back online."), "{fx}");
        assert!(fx.contains("run `/etc/claude-central/apps/fr/adapter status`"));
        assert!(fx.contains("Note for this app: service fr on the file server") && fx.contains("Recent log"));
        assert!(fx.contains("Note for this app: service fr on the file server\n\nOther outages right now:\n- shop is down too"));
    }

    fn test_app(d: &Path) -> App {
        let cfg = Cfg { name: "x".into(), interval: 60, actions: vec![], autofix: false, autofix_hint: String::new(), autofix_cooldown_min: 0, host: String::new() };
        App { id: "x".into(), dir: d.to_path_buf(), cfg, last: Value::Null, last_at: 0, err: String::new(), hist: vec![], lines: 0, busy: false, due: Instant::now(), job: None, alerted: Alerted::default(), sig: String::new(), ev_cut: 0 }
    }

    #[test]
    fn planned_stop_stays_quiet() {
        let d = std::env::temp_dir().join(format!("cc-apps-{}", uuid::Uuid::new_v4().simple()));
        let apps = Apps::new(d.join("root"), &d, tokio::sync::mpsc::unbounded_channel().0);
        let mut a = test_app(&d);
        let push = |a: &mut App, t: u64, s: i8| a.hist.push(Sample { t, s, ms: None });
        // already alerted, then marked: ends quietly, no new down from the old samples, no "back" later
        push(&mut a, 1, 0);
        push(&mut a, 2, 0);
        assert!(matches!(transition(&mut a), Some(Outage::Down { .. })));
        apps.mark(&mut a, true, "test");
        assert!(!a.alerted.down && a.alerted.planned > 0);
        push(&mut a, 3, -2);
        assert_eq!(state(&a), "off");
        assert_eq!(transition(&mut a), None);
        push(&mut a, 4, -2);
        assert_eq!(transition(&mut a), None);
        let v = view(&a, false);
        assert_eq!(v["state"], "off");
        assert_eq!(v["errs"], 0);
        // started again: planned cleared, the up is no "back"
        apps.mark(&mut a, false, "test");
        push(&mut a, 5, 1);
        assert_eq!(transition(&mut a), None);
        // a real outage after that alerts as usual
        push(&mut a, 6, 0);
        push(&mut a, 7, 0);
        assert!(matches!(transition(&mut a), Some(Outage::Down { .. })));
        // the flag survives a restart, old alert files without it still load
        apps.mark(&mut a, true, "test");
        let back: Alerted = serde_json::from_slice(&std::fs::read(apps.alert_file("x")).unwrap()).unwrap();
        assert!(back.planned > 0);
        let old: Alerted = serde_json::from_str(r#"{"down":true,"since":5}"#).unwrap();
        assert_eq!(old.planned, 0);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn outage_transitions() {
        let mut a = test_app(Path::new("/nonexistent"));
        a.last = json!({"up": false, "notes": [{"level": "warn", "text": "w"}, {"level": "error", "text": "proxy refuses"}]});
        let step = |a: &mut App, t: u64, s: i8| {
            a.hist.push(Sample { t, s, ms: None });
            transition(a)
        };
        assert_eq!(step(&mut a, 1, 1), None);
        assert_eq!(step(&mut a, 2, 0), None);
        // unknown in between neither counts nor resets
        assert_eq!(step(&mut a, 3, -1), None);
        assert_eq!(step(&mut a, 4, 0), Some(Outage::Down { id: "x".into(), name: "x".into(), note: "proxy refuses".into() }));
        assert_eq!(a.alerted.since, 2);
        assert_eq!(step(&mut a, 5, 0), None);
        assert_eq!(step(&mut a, 6, -1), None);
        assert_eq!(step(&mut a, 4_562_002, 1), Some(Outage::Back { id: "x".into(), name: "x".into(), after: 4_562_000 }));
        assert_eq!(step(&mut a, 4_562_003, 1), None);
        // one down then up: nothing
        assert_eq!(step(&mut a, 4_562_004, 0), None);
        assert_eq!(step(&mut a, 4_562_005, 1), None);
        assert_eq!(span(4_562_000), "1h 16m");
        assert_eq!(span(300_000), "5m");
        assert_eq!(span(40_000), "40s");
        assert_eq!(note_text(&json!({})), "not reachable");
    }

    #[test]
    fn history_file_stays_bounded() {
        let d = std::env::temp_dir().join(format!("cc-apps-{}", uuid::Uuid::new_v4().simple()));
        let apps = Apps::new(d.join("root"), &d, tokio::sync::mpsc::unbounded_channel().0);
        let mut a = test_app(&d);
        let old = crate::now_ms() - KEEP - 1000;
        for i in 0..1000 {
            apps.record(&mut a, Sample { t: old + i, s: 1, ms: None });
        }
        let n = std::fs::read_to_string(d.join("apps/x.jsonl")).unwrap().lines().count();
        assert!(n <= 2 * a.hist.len() + 100, "{n} lines");
        assert_eq!(n, a.lines);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn remove_keeps_folder_and_history() {
        let d = std::env::temp_dir().join(format!("cc-apps-{}", uuid::Uuid::new_v4().simple()));
        let apps = Apps::new(d.join("apps"), &d.join("data"), tokio::sync::mpsc::unbounded_channel().0);
        std::fs::create_dir_all(d.join("apps/x")).unwrap();
        std::fs::write(d.join("apps/x/app.json"), "{}").unwrap();
        std::fs::write(d.join("data/apps/x.jsonl"), "{}\n").unwrap();
        let mut a = test_app(&d.join("apps/x"));
        a.dir = d.join("apps/x");
        apps.list.lock().unwrap().insert("x".into(), Arc::new(Mutex::new(a)));
        assert_eq!(apps.remove("nope"), Err("no such app".into()));
        let to = apps.remove("x").unwrap();
        assert!(to.starts_with(d.join("apps-removed")) && to.file_name().unwrap().to_string_lossy().starts_with("x-2"), "{}", to.display());
        assert!(to.join("app.json").exists() && !d.join("apps/x").exists());
        assert!(apps.get("x").is_none() && d.join("data/apps/x.jsonl").exists());
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn job_prompts() {
        let r = review_prompt("shop", Path::new("/etc/claude-central/apps/ff"), "host ff (root@192.168.1.20)", &json!({"up": true}));
        assert!(r.starts_with("Review the claude-central app adapter in /etc/claude-central/apps/ff/ (app \"shop\", host ff (root@192.168.1.20))"), "{r}");
        assert!(r.contains("`/etc/claude-central/apps/ff/adapter status`") && r.contains("\"up\": true") && r.contains("no \"·\" chains"));
        let c = create_prompt(Path::new("/etc/claude-central/apps"), "n8n", "root@192.168.1.20", &["fr".into(), "ff".into()]);
        assert!(c.starts_with("Write a claude-central app connector for host n8n (root@192.168.1.20)"), "{c}");
        assert!(c.contains("taken: fr, ff") && c.contains("\"host\": \"n8n\"") && c.contains("/etc/claude-central/apps/<id>/"));
    }
}
