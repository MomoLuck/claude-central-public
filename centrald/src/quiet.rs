// --- quiet hours: "done" alerts wait and come as one summary when the window ends,
// permissions and questions still come through (a night run would stall otherwise)
use crate::{now_ms, App, Dev, Res};
use axum::{extract::State, http::StatusCode, Json};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::sync::{Arc, Mutex};

#[derive(Clone, Default, Serialize, Deserialize, PartialEq, Debug)]
pub struct Quiet {
    pub on: bool,
    // minutes after midnight on the phone's clock, tz = its utc offset in minutes
    pub from: u32,
    pub to: u32,
    pub tz: i32,
    // sessions that finished inside the window: (sid, name)
    #[serde(default)]
    pub held: Vec<(String, String)>,
}

static CFG: Mutex<Option<Quiet>> = Mutex::new(None);

const FILE: &str = "quiet.json";

fn with<R>(app: &App, f: impl FnOnce(&mut Quiet) -> R) -> R {
    let mut g = CFG.lock().unwrap();
    let q = g.get_or_insert_with(|| app.read::<Quiet>(FILE).unwrap_or_default());
    let before = q.clone();
    let r = f(q);
    if *q != before {
        let _ = crate::put_private(&app.data.join(FILE), serde_json::to_string(q).unwrap_or_default().as_bytes());
    }
    r
}

pub fn inside(q: &Quiet, now: u64) -> bool {
    if !q.on || q.from == q.to {
        return false;
    }
    let m = ((now / 60_000) as i64 + q.tz as i64).rem_euclid(1440) as u32;
    if q.from < q.to { (q.from..q.to).contains(&m) } else { m >= q.from || m < q.to }
}

pub fn get(app: &App) -> Quiet {
    with(app, |q| q.clone())
}

pub fn set(app: &App, on: bool, from: u32, to: u32, tz: i32) {
    with(app, |q| {
        q.on = on;
        q.from = from % 1440;
        q.to = to % 1440;
        q.tz = tz.clamp(-14 * 60, 14 * 60);
    });
}

// --- true = held back, no alert now
pub fn hold(app: &App, sid: &str, name: &str) -> bool {
    with(app, |q| {
        if !inside(q, crate::now_ms()) {
            return false;
        }
        q.held.retain(|(s, _)| s != sid);
        q.held.push((sid.into(), name.into()));
        true
    })
}

pub fn summary(held: &[(String, String)]) -> String {
    let names: Vec<&str> = held.iter().map(|(_, n)| n.as_str()).collect();
    let n = names.len();
    format!("{} done: {}", if n == 1 { "1 session".to_string() } else { format!("{n} sessions") }, names.join(", "))
}

// --- window over (or switched off): one alert for everything that finished meanwhile
pub fn flush(app: &App) {
    let (held, card) = with(app, |q| {
        let now = crate::now_ms();
        if inside(q, now) || q.held.is_empty() { (vec![], false) } else { (std::mem::take(&mut q.held), last_start(q, now).is_some()) }
    });
    if let Some((sid, _)) = held.last() {
        // tap opens the morning card (not when quiet hours were just switched off, it would be empty), clients look again
        crate::alert_open(app, sid, if card { "/morning" } else { "" }, "done", "claude-central", &summary(&held));
        let _ = app.tx.send(serde_json::json!({"k": "morning"}).to_string());
    }
}

// how long after the window the morning card stays in the menu
const CARD_FOR: u64 = 12 * 3_600_000;

// --- start of the last quiet window, only once it is over and for 12 h after (the morning card covers that night)
pub fn last_start(q: &Quiet, now: u64) -> Option<u64> {
    if !q.on || q.from == q.to || inside(q, now) {
        return None;
    }
    let m = ((now / 60_000) as i64 + q.tz as i64).rem_euclid(1440);
    let back = (m - q.from as i64).rem_euclid(1440) as u64;
    let start = (now / 60_000 - back) * 60_000;
    let len = (q.to as i64 - q.from as i64).rem_euclid(1440) as u64 * 60_000;
    (now.saturating_sub(start + len) < CARD_FOR).then_some(start)
}

