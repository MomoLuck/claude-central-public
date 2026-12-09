// paired devices: pairing codes, the device list, presence pings and the live websocket feed
use crate::{alerts, now_ms, put_private, same, App, Dev, Res};
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Path, Query, State,
    },
    http::StatusCode,
    response::IntoResponse,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{collections::HashMap, sync::Arc, time::Duration};
use tokio::sync::broadcast;

// --- pairing: code file written by `centrald pair`
#[derive(Deserialize)]
pub(crate) struct PairReq {
    code: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    kind: String,
}

// --- 6 digits, 10 minutes, one at a time
pub(crate) fn new_code(data: &std::path::Path, role: &str) -> std::io::Result<(String, u64)> {
    let n = u128::from_be_bytes(*uuid::Uuid::new_v4().as_bytes()) % 1_000_000;
    let code = format!("{n:06}");
    let exp = now_ms() + 600_000;
    put_private(&data.join("pair.json"), json!({"code": code, "role": role, "exp": exp}).to_string().as_bytes())?;
    Ok((code, exp))
}

#[derive(Deserialize)]
pub(crate) struct CodeReq {
    #[serde(default)]
    role: String,
}

// --- a paired phone/pc hands out a code for the next device
pub(crate) async fn pair_code(State(app): State<Arc<App>>, d: Dev, Json(r): Json<CodeReq>) -> Res {
    d.phone()?;
    let role = if r.role == "bridge" { "bridge" } else { "phone" };
    *app.pair_fails.lock().unwrap() = 0;
    let (code, exp) = new_code(&app.data, role).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, format!("pair code: {e}")))?;
    Ok(Json(json!({"code": code, "role": role, "exp": exp, "fingerprint": app.fp})))
}

pub(crate) async fn pair(State(app): State<Arc<App>>, Json(r): Json<PairReq>) -> Res {
    let deny = (StatusCode::FORBIDDEN, "wrong or expired code".to_string());
    let Some(p) = app.read::<Value>("pair.json") else { return Err(deny) };
    let ok = p["exp"].as_u64().unwrap_or(0) > now_ms() && same(p["code"].as_str().unwrap_or("-"), r.code.trim());
    if !ok {
        let mut f = app.pair_fails.lock().unwrap();
        *f += 1;
        if *f >= 5 {
            *f = 0;
            let _ = std::fs::remove_file(app.data.join("pair.json"));
        }
        return Err(deny);
    }
    let _ = std::fs::remove_file(app.data.join("pair.json"));
    *app.pair_fails.lock().unwrap() = 0;
    // --- kind = what the device is (phone/pc), role stays the permission level
    let d = app.add_device(&r.name, p["role"].as_str().unwrap_or("phone"), &r.kind);
    Ok(Json(json!({"token": d.token, "role": d.role, "id": d.id, "name": d.name})))
}

pub(crate) async fn devices(State(app): State<Arc<App>>, d: Dev) -> Res {
    let forms = app.forms.lock().unwrap().clone();
    let v: Vec<Value> = app.devices.lock().unwrap().iter().filter(|x| !d.guest() || x.id == d.0.id).map(|x| json!({"id": x.id, "name": x.name, "role": x.role, "kind": x.kind, "form": forms.get(&x.id), "created": x.created, "account": x.account, "exp": x.exp, "me": x.id == d.0.id})).collect();
    Ok(Json(json!(v)))
}

pub(crate) async fn device_del(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>) -> Res {
    if id != d.0.id {
        d.phone()?;
    }
    app.drop_device(&id);
    Ok(Json(json!({"ok": true})))
}

// --- websocket: live events for everything
// --- ?quiet=1: only session state, for the phone's background watcher (no transcript, no deltas)
pub(crate) async fn ws(State(app): State<Arc<App>>, d: Dev, Query(q): Query<HashMap<String, String>>, up: WebSocketUpgrade) -> impl IntoResponse {
    let quiet = q.get("quiet").is_some_and(|v| v == "1");
    let account = if d.guest() { d.0.account.clone() } else { String::new() };
    up.on_upgrade(move |sock| feed(sock, app, quiet, d.0.id, account))
}

