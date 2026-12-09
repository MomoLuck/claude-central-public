// hosts (hosts.json + ssh config) and the network map
use crate::{bad, map, now_ms, ssh, App, Dev, Res};
use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use crate::ssh::Host;
use std::{sync::Arc, time::Duration};

// --- hosts: list in hosts.json, mirrored into ~/.ssh/central-hosts.conf
pub(crate) fn ssh_sync(app: &App, hosts: &[Host]) -> Result<(), (StatusCode, String)> {
    ssh::sync(&app.home, &app.data, hosts).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, format!("ssh config: {e}")))
}

pub(crate) async fn pubkey(app: &App) -> (String, String) {
    let key = app.home.join(".ssh").join(ssh::KEY);
    if !key.exists() {
        let _ = std::fs::create_dir_all(app.home.join(".ssh"));
        let _ = tokio::process::Command::new("ssh-keygen").args(["-q", "-t", "ed25519", "-N", "", "-C", "claude-central", "-f"]).arg(&key).status().await;
    }
    let pk = std::fs::read_to_string(key.with_extension("pub")).unwrap_or_default().trim().to_string();
    // --- the fingerprint only changes with the key: ssh-keygen once per key, not on every GET /api/hosts
    static FP: std::sync::Mutex<(String, String)> = std::sync::Mutex::new((String::new(), String::new()));
    if let Some(fp) = FP.lock().ok().filter(|c| c.0 == pk && !c.1.is_empty()).map(|c| c.1.clone()) {
        return (pk, fp);
    }
    let fp = tokio::process::Command::new("ssh-keygen").arg("-lf").arg(key.with_extension("pub")).output().await;
    let fp = fp.ok().map(|o| String::from_utf8_lossy(&o.stdout).split_whitespace().nth(1).unwrap_or("").to_string()).unwrap_or_default();
    if let Ok(mut c) = FP.lock() {
        *c = (pk.clone(), fp.clone());
    }
    (pk, fp)
}

#[derive(Deserialize)]
pub(crate) struct HostsQ {
    check: Option<String>,
}

// --- cached state answers at once; check=1 (refresh) runs a round first, waits at most a few seconds
pub(crate) async fn hosts(State(app): State<Arc<App>>, _d: Dev, Query(q): Query<HostsQ>) -> Res {
    let list: Vec<Host> = app.read("hosts.json").unwrap_or_default();
    if q.check.is_some_and(|c| c != "0") {
        let (r, l) = (app.reach.clone(), list.clone());
        let _ = tokio::time::timeout(Duration::from_secs(12), tokio::spawn(async move { r.run(l, true).await })).await;
    }
    let out: Vec<Value> = list
        .iter()
        .map(|h| {
            let c = app.reach.get(h);
            json!({"name": h.name, "user": h.user, "host": h.host, "port": h.port, "state": c.state, "ms": c.ms, "why": c.why})
        })
        .collect();
    let (pk, fp) = pubkey(&app).await;
    Ok(Json(json!({"hosts": out, "pubkey": pk, "fingerprint": fp})))
}

// --- network map: snapshot of the last round, check = new round now (reach first, so ssh states are fresh)
pub(crate) async fn map_get(State(app): State<Arc<App>>, d: Dev) -> Res {
    let mut v = app.map.get();
    if v.is_null() {
        map::round_once(&app).await;
        v = app.map.get();
    }
    // --- the asking device is connected by definition, other idle devices only clutter
    let you = format!("dev:{}", d.0.id);
    if let Some(ns) = v["nodes"].as_array_mut() {
        ns.retain(|n| n["kind"] != "device" || n["id"] == you.as_str() || n["state"] != "off");
        for n in ns.iter_mut().filter(|n| n["id"] == you.as_str()) {
            n["state"] = json!("up");
            n["why"] = Value::Null;
        }
    }
    let ids: std::collections::HashSet<String> = v["nodes"].as_array().map(|ns| ns.iter().filter_map(|n| n["id"].as_str().map(String::from)).collect()).unwrap_or_default();
    if let Some(es) = v["edges"].as_array_mut() {
        es.retain(|e| ids.contains(e["a"].as_str().unwrap_or("")) && ids.contains(e["b"].as_str().unwrap_or("")));
        for e in es.iter_mut().filter(|e| e["b"] == you.as_str()) {
            e["state"] = json!("up");
        }
    }
    v["you"] = json!(you);
    Ok(Json(v))
}

