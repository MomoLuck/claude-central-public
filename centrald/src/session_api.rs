// api of the sessions: start, message, answer, undo, events, reports, pictures and uploads
use crate::{bad, bearer, ckpt, imgs, local, log, model_ok, now_ms, peek, resume, same, session, usage_get, util, App, Dev, Res};
use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use session::{Meta, Session, MODES};
use std::{collections::{HashMap, HashSet}, path::PathBuf, sync::Arc, time::Duration};

// --- sessions
pub(crate) async fn sessions(State(app): State<Arc<App>>, d: Dev) -> Res {
    // --- everyone sees only their own sessions, the owner included (guest sessions stay out of the owner's list)
    let mine = if d.guest() { d.0.account.as_str() } else { "" };
    let mut v: Vec<Value> = app.list().iter().filter(|s| s.meta.lock().unwrap().owner == mine).map(|s| s.view()).collect();
    v.sort_by_key(|m| std::cmp::Reverse(m["updated"].as_u64()));
    Ok(Json(json!(v)))
}

#[derive(Deserialize, Default)]
pub(crate) struct NewReq {
    #[serde(default)]
    name: String,
    #[serde(default)]
    cwd: String,
    #[serde(default)]
    model: String,
    #[serde(default)]
    mode: String,
    #[serde(default)]
    prompt: String,
    // folder in the session list, e.g. "mc reviews" for jobs started by a timer
    #[serde(default)]
    folder: String,
}

// --- folder name from a client: trimmed, short, empty = none
pub(crate) fn folder_name(f: &str) -> String {
    f.trim().chars().filter(|c| !c.is_control()).take(40).collect()
}

pub(crate) fn resolve(app: &App, p: &str) -> PathBuf {
    if p.is_empty() || p == "~" {
        app.home.clone()
    } else if let Some(r) = p.strip_prefix("~/") {
        app.home.join(r)
    } else if PathBuf::from(p).is_absolute() {
        PathBuf::from(p)
    } else {
        app.home.join(p)
    }
}

pub fn add_session(app: &App, meta: Meta) -> Arc<Session> {
    let s = Session::new(meta, vec![], 0, Some(&app.data), false);
    app.sessions.write().unwrap().insert(s.id(), s.clone());
    s.changed(app);
    s
}

pub(crate) async fn session_new(State(app): State<Arc<App>>, d: Dev, Json(r): Json<NewReq>) -> Res {
    let cwd = if d.guest() {
        if local::is_local(&r.model) {
            return Err(bad("local models are not for guest accounts"));
        }
        if let Some(e) = crate::accounts::over_limit(&app).await {
            return Err((StatusCode::TOO_MANY_REQUESTS, e));
        }
        let (a, p) = (d.0.account.clone(), r.cwd.clone());
        tokio::task::spawn_blocking(move || crate::accounts::cwd(&a, &p)).await.map_err(|e| bad(&e.to_string()))?.map_err(|e| bad(&e))?
    } else {
        let cwd = resolve(&app, &r.cwd);
        std::fs::create_dir_all(&cwd).map_err(|e| bad(&format!("cwd: {e}")))?;
        cwd
    };
    let mut mode = if r.mode.is_empty() { "default".to_string() } else { r.mode };
    if !MODES.contains(&mode.as_str()) {
        return Err(bad("unknown mode"));
    }
    // --- a bridge (laptop) never hands out edits without asking, that stays with the phone. old bridges asked for
    // acceptEdits too: they get default instead of an error
    if !d.may_mode(&mode) {
        mode = "default".into();
    }
    if !model_ok(&r.model) {
        return Err(bad("invalid model"));
    }
    if mode == "auto" && local::is_local(&r.model) {
        return Err(bad("auto mode does not work with local models"));
    }
    let n = app.sessions.read().unwrap().len() + 1;
    let name: String = if !r.name.trim().is_empty() {
        r.name.trim().chars().take(40).collect()
    } else if cwd != app.home && (!d.guest() || cwd != crate::accounts::home(&d.0.account)) {
        cwd.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_else(|| format!("session {n}"))
    } else {
        format!("session {n}")
    };
    let mut meta = Meta::new(uuid::Uuid::new_v4().to_string(), name, &cwd, r.model, mode, d.0.name.clone());
    meta.auto_name = meta.name == format!("session {n}");
    meta.folder = folder_name(&r.folder);
    if d.guest() {
        meta.owner = d.0.account.clone();
    }
    let s = add_session(&app, meta);
    if !r.prompt.trim().is_empty() {
        s.send(&app, r.prompt.trim(), &d.0.name).await.map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
    }
    Ok(Json(s.view()))
}

