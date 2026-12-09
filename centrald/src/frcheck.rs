// --- file-reptile asks: are name + password a real account? only yes/no, no device, no token.
// key = file-reptile's central_token (same one `fr` uses), throttle per name: all calls come from the file server

use crate::{accounts, now_ms, App};
use argon2::{password_hash::{PasswordHash, PasswordVerifier}, Argon2};
use axum::{extract::State, http::{HeaderMap, StatusCode}, Json};
use serde::Deserialize;
use std::{collections::HashMap, sync::{Arc, Mutex}};

const KEY: &str = "/home/central/.config/fr-central/key";
fn key_path() -> String { std::env::var("CENTRAL_FR_KEY").unwrap_or_else(|_| KEY.into()) }
const WIN: u64 = 15 * 60_000;

static FAILS: Mutex<Option<HashMap<String, Vec<u64>>>> = Mutex::new(None);

#[derive(Deserialize)]
pub(crate) struct Check {
    name: String,
    password: String,
}

fn blocked(name: &str, now: u64, add: bool) -> bool {
    let mut g = FAILS.lock().unwrap();
    let m = g.get_or_insert_with(HashMap::new);
    m.retain(|_, v| {
        v.retain(|t| now.saturating_sub(*t) < WIN);
        !v.is_empty()
    });
    let all: usize = m.values().map(Vec::len).sum();
    if add && m.len() < 10_000 {
        m.entry(name.to_string()).or_default().push(now);
    }
    m.get(name).is_some_and(|v| v.len() >= 5) || all >= 50
}

pub(crate) async fn check(State(app): State<Arc<App>>, h: HeaderMap, Json(r): Json<Check>) -> StatusCode {
    let key = std::fs::read_to_string(key_path()).unwrap_or_default();
    let got = h.get("x-fr-central").and_then(|v| v.to_str().ok()).unwrap_or("");
    if key.trim().is_empty() || !crate::same(key.trim(), got) {
        return StatusCode::UNAUTHORIZED;
    }
    let name = r.name.trim().to_lowercase();
    if blocked(&name, now_ms(), false) {
        return StatusCode::TOO_MANY_REQUESTS;
    }
    // hash is private in accounts.rs, its serde form has it (that file is mid-change in another session)
    let stored = accounts::book(&app).accounts.into_iter().find(|a| a.name == name).and_then(|a| serde_json::to_value(&a).ok()?.get("hash")?.as_str().map(str::to_string));
    let pw = r.password;
    let ok = r_len_ok(&pw)
        && tokio::task::spawn_blocking(move || {
            stored.is_some_and(|s| PasswordHash::new(&s).is_ok_and(|p| Argon2::default().verify_password(pw.as_bytes(), &p).is_ok()))
        })
        .await
        .unwrap_or(false);
    if ok {
        StatusCode::OK
    } else {
        blocked(&name, now_ms(), true);
        StatusCode::FORBIDDEN
    }
}

fn r_len_ok(pw: &str) -> bool {
    !pw.is_empty() && pw.len() <= 256
}