pub(crate) async fn map_check(State(app): State<Arc<App>>, d: Dev) -> Res {
    // --- repeated taps: the last round is fresh enough, no new pings at machines that aren't ours
    if map::fresh(&app) {
        return map_get(State(app), d).await;
    }
    let (r, l) = (app.reach.clone(), app.read::<Vec<Host>>("hosts.json").unwrap_or_default());
    let _ = tokio::time::timeout(Duration::from_secs(12), tokio::spawn(async move { r.run(l, true).await })).await;
    let _ = tokio::time::timeout(Duration::from_secs(20), map::round(&app)).await;
    map_get(State(app), d).await
}

#[derive(Deserialize)]
pub(crate) struct MapEv {
    id: String,
}

pub(crate) async fn map_events(State(app): State<Arc<App>>, _d: Dev, Query(q): Query<MapEv>) -> Res {
    Ok(Json(json!(map::events(&app.data, &q.id))))
}

#[derive(Deserialize)]
pub(crate) struct MapInc {
    #[serde(default)]
    days: Option<u64>,
}

// --- incidents of the last days (default 7), total = machines on the map now
pub(crate) async fn map_incidents(State(app): State<Arc<App>>, _d: Dev, Query(q): Query<MapInc>) -> Res {
    let since = now_ms().saturating_sub(q.days.unwrap_or(7).clamp(1, 7) * 86_400_000);
    let snap = app.map.get();
    let ns = snap["nodes"].as_array().cloned().unwrap_or_default();
    let total = ns.iter().filter(|n| n["kind"] != "device" && n["id"] != "switch").count();
    let down: std::collections::HashSet<String> = ns.iter().filter(|n| n["state"] == "down").filter_map(|n| n["id"].as_str().map(String::from)).collect();
    let on_map: std::collections::HashSet<String> = ns.iter().filter_map(|n| n["id"].as_str().map(String::from)).collect();
    let data = app.data.clone();
    let v = tokio::task::spawn_blocking(move || map::incidents(&data, since, total, &down, &on_map)).await.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!(v)))
}

// --- every 20 s, the checker itself decides which host is due (60 s, backoff on no access)
pub(crate) async fn hosts_loop(app: Arc<App>) {
    loop {
        app.reach.run(app.read("hosts.json").unwrap_or_default(), false).await;
        tokio::time::sleep(Duration::from_secs(20)).await;
    }
}

// --- no spaces or line breaks: the fields go into central-hosts.conf and onto ssh's command line
pub(crate) fn host_ok(h: &Host) -> Result<(), (StatusCode, String)> {
    let safe = |s: &str| !s.is_empty() && s.len() < 100 && s.chars().all(|c| c.is_ascii_alphanumeric() || "-_.:".contains(c));
    if safe(&h.name) && safe(&h.user) && safe(&h.host) {
        Ok(())
    } else {
        Err(bad("invalid host"))
    }
}

pub(crate) async fn host_add(State(app): State<Arc<App>>, d: Dev, Json(h): Json<Host>) -> Res {
    d.phone()?;
    host_ok(&h)?;
    let list = app.edit("hosts.json", |l: &mut Vec<Host>| {
        l.retain(|x| x.name != h.name);
        l.push(h);
    });
    ssh_sync(&app, &list)?;
    let r = app.reach.clone();
    tokio::spawn(async move { r.run(list, true).await });
    Ok(Json(json!({"ok": true})))
}

// --- edit: name, user, address, port; a new name carries the apps over
pub(crate) async fn host_edit(State(app): State<Arc<App>>, d: Dev, Path(name): Path<String>, Json(h): Json<Host>) -> Res {
    d.phone()?;
    host_ok(&h)?;
    let list: Vec<Host> = app.read("hosts.json").unwrap_or_default();
    if !list.iter().any(|x| x.name == name) {
        return Err((StatusCode::NOT_FOUND, "no such host".into()));
    }
    if h.name != name && list.iter().any(|x| x.name == h.name) {
        return Err((StatusCode::CONFLICT, format!("{} already exists", h.name)));
    }
    app.reach.forget(&name).await;
    let new = h.name.clone();
    let list = app.edit("hosts.json", |l: &mut Vec<Host>| {
        if let Some(x) = l.iter_mut().find(|x| x.name == name) {
            *x = h;
        }
    });
    if new != name {
        app.apps.rename_host(&name, &new);
    }
    ssh_sync(&app, &list)?;
    let r = app.reach.clone();
    tokio::spawn(async move { r.run(list, true).await });
    Ok(Json(json!({"ok": true})))
}

pub(crate) async fn host_del(State(app): State<Arc<App>>, d: Dev, Path(name): Path<String>) -> Res {
    d.phone()?;
    app.reach.forget(&name).await;
    let list = app.edit("hosts.json", |l: &mut Vec<Host>| l.retain(|x| x.name != name));
    ssh_sync(&app, &list)?;
    Ok(Json(json!({"ok": true})))
}