// --- reports: last assistant text of the given sessions (ids comma separated), from ram, no history scan
pub(crate) async fn reports(State(app): State<Arc<App>>, _d: Dev, Query(q): Query<HashMap<String, String>>) -> Res {
    let ids = q.get("ids").map(String::as_str).unwrap_or("");
    let list: Vec<Value> = ids.split(',').filter(|i| !i.is_empty()).take(500).filter_map(|i| app.get(i).ok()).map(|s| {
        let (ts, text) = s.report();
        json!({"id": s.id(), "ts": ts, "text": text})
    }).collect();
    Ok(Json(json!(list)))
}

#[derive(Deserialize)]
pub(crate) struct ReportReq {
    folder: String,
    title: String,
    text: String,
}

// --- central-report: idle session in a folder, the markdown as its only message, nobody needs a turn for it
pub(crate) async fn report_new(State(app): State<Arc<App>>, d: Dev, Json(r): Json<ReportReq>) -> Res {
    let folder = folder_name(&r.folder);
    let title: String = r.title.trim().chars().filter(|c| !c.is_control()).take(40).collect();
    if folder.is_empty() || title.is_empty() || r.text.trim().is_empty() {
        return Err(bad("folder, title and text are needed"));
    }
    if r.text.len() > 200_000 {
        return Err(bad("text too long"));
    }
    let mut meta = Meta::new(uuid::Uuid::new_v4().to_string(), title, &app.home, String::new(), "default".into(), d.0.name.clone());
    meta.folder = folder;
    // --- someone answers later: claude starts fresh, the report file tells it what this is about
    let dir = app.data.join("reports");
    let file = dir.join(format!("{}.md", meta.id));
    if std::fs::create_dir_all(&dir).and_then(|_| std::fs::write(&file, r.text.as_bytes())).is_ok() {
        meta.note = format!("[central: this session is a report filed with central-report, nobody wrote it in a turn here. Its text is in {}, read it first, the user's message is about it.]", file.display());
    }
    let s = add_session(&app, meta);
    s.push(&app, json!({"t": "text", "text": r.text.trim_end()}));
    s.push(&app, json!({"t": "done", "ok": true, "ms": 0}));
    {
        let mut m = s.meta.lock().unwrap();
        m.end = "ok".into();
        m.unseen = true;
    }
    s.changed(&app);
    Ok(Json(s.view()))
}

#[derive(Deserialize)]
pub(crate) struct CheckReq {
    ts: u64,
    line: usize,
    src: String,
    done: bool,
}

// --- tick a "- [ ]" line of a report: the text event is rewritten (ram + file + reports/<id>.md), other devices get it as ev with the same n
pub(crate) async fn report_check(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Json(r): Json<CheckReq>) -> Res {
    d.phone()?;
    let s = app.get(&id)?;
    let ev = s.check(Some(&log::path(&app.data, &id)), r.ts, r.line, &r.src, r.done).map_err(|e| (StatusCode::CONFLICT, e))?;
    let file = app.data.join("reports").join(format!("{id}.md"));
    if let Some(t) = std::fs::read_to_string(&file).ok().and_then(|t| session::toggle(&t, r.line, &r.src, r.done)) {
        let _ = std::fs::write(&file, t);
    }
    let _ = app.tx.send(json!({"k": "ev", "sid": id, "ev": ev}).to_string());
    Ok(Json(json!({"id": id, "n": ev["n"], "ts": ev["ts"], "text": ev["text"]})))
}

#[derive(Deserialize)]
pub(crate) struct PatchReq {
    name: Option<String>,
    mode: Option<String>,
    model: Option<String>,
    folder: Option<String>,
}

