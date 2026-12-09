// usage: the same numbers as /usage (from any running claude) and token sums from the transcripts,
// both cached and refreshed in the background so readers never queue behind a slow claude
use crate::{now_ms, pace, session::Session, App, Dev, Res};
use axum::{extract::State, Json};
use serde_json::{json, Value};
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::Notify;

// --- last value + when; one refresh at a time in the background, readers get the last value at once
#[derive(Clone, Default)]
pub struct Cached(Arc<Inner>);

#[derive(Default)]
struct Inner {
    last: Mutex<(Option<Instant>, Value)>,
    busy: AtomicBool,
    new: Notify,
}

impl Cached {
    // --- older than max_age -> refresh kicked off. only an empty cache waits (at most `wait`).
    // refresh: Ok replaces the value, Err only replaces nothing or an older error (the last good numbers stay)
    pub async fn get<Fut>(&self, max_age: Duration, wait: Duration, refresh: impl FnOnce() -> Fut) -> Value
    where
        Fut: Future<Output = Result<Value, Value>> + Send + 'static,
    {
        let n = self.0.new.notified();
        tokio::pin!(n);
        n.as_mut().enable();
        let (fresh, v) = {
            let g = self.0.last.lock().unwrap();
            (g.0.is_some_and(|t| t.elapsed() < max_age), g.1.clone())
        };
        if !fresh && !self.0.busy.swap(true, SeqCst) {
            let (me, job) = (self.0.clone(), refresh());
            tokio::spawn(async move {
                let r = job.await;
                {
                    let mut g = me.last.lock().unwrap();
                    g.0 = Some(Instant::now());
                    match r {
                        Ok(v) => g.1 = v,
                        Err(e) if g.1.is_null() || g.1["error"].is_string() => g.1 = e,
                        Err(_) => {}
                    }
                }
                me.busy.store(false, SeqCst);
                me.new.notify_waiters();
            });
        }
        if !v.is_null() {
            return v;
        }
        let _ = tokio::time::timeout(wait, n).await;
        self.0.last.lock().unwrap().1.clone()
    }
}

// --- usage: older than 5s -> refreshed in the background, the old value is served meanwhile.
// only a cold cache waits (at most `wait`), status and usage never queue behind a slow get_usage
pub async fn usage_get(app: &Arc<App>, wait: Duration) -> Value {
    let a = app.clone();
    let v = app.usage.get(Duration::from_secs(5), wait, move || async move {
        match usage_fetch(&a).await {
            Ok(v) => Ok(pace::note(v, now_ms(), &a.data)),
            Err(e) => Err(json!({"error": e})),
        }
    }).await;
    if v.is_null() { json!({"error": "usage unavailable"}) } else { v }
}

async fn usage_fetch(app: &Arc<App>) -> Result<Value, String> {
    // --- any running claude can answer: helper first, then idle sessions, busy ones last.
    // a stuck one costs 5s, then the next; nobody answered -> the helper gets started
    let mut live: Vec<Arc<Session>> = app.list().into_iter().filter(|s| s.alive()).collect();
    live.sort_by_key(|s| s.meta.lock().unwrap().status != "idle");
    let mut r = None;
    for s in std::iter::once(app.helper.clone()).filter(|h| h.alive()).chain(live) {
        r = s.ctl(json!({"subtype": "get_usage"}), 5).await;
        if r.is_some() {
            break;
        }
    }
    if r.is_none() {
        app.helper.ensure(app).await?;
        *app.helper.active.lock().unwrap() = Instant::now();
        r = app.helper.ctl(json!({"subtype": "get_usage"}), 20).await;
    }
    let r = r.ok_or("usage unavailable")?;
    let mut limits: Vec<Value> = r["rate_limits"]["limits"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|l| json!({"kind": l["kind"], "percent": l["percent"], "resets_at": l["resets_at"], "severity": l["severity"], "active": l["is_active"], "scope": l["scope"]["model"]["display_name"]}))
        .collect();
    // --- newer claude: one field per window (five_hour, seven_day, seven_day_<model>) instead of the list
    if limits.is_empty() {
        for (k, kind, scope) in [("five_hour", "session", ""), ("seven_day", "weekly_all", ""), ("seven_day_opus", "weekly_scoped", "Opus"), ("seven_day_sonnet", "weekly_scoped", "Sonnet")] {
            let w = &r["rate_limits"][k];
            if w["utilization"].is_number() {
                limits.push(json!({"kind": kind, "percent": w["utilization"], "resets_at": w["resets_at"], "severity": "normal", "scope": if scope.is_empty() { Value::Null } else { json!(scope) }}));
            }
        }
    }
    // --- per-model weekly limits in the newest format (e.g. Fable), next to the opus/sonnet fields above
    for m in r["rate_limits"]["model_scoped"].as_array().into_iter().flatten() {
        let name = m["display_name"].as_str().unwrap_or("");
        if !name.is_empty() && m["utilization"].is_number() && !limits.iter().any(|l| l["kind"] == "weekly_scoped" && l["scope"] == name) {
            limits.push(json!({"kind": "weekly_scoped", "percent": m["utilization"], "resets_at": m["resets_at"], "severity": "normal", "scope": name}));
        }
    }
    // --- what /usage shows below the bars: weekly split by product + 24h/7d contributors
    let breakdown: Vec<Value> = r["rate_limits"]["seven_day_breakdown"]["rows"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|b| json!({"name": b["display_name"], "percent": b["percent"], "of_limit": b["percent_of_limit"]}))
        .collect();
    let span = |k: &str| {
        let b = &r["behaviors"][k];
        json!({"requests": b["request_count"], "sessions": b["session_count"],
            "tips": b["recommendations"].as_array().into_iter().flatten().map(|t| json!({"pct": t["pct"], "title": t["title"], "detail": t["detail"]})).collect::<Vec<_>>()})
    };
    Ok(json!({"plan": r["subscription_type"], "limits": limits, "breakdown": breakdown, "day": span("day"), "week": span("week"), "ts": now_ms()}))
}