// --- clients ping: open tab (every minute), input (act), opened/touched a session (sid)
#[derive(Deserialize)]
pub(crate) struct Presence {
    #[serde(default)]
    sid: String,
    #[serde(default)]
    kind: String,
    #[serde(default)]
    act: bool,
    #[serde(default)]
    form: String,
}

pub(crate) async fn presence(State(app): State<Arc<App>>, d: Dev, headers: axum::http::HeaderMap, Json(r): Json<Presence>) -> Res {
    let kind = if d.0.kind == "pc" || (d.0.kind.is_empty() && r.kind == "pc") { "pc" } else { "phone" };
    let now = now_ms();
    // --- older clients send no form, a mobile browser still says so in its user agent
    let ua = headers.get("user-agent").and_then(|v| v.to_str().ok()).unwrap_or("");
    let form = if matches!(r.form.as_str(), "phone" | "laptop" | "pc") {
        r.form.clone()
    } else if ["Android", "iPhone", "iPad", "Mobile"].iter().any(|m| ua.contains(m)) {
        "phone".into()
    } else {
        kind.to_string()
    };
    app.forms.lock().unwrap().insert(d.0.id.clone(), form);
    // --- a guest is never the "active pc" (the owner's alerts) and only touches its own sessions
    let own = r.sid.is_empty() || app.sessions.read().unwrap().get(&r.sid).is_some_and(|s| s.meta.lock().unwrap().owner == d.0.account);
    if d.guest() && !own {
        return Ok(Json(json!({"ok": true, "me": d.0.id})));
    }
    if !d.guest() {
        let mut s = app.seen.lock().unwrap();
        let e = s.entry(d.0.id.clone()).or_insert((kind.into(), 0, 0));
        e.0 = kind.into();
        e.1 = now;
        if r.act {
            e.2 = now;
        }
    }
    if !r.sid.is_empty() && r.act {
        let mut t = app.touch.lock().unwrap();
        t.retain(|_, (_, at)| now.saturating_sub(*at) < 7 * 86_400_000);
        t.insert(r.sid.clone(), (d.0.id.clone(), now));
        drop(t);
        let _ = app.tx.send(json!({"k": "touch", "sid": r.sid, "dev": d.0.id}).to_string());
        // --- opened: green / red in the list goes back to grey
        if let Ok(s) = app.get(&r.sid) {
            let was = std::mem::take(&mut s.meta.lock().unwrap().unseen);
            if was {
                s.changed(&app);
            }
        }
    }
    Ok(Json(json!({"ok": true, "me": d.0.id})))
}

// --- alerts only go to the device they are meant for, a removed device loses its feed right away
// --- guest feed: only events of that account's sessions, nothing about hosts, apps, approvals
fn guest_sees(app: &App, v: &Value, account: &str, mine: &mut std::collections::HashSet<String>) -> bool {
    let k = v["k"].as_str().unwrap_or("");
    let sid = if k == "meta" { v["s"]["id"].as_str() } else { v["sid"].as_str() }.unwrap_or("");
    match k {
        "resync" => true,
        // addressed per device, the feed checks "to" right after
        "alert" => true,
        "gone" => mine.remove(sid),
        "meta" | "ev" | "delta" | "touch" => {
            let own = mine.contains(sid) || app.sessions.read().unwrap().get(sid).is_some_and(|s| s.meta.lock().unwrap().owner == account);
            if own {
                mine.insert(sid.to_string());
            }
            own
        }
        _ => false,
    }
}

// --- the owner's feed: nothing of guest sessions (he doesn't want to see them)
fn guest_event(app: &App, v: &Value) -> bool {
    let k = v["k"].as_str().unwrap_or("");
    if !matches!(k, "meta" | "ev" | "delta" | "touch") {
        return false;
    }
    let sid = if k == "meta" { v["s"]["id"].as_str() } else { v["sid"].as_str() }.unwrap_or("");
    app.sessions.read().unwrap().get(sid).is_some_and(|s| !s.meta.lock().unwrap().owner.is_empty())
}