pub(crate) async fn session_patch(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Json(r): Json<PatchReq>) -> Res {
    let s = app.get(&id)?;
    // --- rights and input first, nothing is changed when the answer is an error
    if let Some(m) = &r.mode {
        if !d.may_mode(m) {
            return Err((StatusCode::FORBIDDEN, "only a paired phone can do this".into()));
        }
        if !MODES.contains(&m.as_str()) {
            return Err(bad("could not switch mode"));
        }
    }
    if r.model.as_deref().is_some_and(|m| !model_ok(m) || d.guest() && local::is_local(m)) {
        return Err(bad("invalid model"));
    }
    if let Some(n) = r.name.filter(|n| !n.trim().is_empty()) {
        let mut m = s.meta.lock().unwrap();
        m.name = n.trim().chars().take(40).collect();
        m.auto_name = false;
        drop(m);
        s.changed(&app);
    }
    if let Some(f) = r.folder {
        s.meta.lock().unwrap().folder = folder_name(&f);
        s.changed(&app);
    }
    if let Some(m) = r.mode {
        if !s.set_mode(&app, &m).await {
            return Err(bad(if m == "auto" && local::is_local(&s.meta.lock().unwrap().model) { "auto mode does not work with local models" } else { "could not switch mode" }));
        }
    }
    if let Some(m) = r.model {
        if !s.set_model(&app, &m).await {
            return Err(bad(if local::is_local(&m) { "local model: wait until the turn is over and leave auto mode" } else { "could not switch model" }));
        }
    }
    Ok(Json(s.view()))
}

pub(crate) async fn session_del(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>) -> Res {
    // a guest only gets here for its own sessions (guest_may)
    if !d.guest() {
        d.phone()?;
    }
    app.get(&id)?;
    remove_session(&app, &id);
    Ok(Json(json!({"ok": true})))
}

pub(crate) fn remove_session(app: &App, id: &str) {
    let Ok(s) = app.get(id) else { return };
    let id = id.to_string();
    s.gone.store(true, std::sync::atomic::Ordering::SeqCst);
    s.stop();
    app.sessions.write().unwrap().remove(&id);
    // --- not gone for real: log + meta sit in trash/<id> for 30 days, claude can still read them
    let p = log::path(&app.data, &id);
    let bin = app.data.join("trash").join(&id);
    if std::fs::create_dir_all(&bin).is_ok() {
        let mut m = serde_json::to_value(s.meta.lock().unwrap().clone()).unwrap_or_default();
        m["deleted"] = json!(now_ms());
        let _ = std::fs::write(bin.join("meta.json"), serde_json::to_vec_pretty(&m).unwrap_or_default());
        let _ = std::fs::rename(&p, bin.join("events.jsonl"));
        let _ = std::fs::rename(log::archive(&p), bin.join("events.old.jsonl.gz"));
    }
    let _ = std::fs::remove_file(log::archive(&p));
    let _ = std::fs::remove_file(p);
    let _ = std::fs::remove_dir_all(ckpt::dir(&app.data, &id));
    // --- a guest's snapshots + uploads sit in its home, removed there by the guest
    let owner = s.meta.lock().unwrap().owner.clone();
    if !owner.is_empty() {
        let h = crate::accounts::home(&owner).to_string_lossy().to_string();
        let gone = [crate::ckpt::guest_dir(&owner, &id), crate::accounts::uploads_dir(&owner, &id)].map(|p| p.to_string_lossy().to_string());
        let _ = crate::accounts::jail_run(&owner, &h, "/usr/bin/rm", &["-rf", "--", &gone[0], &gone[1]], None);
    }
    app.save_sessions();
    let _ = app.tx.send(json!({"k": "gone", "sid": id}).to_string());
}

#[derive(Deserialize)]
pub(crate) struct MsgReq {
    #[serde(default)]
    text: String,
    #[serde(default)]
    images: Vec<Img>,
    #[serde(default)]
    files: Vec<Upload>,
}

#[derive(Deserialize)]
pub(crate) struct Upload {
    name: String,
    data: String,
}

// --- attached files land in uploads/<session>/, claude gets the paths and reads them itself
// a guest's files go to its own home, written inside its jail
pub(crate) fn save_uploads(app: &App, id: &str, owner: &str, files: Vec<Upload>) -> Result<Vec<PathBuf>, String> {
    let dir = if owner.is_empty() { app.data.join("uploads").join(id) } else { crate::accounts::uploads_dir(owner, id) };
    if owner.is_empty() {
        std::fs::create_dir_all(&dir).map_err(|e| format!("uploads: {e}"))?;
    }
    let mut out = vec![];
    for f in files {
        let raw = util::unb64(&f.data).ok_or_else(|| format!("{}: broken upload", f.name))?;
        let base = std::path::Path::new(&f.name).file_name().and_then(|n| n.to_str()).unwrap_or("");
        let mut name: String = base.chars().map(|c| if c.is_alphanumeric() || "._- ()".contains(c) { c } else { '_' }).collect();
        if name.trim_matches('.').trim().is_empty() {
            name = "file".into();
        }
        let mut p = dir.join(&name);
        let mut i = 1;
        while p.exists() {
            i += 1;
            p = dir.join(format!("{i}-{name}"));
        }
        if owner.is_empty() {
            std::fs::write(&p, raw).map_err(|e| format!("{}: {e}", f.name))?;
        } else {
            crate::accounts::upload(owner, id, &p.file_name().unwrap_or_default().to_string_lossy(), &raw).map_err(|e| format!("{}: {e}", f.name))?;
        }
        out.push(p);
    }
    Ok(out)
}