pub async fn usage(State(app): State<Arc<App>>, d: Dev) -> Res {
    // --- a guest sees the limits, not what the owner's sessions used
    if d.guest() {
        if crate::accounts::shared() {
            let o = crate::accounts::owner_usage(&app).await;
            return Ok(Json(json!({"plan": o["plan"], "limits": o["limits"], "ts": o["ts"]})));
        }
        let v = usage_get(&app, Duration::from_secs(25)).await;
        return Ok(Json(json!({"plan": v["plan"], "limits": v["limits"], "ts": v["ts"]})));
    }
    let mut v = usage_get(&app, Duration::from_secs(25)).await;
    if v.is_object() {
        v["tokens"] = tokens_get(&app).await;
    }
    Ok(Json(v))
}

// --- token sums from the transcripts, rescanned at most every 30s in the background,
// the last sums are served meanwhile, only the very first scan is waited for
async fn tokens_get(app: &Arc<App>) -> Value {
    let (t, home) = (app.tokens.clone(), app.home.clone());
    let a = app.clone();
    app.tokens_last.get(Duration::from_secs(30), Duration::from_secs(15), move || async move {
        // --- every conversation id a session ever had (id, after /clear conv + past) -> that session
        let mut owners = std::collections::HashMap::new();
        for s in a.list() {
            let m = s.meta.lock().unwrap();
            for c in std::iter::once(&m.id).chain(std::iter::once(&m.conv)).chain(&m.past).filter(|c| !c.is_empty()) {
                owners.insert(c.clone(), (m.id.clone(), m.name.clone()));
            }
        }
        tokio::task::spawn_blocking(move || t.scan(&home, now_ms(), &owners)).await.map_err(|_| Value::Null)
    }).await
}

#[cfg(test)]
mod tests {
    use super::*;

    // --- cold cache waits for the first value, a fresh one never refreshes, an error keeps the last good value
    #[tokio::test]
    async fn cached() {
        let c = Cached::default();
        let v = c.get(Duration::from_secs(60), Duration::from_secs(2), || async { Ok(json!(1)) }).await;
        assert_eq!(v, json!(1));
        let v = c.get(Duration::from_secs(60), Duration::ZERO, || async { panic!("fresh, no refresh") }).await;
        assert_eq!(v, json!(1));
        let v = c.get(Duration::ZERO, Duration::ZERO, || async { Err(json!({"error": "x"})) }).await;
        assert_eq!(v, json!(1));
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(c.0.last.lock().unwrap().1, json!(1));
        let e = Cached::default();
        let v = e.get(Duration::ZERO, Duration::from_secs(2), || async { Err(json!({"error": "x"})) }).await;
        assert_eq!(v["error"], "x");
    }
}