pub(crate) async fn feed(mut sock: WebSocket, app: Arc<App>, quiet: bool, me: String, account: String) {
    let mut mine = std::collections::HashSet::new();
    let mut rx = app.tx.subscribe();
    let mut tick = tokio::time::interval(Duration::from_secs(25));
    let conn = app.alerts.feed_open(&me, now_ms());
    // alerts sent on this socket and not acked yet, with the number of the ping after them.
    // a pong echoes that number: everything up to it arrived (same stream, in order). keepalive pings carry no number
    let mut inflight: Vec<(u64, u64)> = vec![];
    let mut seq: u64 = 0;
    // --- what this device missed while it had no socket (asleep, doze, no network, a restart of central)
    let replay = |inflight: &[(u64, u64)]| -> Vec<(u64, String)> {
        let now = now_ms();
        app.alerts.pending(&me, now).into_iter().filter(|o| !inflight.iter().any(|(i, _)| *i == o.id)).filter_map(|o| {
            if alerts::still(&app, &o.sid, &o.open, &o.what, o.at) {
                Some((o.id, alerts::msg(&o, std::slice::from_ref(&me))))
            } else {
                app.alerts.ack(&me, &[o.id]);
                None
            }
        }).collect()
    };
    'out: {
        let mut first = replay(&inflight);
        loop {
            // --- (re)sent alerts, then one numbered ping for all of them
            if !first.is_empty() {
                seq += 1;
                for (id, m) in std::mem::take(&mut first) {
                    if sock.send(Message::Text(m.into())).await.is_err() { break 'out }
                    app.alerts.tried(&me, id);
                    inflight.push((id, seq));
                }
                if sock.send(Message::Ping(seq.to_be_bytes().to_vec().into())).await.is_err() { break 'out }
            }
            tokio::select! {
                m = rx.recv() => match m {
                    Ok(s) => {
                        let v = serde_json::from_str::<Value>(&s).unwrap_or_default();
                        let k = v["k"].as_str().unwrap_or("");
                        if k == "revoke" {
                            if v["dev"] == me.as_str() { break }
                            continue;
                        }
                        if quiet && !matches!(k, "meta" | "gone" | "alert") {
                            continue;
                        }
                        if !account.is_empty() && !guest_sees(&app, &v, &account, &mut mine) || account.is_empty() && guest_event(&app, &v) {
                            continue;
                        }
                        if k == "alert" && !v["to"].as_array().is_some_and(|a| a.iter().any(|x| x == me.as_str())) {
                            continue;
                        }
                        match v["id"].as_u64().filter(|_| k == "alert") {
                            Some(id) => first.push((id, s)),
                            None => if sock.send(Message::Text(s.into())).await.is_err() { break },
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        if sock.send(Message::Text(r#"{"k":"resync"}"#.into())).await.is_err() { break }
                        // alerts may have been in what we skipped
                        first = replay(&inflight);
                    }
                    Err(_) => break,
                },
                m = sock.recv() => match m {
                    Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                    Some(Ok(m)) => {
                        app.alerts.feed_rx(conn, now_ms());
                        if let Message::Pong(p) = m {
                            if let Ok(b) = <[u8; 8]>::try_from(&p[..]) {
                                let n = u64::from_be_bytes(b);
                                let (done, keep): (Vec<_>, Vec<_>) = inflight.drain(..).partition(|(_, s)| *s <= n);
                                inflight = keep;
                                app.alerts.ack(&me, &done.iter().map(|(i, _)| *i).collect::<Vec<_>>());
                            }
                        }
                    }
                },
                _ = tick.tick() => {
                    let paired = app.devices.lock().unwrap().iter().any(|d| d.id == me && (d.exp == 0 || d.exp > now_ms()));
                    // --- nothing back for long: the other side sleeps or is gone, a half open socket would swallow alerts
                    let dead = now_ms().saturating_sub(app.alerts.last_rx(conn)) > alerts::DEAD;
                    if !paired || dead || sock.send(Message::Ping(Default::default())).await.is_err() { break }
                }
            }
        }
    }
    app.alerts.feed_close(conn);
}