#[derive(Deserialize)]
pub(crate) struct Img {
    media_type: String,
    data: String,
}

// --- one stored picture, base64 (the app shows it in the history)
pub(crate) async fn image_get(State(app): State<Arc<App>>, _d: Dev, Path(name): Path<String>) -> Res {
    let (t, b) = imgs::load(&app.data, &name).ok_or_else(|| (StatusCode::NOT_FOUND, "no such image".to_string()))?;
    Ok(Json(json!({"media_type": t, "data": util::b64(&b)})))
}

// --- a pasted image goes to central right away, the prompt only carries its name (see imgs.rs)
pub(crate) async fn image_put(State(app): State<Arc<App>>, _d: Dev, Json(i): Json<Img>) -> Res {
    let raw = util::unb64(&i.data).ok_or_else(|| bad("broken image data"))?;
    let name = imgs::save(&app.data, &i.media_type, &raw).map_err(|e| bad(&e))?;
    Ok(Json(json!({"name": name})))
}

pub(crate) async fn session_msg(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Json(r): Json<MsgReq>) -> Res {
    if r.text.trim().is_empty() && r.images.is_empty() && r.files.is_empty() {
        return Err(bad("empty message"));
    }
    // 100 is what the model takes in one message, not a limit of ours
    if r.images.len() > 100 {
        return Err(bad("max 100 images"));
    }
    if let Some(i) = r.images.iter().find(|i| !matches!(i.media_type.as_str(), "image/png" | "image/jpeg" | "image/gif" | "image/webp")) {
        return Err(bad(&format!("unsupported image type {}", i.media_type)));
    }
    let mut imgs: Vec<(String, String)> = r.images.into_iter().map(|i| (i.media_type, i.data)).collect();
    let s = app.get(&id)?;
    if d.guest() {
        if let Some(e) = crate::accounts::over_limit(&app).await {
            return Err((StatusCode::TOO_MANY_REQUESTS, e));
        }
    }
    // --- '[Image: name]' in the text = a picture stored on paste, it goes along with the message
    let (mut text, stored) = imgs::resolve(&app.data, &r.text, imgs.len() + 1, 100usize.saturating_sub(imgs.len()));
    imgs.extend(stored.into_iter().map(|(t, b)| (t, util::b64(&b))));
    if !r.files.is_empty() {
        let owner = s.meta.lock().unwrap().owner.clone();
        let (a, i) = (app.clone(), id.clone());
        let paths = tokio::task::spawn_blocking(move || save_uploads(&a, &i, &owner, r.files)).await.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
        let list: Vec<String> = paths.iter().map(|p| format!("- {}", p.display())).collect();
        text = format!("{}\n\nAttached files:\n{}", text.trim_end(), list.join("\n")).trim_start().to_string();
    }
    // every picture also lies on central under its hash name (pasted ones already do), for the history
    let names: Vec<String> = imgs.iter().filter_map(|(t, d)| util::unb64(d).and_then(|b| imgs::save(&app.data, t, &b).ok())).collect();
    s.send_with(&app, &text, &d.0.name, &imgs, &names).await.map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
    Ok(Json(json!({"ok": true})))
}

// --- slash commands: known for this cwd, otherwise start claude and wait for its initialize
pub(crate) async fn session_cmds(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>) -> Res {
    let s = app.get(&id)?;
    let cwd = s.meta.lock().unwrap().cwd.clone();
    let known = || app.cmds.lock().unwrap().get(&cwd).cloned();
    if let Some(c) = known() {
        return Ok(Json(c));
    }
    s.ensure(&app).await.map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
    let wait = async {
        loop {
            let n = app.cmds_new.notified();
            tokio::pin!(n);
            n.as_mut().enable();
            if let Some(c) = known() {
                return c;
            }
            n.await;
        }
    };
    tokio::time::timeout(Duration::from_secs(15), wait).await.map(Json).map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "claude did not list its commands".into()))
}

