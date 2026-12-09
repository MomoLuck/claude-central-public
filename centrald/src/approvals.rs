// --- approvals: another app of the owner (e.g. a notes app) asks "may this device sign in?", any paired central device answers.
// apps authenticate with a key from <data>/approval-keys.json ({"notes": "<key>"}), requests live 3 min in memory
use super::{now_ms, same, App, Dev};
use axum::extract::{Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::Json;
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::{Arc, Mutex, OnceLock};

const TTL: u64 = 180_000;

#[derive(Clone)]
struct Approval {
    id: String,
    app: String,
    text: String,
    created: u64,
    state: &'static str,
}

fn list() -> &'static Mutex<Vec<Approval>> {
    static L: OnceLock<Mutex<Vec<Approval>>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(Vec::new()))
}

fn view(a: &Approval) -> Value {
    json!({"id": a.id, "app": a.app, "text": a.text, "created": a.created, "state": a.state})
}

// --- which app is calling: X-App-Key must match its key in approval-keys.json
fn caller(app: &App, h: &HeaderMap) -> Result<String, (StatusCode, String)> {
    let key = h.get("x-app-key").and_then(|v| v.to_str().ok()).unwrap_or("");
    let keys: Value = std::fs::read_to_string(app.data.join("approval-keys.json")).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or(json!({}));
    keys.as_object()
        .and_then(|m| m.iter().find(|(_, v)| v.as_str().is_some_and(|k| !key.is_empty() && same(k, key))).map(|(n, _)| n.clone()))
        .ok_or((StatusCode::UNAUTHORIZED, "unknown app".into()))
}

fn sweep(l: &mut Vec<Approval>) {
    let now = now_ms();
    l.retain(|a| now.saturating_sub(a.created) < TTL);
}

#[derive(Deserialize)]
pub struct NewApproval {
    text: String,
}

// --- app side: open a request, phones get a notification
pub async fn create(State(app): State<Arc<App>>, h: HeaderMap, Json(b): Json<NewApproval>) -> Result<Json<Value>, (StatusCode, String)> {
    let name = caller(&app, &h)?;
    let text: String = b.text.chars().filter(|c| !c.is_control()).take(160).collect();
    let a = Approval { id: uuid::Uuid::new_v4().simple().to_string(), app: name.clone(), text: text.clone(), created: now_ms(), state: "pending" };
    {
        let mut l = list().lock().unwrap();
        sweep(&mut l);
        l.retain(|x| !(x.app == a.app && x.text == a.text && x.state == "pending"));
        l.push(a.clone());
    }
    let mut c = name.chars();
    let title: String = c.next().map(|f| f.to_uppercase().chain(c).collect()).unwrap_or_default();
    crate::alerts::to_phones(&app, "", "/", "ask", &title, &text);
    let _ = app.tx.send(json!({"k": "approval", "a": view(&a)}).to_string());
    Ok(Json(json!({"id": a.id, "expires": a.created + TTL})))
}

// --- app side: has someone answered?
pub async fn state(State(app): State<Arc<App>>, h: HeaderMap, Path(id): Path<String>) -> Result<Json<Value>, (StatusCode, String)> {
    let name = caller(&app, &h)?;
    let mut l = list().lock().unwrap();
    sweep(&mut l);
    match l.iter().find(|a| a.id == id && a.app == name) {
        Some(a) => Ok(Json(json!({"state": a.state}))),
        None => Ok(Json(json!({"state": "expired"}))),
    }
}

// --- device side: what is waiting
pub async fn pending(_d: Dev) -> Json<Value> {
    let mut l = list().lock().unwrap();
    sweep(&mut l);
    Json(json!(l.iter().filter(|a| a.state == "pending").map(view).collect::<Vec<_>>()))
}

#[derive(Deserialize)]
pub struct Answer {
    allow: bool,
}

// --- device side: allow or deny
pub async fn answer(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Json(b): Json<Answer>) -> Result<Json<Value>, (StatusCode, String)> {
    // --- a login ok is a permission like any other: only from a phone, never from a laptop token
    d.phone()?;
    {
        let mut l = list().lock().unwrap();
        sweep(&mut l);
        let a = l.iter_mut().find(|a| a.id == id && a.state == "pending").ok_or((StatusCode::NOT_FOUND, "already answered or expired".into()))?;
        a.state = if b.allow { "allowed" } else { "denied" };
    }
    let _ = app.tx.send(json!({"k": "approval_done", "id": id}).to_string());
    Ok(Json(json!({"ok": true})))
}