// --- what each session did since `since`; only sessions with something to show
pub fn morning(app: &App, since: u64) -> Vec<serde_json::Value> {
    let mut out = vec![];
    // --- guest sessions are not the owner's night
    for s in app.list().into_iter().filter(|s| s.meta.lock().unwrap().owner.is_empty()) {
        let (id, name, status, cwd, asks) = {
            let m = s.meta.lock().unwrap();
            let asks: Vec<String> = m.asks.iter().flat_map(|a| a["questions"].as_array().cloned().unwrap_or_default()).filter_map(|q| q["question"].as_str().map(String::from)).collect();
            (m.id.clone(), m.name.clone(), m.status.clone(), m.cwd.clone(), asks)
        };
        let perms: Vec<String> = s.pending.lock().unwrap().iter().map(|p| p["tool"].as_str().unwrap_or("?").to_string()).collect();
        // turns that ended overnight; first snapshot + last changing turn give the net diff
        let (mut turns, mut first, mut last, mut sum) = (0u64, None, None, (0u64, 0u64, 0u64));
        {
            let l = s.log.lock().unwrap();
            for e in l.range(0, l.next()).iter().filter(|e| e["ts"].as_u64().unwrap_or(0) >= since) {
                match e["t"].as_str().unwrap_or("") {
                    "done" => turns += 1,
                    "ckpt" => first = first.or(e["turn"].as_u64()),
                    "diff" => {
                        last = e["turn"].as_u64();
                        sum.0 += e["files"].as_u64().unwrap_or(0);
                        sum.1 += e["add"].as_u64().unwrap_or(0);
                        sum.2 += e["del"].as_u64().unwrap_or(0);
                    }
                    _ => {}
                }
            }
        }
        if turns == 0 && asks.is_empty() && perms.is_empty() {
            continue;
        }
        let mut v = serde_json::json!({"id": id, "name": name, "status": status, "turns": turns, "asks": asks, "perms": perms});
        if let (Some(a), Some(b)) = (first, last) {
            // only 20 snapshots are kept: a long night falls back to the sum per turn (files may count twice)
            let (f, add, del) = crate::ckpt::range_stat(&crate::ckpt::Repo { g: crate::ckpt::dir(&app.data, &id), guest: String::new() }, std::path::Path::new(&cwd), a, b).map(|(f, a, d)| (f as u64, a, d)).unwrap_or(sum);
            v["diff"] = serde_json::json!({"from": a, "to": b, "files": f, "add": add, "del": del});
        }
        let ho = std::path::Path::new(&cwd).join("HANDOFF.md");
        let fresh = std::fs::metadata(&ho).ok().and_then(|m| m.modified().ok()).and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).is_some_and(|d| d.as_millis() as u64 >= since);
        if fresh {
            v["handoff"] = serde_json::json!("HANDOFF.md");
        }
        out.push(v);
    }
    out
}

// --- quiet hours, one setting for all devices
pub(crate) async fn quiet_get(State(app): State<Arc<App>>, _d: Dev) -> Res {
    let q = get(&app);
    Ok(Json(json!({"on": q.on, "from": q.from, "to": q.to, "held": q.held.len()})))
}

// --- morning card: what happened during the last quiet window, empty while it runs or when off
pub(crate) async fn morning_get(State(app): State<Arc<App>>, _d: Dev) -> Res {
    let q = get(&app);
    let Some(since) = last_start(&q, now_ms()) else { return Ok(Json(json!({"sessions": []}))) };
    let a = app.clone();
    let list = tokio::task::spawn_blocking(move || morning(&a, since)).await.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({"since": since, "sessions": list})))
}

#[derive(Deserialize)]
pub(crate) struct QuietReq {
    on: bool,
    from: u32,
    to: u32,
    tz: i32,
}

pub(crate) async fn quiet_set(State(app): State<Arc<App>>, d: Dev, Json(r): Json<QuietReq>) -> Res {
    d.phone()?;
    set(&app, r.on, r.from, r.to, r.tz);
    flush(&app);
    quiet_get(State(app), d).await
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn window() {
        let q = |from, to, tz| Quiet { on: true, from, to, tz, held: vec![] };
        let at = |h: u64, m: u64| (h * 60 + m) * 60_000 + 20_000 * 86_400_000;
        // 23:00-07:00 utc
        assert!(inside(&q(23 * 60, 7 * 60, 0), at(2, 0)));
        assert!(inside(&q(23 * 60, 7 * 60, 0), at(23, 0)));
        assert!(!inside(&q(23 * 60, 7 * 60, 0), at(7, 0)));
        assert!(!inside(&q(23 * 60, 7 * 60, 0), at(12, 0)));
        // 01:00-07:00 vienna (utc+1) = 00:00-06:00 utc
        assert!(inside(&q(60, 7 * 60, 60), at(0, 30)));
        assert!(!inside(&q(60, 7 * 60, 60), at(6, 30)));
        assert!(!inside(&Quiet { on: false, ..q(0, 600, 0) }, at(1, 0)));
        assert!(!inside(&q(300, 300, 0), at(5, 0)));
    }

    #[test]
    fn last_window_start() {
        let q = |from, to, tz| Quiet { on: true, from, to, tz, held: vec![] };
        let day = 20_000 * 86_400_000u64;
        let at = |h: u64, m: u64| day + (h * 60 + m) * 60_000;
        // 23:00-07:00 utc, at 09:30 -> yesterday 23:00
        assert_eq!(last_start(&q(23 * 60, 7 * 60, 0), at(9, 30)), Some(day - 3_600_000));
        // 01:00-07:00 vienna (utc+1) = 00:00 utc, at 08:00 utc
        assert_eq!(last_start(&q(60, 7 * 60, 60), at(8, 0)), Some(day));
        assert_eq!(last_start(&q(23 * 60, 7 * 60, 0), at(2, 0)), None);
        // 12 h after the window it is gone
        assert_eq!(last_start(&q(23 * 60, 7 * 60, 0), at(18, 59)), Some(day - 3_600_000));
        assert_eq!(last_start(&q(23 * 60, 7 * 60, 0), at(19, 0)), None);
        assert_eq!(last_start(&Quiet { on: false, ..q(0, 60, 0) }, at(9, 0)), None);
    }

    #[test]
    fn text() {
        assert_eq!(summary(&[("a".into(), "lead".into())]), "1 session done: lead");
        assert_eq!(summary(&[("a".into(), "x".into()), ("b".into(), "y".into())]), "2 sessions done: x, y");
    }
}