#[derive(Deserialize)]
pub(crate) struct NowReq {
    q: Option<u64>,
}

pub(crate) async fn session_send_now(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>, Json(r): Json<NowReq>) -> Res {
    match app.get(&id)?.send_now(r.q).await {
        Some(how) => Ok(Json(json!({"ok": true, "send_now": how}))),
        None => Err((StatusCode::BAD_GATEWAY, "claude did not take it".into())),
    }
}

pub(crate) async fn session_unqueue(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>, Json(r): Json<NowReq>) -> Res {
    let q = r.q.ok_or_else(|| bad("no q"))?;
    match app.get(&id)?.withdraw(&app, q).await {
        Ok(text) => Ok(Json(json!({"ok": true, "text": text}))),
        Err(e) => Err((StatusCode::CONFLICT, e)),
    }
}

// --- what turn n changed, as one unified diff for the viewer
pub(crate) async fn session_diff(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Query(q): Query<HashMap<String, String>>) -> Res {
    if !d.guest() {
        d.phone()?;
    }
    let s = app.get(&id)?;
    let n: u64 = q.get("turn").and_then(|t| t.parse().ok()).ok_or_else(|| bad("no turn"))?;
    // ?to=m: turns n..=m as one (morning card)
    let to: u64 = q.get("to").and_then(|t| t.parse().ok()).unwrap_or(n).max(n);
    let cwd = PathBuf::from(s.meta.lock().unwrap().cwd.clone());
    let r = ckpt::Repo::of(&app, &s);
    let mut text = tokio::task::spawn_blocking(move || ckpt::diff(&r, &cwd, n, to)).await.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?.map_err(|e| (StatusCode::NOT_FOUND, e))?;
    let size = text.len();
    let cut = size > peek::MAX_TEXT;
    if cut {
        let mut at = peek::MAX_TEXT;
        while !text.is_char_boundary(at) {
            at -= 1;
        }
        text.truncate(at);
    }
    Ok(Json(json!({"path": "changes", "size": size, "text": text, "cut": cut, "diff": true})))
}

#[derive(Deserialize)]
pub(crate) struct UndoReq {
    n: u64,
}

// --- files back to before turn n (user message n), only while nothing runs
pub(crate) async fn session_undo(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Json(r): Json<UndoReq>) -> Res {
    if !d.guest() {
        d.phone()?;
    }
    let s = app.get(&id)?;
    let (cwd, status) = {
        let m = s.meta.lock().unwrap();
        (PathBuf::from(&m.cwd), m.status.clone())
    };
    if status != "idle" {
        return Err((StatusCode::CONFLICT, "stop the session first".into()));
    }
    // --- the message may already be cut from memory, then the note goes without it
    let said = s.log.lock().unwrap().range(r.n, r.n + 1).iter().find(|e| e["t"] == "user").map(|e| e["text"].as_str().unwrap_or("").chars().take(80).collect::<String>()).unwrap_or_default();
    let (g, c) = (ckpt::Repo::of(&app, &s), cwd.clone());
    let (changed, deleted) = tokio::task::spawn_blocking(move || ckpt::restore(&g, &c, r.n)).await.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?.map_err(|e| (StatusCode::CONFLICT, e))?;
    s.meta.lock().unwrap().note = format!("[central: the user rolled the files in {} back to how they were before the message \"{said}\" (turn {}). Everything you changed since then is gone; read files again before editing.]", cwd.display(), r.n);
    s.push(&app, json!({"t": "undo", "turn": r.n, "changed": changed, "deleted": deleted}));
    s.changed(&app);
    Ok(Json(json!({"ok": true, "changed": changed, "deleted": deleted})))
}

// --- queued message -> waits for the next reset of the 5h limit, central sends it then
pub(crate) async fn session_hold(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>, Json(r): Json<NowReq>) -> Res {
    let q = r.q.ok_or_else(|| bad("no q"))?;
    let s = app.get(&id)?;
    let known = s.meta.lock().unwrap().resume.filter(|r| !r.net).map(|r| r.at).filter(|a| *a > 0);
    let at = match known {
        Some(a) => a,
        None => resume::next_reset(&usage_get(&app, Duration::from_secs(5)).await).unwrap_or(0),
    };
    let text = s.withdraw(&app, q).await.map_err(|e| (StatusCode::CONFLICT, e))?;
    s.meta.lock().unwrap().held.push(resume::Held { text, at });
    s.changed(&app);
    Ok(Json(json!({"ok": true, "at": at})))
}

