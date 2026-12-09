// api of the connected apps (adapters in /etc/claude-central/apps), see apps.rs for the adapters themselves
use crate::{apps, bad, now_ms, outage, util, App, Dev, Res};
use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use crate::ssh::Host;
use std::sync::Arc;

// --- connected apps (adapters in /etc/claude-central/apps)
pub(crate) async fn apps_list(State(app): State<Arc<App>>, _d: Dev) -> Res {
    let l: Vec<_> = app.apps.list.lock().unwrap().values().cloned().collect();
    let mut v: Vec<Value> = l.iter().map(|a| apps::view(&a.lock().unwrap(), false)).collect();
    v.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
    Ok(Json(json!(v)))
}

pub(crate) async fn apps_one(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>) -> Res {
    let a = app.apps.get(&id).ok_or((StatusCode::NOT_FOUND, "no such app".to_string()))?;
    let v = apps::view(&a.lock().unwrap(), true);
    Ok(Json(v))
}

#[derive(Deserialize)]
pub(crate) struct RunReq {
    action: String,
}

pub(crate) async fn apps_run(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Json(r): Json<RunReq>) -> Res {
    d.phone()?;
    app.apps.start(&id, &r.action).map_err(|e| (StatusCode::CONFLICT, e))?;
    Ok(Json(json!({"ok": true})))
}

// --- planned stop on/off by hand (stop/start actions set it themselves)
#[derive(Deserialize)]
pub(crate) struct PlannedReq {
    on: bool,
}
pub(crate) async fn apps_planned(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Json(r): Json<PlannedReq>) -> Res {
    d.phone()?;
    app.apps.set_planned(&id, r.on).map_err(|e| (StatusCode::NOT_FOUND, e))?;
    let a = app.apps.get(&id).ok_or((StatusCode::NOT_FOUND, "no such app".to_string()))?;
    app.apps.status(a.clone()).await;
    let v = apps::view(&a.lock().unwrap(), true);
    Ok(Json(v))
}

// --- name + first message for a visible diagnose session, the app starts it with one tap
pub(crate) async fn apps_diagnose(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>) -> Res {
    d.phone()?;
    app.apps.diagnose(&id).await.map(Json).map_err(|e| (StatusCode::NOT_FOUND, e))
}

// --- "fix warnings": autonomous session in the "chores" folder
#[derive(Deserialize)]
pub(crate) struct ChoreQ {
    level: Option<String>,
}

// --- warn (default) or error notes -> autonomous session in 'chores'
pub(crate) async fn apps_chore(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Query(q): Query<ChoreQ>) -> Res {
    d.phone()?;
    let level = if q.level.as_deref() == Some("error") { "error" } else { "warn" };
    let f = app.apps.gather(&id).await.map_err(|e| (StatusCode::NOT_FOUND, e))?;
    if !f.status["notes"].as_array().is_some_and(|n| n.iter().any(|x| x["level"] == level)) {
        return Err((StatusCode::CONFLICT, format!("no {level}s")));
    }
    let what = if level == "error" { "errors" } else { "warnings" };
    let name = format!("{} {} {}", if level == "error" { "Fehler" } else { "Warnungen" }, f.name, outage::ddmm(now_ms()));
    let text = apps::chore_prompt(&f, level);
    let s = outage::solo(&app, &name, "opus", "", &d.0.name, async move { text });
    s.meta.lock().unwrap().folder = "chores".into();
    s.changed(&app);
    app.apps.log_event(&id, json!({"k": "fix", "text": format!("session '{}' started for the {what}", s.meta.lock().unwrap().name), "sid": s.id()}));
    Ok(Json(s.view()))
}

// --- the app's own history: state changes, alerts, actions, fix sessions (7 days, newest first)
pub(crate) async fn apps_log(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>) -> Res {
    let ev = app.apps.events(&id).ok_or((StatusCode::NOT_FOUND, "no such app".to_string()))?;
    Ok(Json(json!({"events": ev})))
}

pub(crate) fn app_id_ok(id: &str) -> bool {
    util::id_ok(id, 64)
}

// --- review session: opus, auto, no questions; is the adapter still the right one for what runs there now
pub(crate) async fn apps_review(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>) -> Res {
    d.phone()?;
    let (name, dir, host, status) = app.apps.about(&id).filter(|_| app_id_ok(&id)).ok_or((StatusCode::NOT_FOUND, "no such app".to_string()))?;
    let hosts: Vec<Host> = app.read("hosts.json").unwrap_or_default();
    let on = hosts.iter().find(|h| h.name == host).map(|h| format!("host {} ({}@{})", h.name, h.user, h.host)).unwrap_or_else(|| "no host in hosts.json".into());
    let text = apps::review_prompt(&name, &dir, &on, &status);
    let s = outage::solo(&app, &format!("Review {name} {}", outage::ddmm(now_ms())), "opus", "", &d.0.name, async move { text });
    s.meta.lock().unwrap().folder = "chores".into();
    s.changed(&app);
    Ok(Json(s.view()))
}

// --- out of the list, the folder goes to apps-removed (kept), history stays
pub(crate) async fn apps_del(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>) -> Res {
    d.phone()?;
    if !app_id_ok(&id) {
        return Err(bad("invalid id"));
    }
    let to = app.apps.remove(&id).map_err(|e| (if e == "no such app" { StatusCode::NOT_FOUND } else { StatusCode::CONFLICT }, e))?;
    eprintln!("app {id} removed, kept in {}", to.display());
    Ok(Json(json!({"ok": true, "kept": to})))
}

// --- host without an app: a session writes the connector
pub(crate) async fn host_create_app(State(app): State<Arc<App>>, d: Dev, Path(name): Path<String>) -> Res {
    d.phone()?;
    let hosts: Vec<Host> = app.read("hosts.json").unwrap_or_default();
    let h = hosts.into_iter().find(|h| h.name == name).ok_or((StatusCode::NOT_FOUND, "no such host".to_string()))?;
    let text = apps::create_prompt(&app.apps.root, &h.name, &format!("{}@{}", h.user, h.host), &app.apps.ids());
    let s = outage::solo(&app, &format!("new app {} {}", h.name, outage::hhmm(now_ms())), "opus", "", &d.0.name, async move { text });
    Ok(Json(s.view()))
}

pub(crate) async fn apps_refresh(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>) -> Res {
    let a = app.apps.get(&id).ok_or((StatusCode::NOT_FOUND, "no such app".to_string()))?;
    app.apps.status(a.clone()).await;
    let v = apps::view(&a.lock().unwrap(), true);
    Ok(Json(v))
}