#[derive(Deserialize)]
pub(crate) struct UnholdReq {
    i: usize,
}

// --- held message back into the input
pub(crate) async fn session_unhold(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>, Json(r): Json<UnholdReq>) -> Res {
    let s = app.get(&id)?;
    let h = {
        let mut m = s.meta.lock().unwrap();
        if r.i >= m.held.len() {
            return Err((StatusCode::CONFLICT, "already sent".into()));
        }
        m.held.remove(r.i)
    };
    s.changed(&app);
    Ok(Json(json!({"ok": true, "text": h.text})))
}

// --- claude posts an async question with its own per-process token, no device needed
pub(crate) async fn ask_post(State(app): State<Arc<App>>, Path(id): Path<String>, headers: axum::http::HeaderMap, Json(b): Json<Value>) -> Res {
    let s = app.get(&id)?;
    let tok = bearer(&headers).unwrap_or("");
    let want = s.ask_token.lock().unwrap().clone();
    if want.is_empty() || !same(&want, tok) {
        return Err((StatusCode::UNAUTHORIZED, "wrong ask token".into()));
    }
    let qs = b["questions"].as_array().filter(|q| !q.is_empty() && q.len() <= 4 && q.iter().all(|x| x["question"].is_string()))
        .ok_or_else(|| bad("questions: 1-4 items, each with a 'question' string, like AskUserQuestion"))?;
    let aid = s.ask_async(&app, json!(qs));
    Ok(Json(json!({"id": aid, "open": s.meta.lock().unwrap().asks.len(), "note": "keep working, the answer arrives later as a user message"})))
}

#[derive(Deserialize)]
pub(crate) struct AsyncAns {
    answers: Option<Value>,
}

pub(crate) async fn ask_answer(State(app): State<Arc<App>>, d: Dev, Path((id, aid)): Path<(String, String)>, Json(r): Json<AsyncAns>) -> Res {
    if !d.guest() {
        d.phone()?;
    }
    let s = app.get(&id)?;
    s.answer_async(&app, &aid, r.answers, &d.0.name).await.map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
    Ok(Json(json!({"ok": true})))
}

pub(crate) async fn session_interrupt(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>) -> Res {
    Ok(Json(json!({"ok": app.get(&id)?.interrupt().await})))
}

#[derive(Deserialize)]
pub(crate) struct AnsReq {
    rid: String,
    allow: bool,
    #[serde(default)]
    always: bool,
    answers: Option<Value>,
    message: Option<String>,
}

pub(crate) async fn session_answer(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Json(r): Json<AnsReq>) -> Res {
    if !d.guest() {
        d.phone()?;
    }
    let s = app.get(&id)?;
    if !s.answer(&app, &r.rid, r.allow, r.always, r.answers, r.message).await {
        return Err((StatusCode::NOT_FOUND, "request is gone".into()));
    }
    Ok(Json(json!({"ok": true})))
}

pub(crate) async fn session_events(State(app): State<Arc<App>>, _d: Dev, Path(id): Path<String>, Query(q): Query<HashMap<String, String>>) -> Res {
    let s = app.get(&id)?;
    let num = |k: &str| q.get(k).and_then(|a| a.parse::<u64>().ok());
    let (base, total) = {
        let l = s.log.lock().unwrap();
        (l.base, l.next())
    };
    let (from, to) = match (num("after"), num("before")) {
        (Some(a), _) => ((a + 1).min(total), total),
        (None, b) => {
            let to = b.unwrap_or(total).min(total);
            (to.saturating_sub(num("limit").unwrap_or(300).min(5000)), to)
        }
    };
    // --- older than the ram window (app was away for long, or pages back): from the jsonl
    let mut ev = if from < base {
        let p = log::path(&app.data, &id);
        let end = to.min(base);
        tokio::task::spawn_blocking(move || log::older(&p, from, end)).await.unwrap_or_default()
    } else {
        vec![]
    };
    // window may have moved meanwhile: only what follows on without a hole
    let start = ev.last().and_then(|e| e["n"].as_u64()).map(|n| n + 1).unwrap_or(from);
    if ev.is_empty() || start >= base {
        ev.extend(s.log.lock().unwrap().range(start, to).iter().cloned());
    }
    let from = ev.first().and_then(|e| e["n"].as_u64()).unwrap_or(to);
    let pend: Vec<Value> = s.pending.lock().unwrap().iter().map(|a| a["rid"].clone()).collect();
    Ok(Json(json!({"events": ev, "total": total, "from": from, "pending": pend, "session": s.view()})))
}

// --- one file from the session folder, for tapping a path in the transcript
pub(crate) async fn session_file(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Query(q): Query<HashMap<String, String>>) -> Res {
    if !d.guest() {
        d.phone()?;
    }
    let (cwd, owner) = app.get(&id).map(|s| { let m = s.meta.lock().unwrap(); (m.cwd.clone(), m.owner.clone()) })?;
    let rel = q.get("path").filter(|p| !p.trim().is_empty()).ok_or_else(|| bad("no path"))?.clone();
    let r = tokio::task::spawn_blocking(move || if owner.is_empty() { peek::read_any(&cwd, &rel) } else { crate::accounts::peek(&owner, &cwd, &rel, false) }).await.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    r.map(Json).map_err(|(c, e)| (StatusCode::from_u16(c).unwrap_or(StatusCode::BAD_REQUEST), e))
}

// --- same file as bytes, download only (never rendered on central's origin)
pub(crate) async fn session_file_raw(State(app): State<Arc<App>>, d: Dev, Path(id): Path<String>, Query(q): Query<HashMap<String, String>>) -> Result<axum::response::Response, (StatusCode, String)> {
    use axum::http::header;
    use axum::response::IntoResponse;
    if !d.guest() {
        d.phone()?;
    }
    let (cwd, owner) = app.get(&id).map(|s| { let m = s.meta.lock().unwrap(); (m.cwd.clone(), m.owner.clone()) })?;
    let rel = q.get("path").filter(|p| !p.trim().is_empty()).ok_or_else(|| bad("no path"))?.clone();
    let r = tokio::task::spawn_blocking(move || if owner.is_empty() { peek::raw_any(&cwd, &rel) } else {
        crate::accounts::peek(&owner, &cwd, &rel, true).and_then(|v| Ok((v["name"].as_str().unwrap_or("file").to_string(), util::unb64(v["data"].as_str().unwrap_or("")).ok_or((500, "broken file".to_string()))?)))
    }).await.map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let (name, b) = r.map_err(|(c, e)| (StatusCode::from_u16(c).unwrap_or(StatusCode::BAD_REQUEST), e))?;
    let enc: String = name.bytes().map(|c| if c.is_ascii_alphanumeric() || b".-_".contains(&c) { (c as char).to_string() } else { format!("%{c:02X}") }).collect();
    Ok((
        [
            (header::CONTENT_TYPE, "application/octet-stream".to_string()),
            (header::CONTENT_DISPOSITION, format!("attachment; filename*=UTF-8''{enc}")),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff".to_string()),
            (header::CACHE_CONTROL, "no-store".to_string()),
        ],
        b,
    )
        .into_response())
}

// --- deleted sessions: gone from trash/ after 30 days, checked every 6 h
pub(crate) const TRASH_KEEP: u64 = 30 * 86_400_000;
pub(crate) async fn trash_loop(app: Arc<App>) {
    loop {
        let cut = now_ms().saturating_sub(TRASH_KEEP);
        for e in std::fs::read_dir(app.data.join("trash")).into_iter().flatten().flatten() {
            let m: Value = std::fs::read(e.path().join("meta.json")).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
            let at = m["deleted"].as_u64().unwrap_or(0);
            if at > 0 && at < cut || at == 0 && e.metadata().and_then(|x| x.modified()).is_ok_and(|t| t.elapsed().unwrap_or_default().as_millis() as u64 > TRASH_KEEP) {
                let _ = std::fs::remove_dir_all(e.path());
            }
        }
        tokio::time::sleep(Duration::from_secs(6 * 3600)).await;
    }
}

// --- folder picker for new sessions
pub(crate) async fn dirs(State(app): State<Arc<App>>, d: Dev, Query(q): Query<HashMap<String, String>>) -> Res {
    let home = if d.guest() { crate::accounts::home(&d.0.account) } else { app.home.clone() };
    let q = q.get("path").map(String::as_str).unwrap_or("");
    let p = if d.guest() {
        if q.is_empty() || q == "~" { home.clone() } else if let Some(r) = q.strip_prefix("~/") { home.join(r) } else { PathBuf::from(q) }
    } else {
        resolve(&app, q)
    };
    // --- root lists every folder of the box, a bridge only gets the home, a guest its own home
    let inside = p.canonicalize().ok().zip(home.canonicalize().ok()).is_some_and(|(p, h)| p.starts_with(h));
    if d.guest() && !inside {
        return Err((StatusCode::FORBIDDEN, "only inside your home".into()));
    }
    // --- a guest lists what it was checked for, not where a symlink might point by now
    let p = if d.guest() { p.canonicalize().map_err(|e| bad(&e.to_string()))? } else { p };
    if d.0.role != "phone" && !inside {
        return Err((StatusCode::FORBIDDEN, "only a paired phone can do this".into()));
    }
    let mut v: Vec<String> = std::fs::read_dir(&p)
        .map_err(|e| bad(&e.to_string()))?
        .flatten()
        .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
        .map(|e| e.file_name().to_string_lossy().to_string())
        .filter(|n| !n.starts_with('.'))
        .collect();
    v.sort_by_key(|s| s.to_lowercase());
    Ok(Json(json!({"path": p, "parent": p.parent(), "dirs": v})))
}

// --- sessions the daemon cut off (update, crash, reboot): mid-turn, or idle with background agents.
// they owe a continue (Meta.revive, sent by resume::tick), so a second restart before it went out keeps it
pub(crate) fn restore(app: &Arc<App>) {
    let now = now_ms();
    for mut m in app.read::<Vec<Meta>>("sessions.json").unwrap_or_default() {
        // rows still "running" from a process that is gone; old ones are leftovers, nobody waits on them anymore
        let dead: Vec<(String, bool)> = m.agents.iter().filter(|a| a["status"] == "running" && now.saturating_sub(a["start"].as_u64().unwrap_or(0)) < 6 * 3_600_000).map(|a| (session::agent_label(a), a["kind"] == "shell")).collect();
        let status = std::mem::replace(&mut m.status, "idle".into());
        // --- one pass over the whole file: what was still open when the daemon stopped
        let (mut asks, mut done, mut aqs, mut aq_done, mut queued, mut out) = (vec![], HashSet::new(), vec![], HashSet::new(), vec![], HashSet::new());
        let (ev, lines) = log::read(&log::path(&app.data, &m.id), log::MEM_KEEP, |e| match e["t"].as_str().unwrap_or("") {
            "ask" => asks.push(e["rid"].clone()),
            "ask_done" => {
                done.insert(e["rid"].to_string());
            }
            "aq" => aqs.push(e.clone()),
            "aq_done" => {
                aq_done.insert(e["aid"].to_string());
            }
            "user" if e["queued"] == true => queued.push((e["n"].clone(), e["text"].as_str().unwrap_or("").to_string())),
            "dequeue" => {
                out.insert(e["q"].as_u64());
            }
            _ => {}
        });
        // asks that were open when the daemon stopped can never be answered
        let open: Vec<Value> = asks.into_iter().filter(|r| !done.contains(&r.to_string())).collect();
        // queued messages from before the stop: claude already had them, the queue itself is gone
        let held: Vec<(Value, String)> = queued.into_iter().filter(|(n, _)| !out.contains(&n.as_u64())).collect();
        if let Some(r) = resume::Revive::on_start(&status, m.resume.is_some(), &dead, held.iter().map(|(_, t)| t.clone()).filter(|t| !t.trim().is_empty()).collect()) {
            m.revive = Some(resume::Revive::merge(m.revive.take(), r));
        }
        // async questions stay, the answer goes to the resumed claude (older sessions.json has no asks yet)
        m.asks.retain(|a| !aq_done.contains(&a["aid"].to_string()));
        for q in aqs.into_iter().filter(|q| !aq_done.contains(&q["aid"].to_string())) {
            if !m.asks.iter().any(|a| a["aid"] == q["aid"]) {
                m.asks.push(q);
            }
        }
        let s = Session::new(m, ev, lines, Some(&app.data), false);
        for rid in open {
            s.push(app, json!({"t": "ask_done", "rid": rid, "allow": false, "why": "cancelled"}));
        }
        for (n, _) in held {
            s.push(app, json!({"t": "dequeue", "q": n, "stale": true}));
        }
        app.sessions.write().unwrap().insert(s.id(), s);
    }
}
