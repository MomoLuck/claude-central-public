// --- app outages from apps.rs -> alerts (they ignore quiet hours) and, if the app wants it, a fix session
use crate::{apps::Outage, session::Meta, App};
use std::sync::Arc;

pub async fn run(app: Arc<App>, mut rx: tokio::sync::mpsc::UnboundedReceiver<Outage>) {
    // the first checks run right at start, give the phones time to reconnect (no replay for alerts)
    tokio::time::sleep(std::time::Duration::from_secs(15)).await;
    while let Some(o) = rx.recv().await {
        match o {
            Outage::Down { id, name, note } => match autofix(&app, &id, &name) {
                Some((sid, sname, peers)) => {
                    crate::alert_open(&app, &sid, "", "down", &name, &format!("{name} down — {note} — fixing in session '{sname}'"));
                    // the ones already at work hear about the new outage, same time = maybe same cause
                    let text = format!("[central: {name} went down too at {} ({note}), fix session '{sname}' is on it. Same time often means same cause (shared proxy, DNS, network). Don't both change shared things. If you find a shared cause, say it plainly in your final message: central passes it to the other fix sessions.]", hhmm(crate::now_ms()));
                    tell(&app, peers, text);
                }
                None => crate::alert_open(&app, "", &format!("/apps/{id}"), "down", &name, &format!("{name} down — {note}")),
            },
            Outage::Fixed { sid, name, verdict } => {
                let peers = app.list().into_iter().filter(|s| s.id() != sid && busy_fix(s)).collect();
                let v = if verdict.is_empty() { "no verdict".to_string() } else { verdict };
                tell(&app, peers, format!("[central: fix session '{name}' ended: {v}]"));
            }
            Outage::Back { id, name, after } => {
                crate::alert_open(&app, "", &format!("/apps/{id}"), "up", &name, &format!("{name} back after {}", crate::apps::span(after)));
                if let Some(s) = fixing(&app, &id) {
                    let (app, text) = (app.clone(), format!("[central: {name} is up again. Verify with the adapter status and stop.]"));
                    tokio::spawn(async move {
                        if let Err(e) = s.send(&app, &text, "central").await {
                            eprintln!("autofix {id}: {e}");
                        }
                    });
                }
            }
        }
    }
}

// --- a fix session of this app that is still at work
fn fixing(app: &App, id: &str) -> Option<Arc<crate::session::Session>> {
    app.list().into_iter().find(|s| {
        let m = s.meta.lock().unwrap();
        m.fix == id && m.status != "idle"
    })
}

fn busy_fix(s: &crate::session::Session) -> bool {
    let m = s.meta.lock().unwrap();
    !m.fix.is_empty() && m.status != "idle"
}

// --- one message to each session, in the background
fn tell(app: &Arc<App>, to: Vec<Arc<crate::session::Session>>, text: String) {
    for s in to {
        let (app, text) = (app.clone(), text.clone());
        tokio::spawn(async move {
            if let Err(e) = s.send(&app, &text, "central").await {
                eprintln!("autofix relay {}: {e}", s.id());
            }
        });
    }
}

// --- what else is broken right now: fix sessions at work, fixes that ended in the last 30 min, other apps down
fn others(app: &App, id: &str) -> (String, Vec<Arc<crate::session::Session>>) {
    let now = crate::now_ms();
    let (mut lines, mut peers) = (vec![], vec![]);
    for s in app.list() {
        let (fix, auto, status, name, updated) = {
            let m = s.meta.lock().unwrap();
            (m.fix.clone(), m.autofix, m.status.clone(), m.name.clone(), m.updated)
        };
        if !fix.is_empty() && status != "idle" {
            if fix != id {
                lines.push(format!("- fix session '{name}' is working on {fix} right now"));
                peers.push(s);
            }
        } else if auto && now.saturating_sub(updated) < 30 * 60_000 {
            let v = s.last_line();
            lines.push(format!("- fix session '{name}' ended {} ago: {}", crate::apps::span(now.saturating_sub(updated)), if v.is_empty() { "no verdict" } else { &v }));
        }
    }
    for (oid, a) in app.apps.list.lock().unwrap().iter() {
        let g = a.lock().unwrap();
        if oid != id && crate::apps::state(&g) == "down" {
            lines.push(format!("- {} is down too: {}", g.cfg.name, crate::apps::note_text(&g.last)));
        }
    }
    if lines.is_empty() {
        return (String::new(), peers);
    }
    let text = format!("Other outages right now:\n{}\nSame time often means same cause (shared proxy, DNS, network): check that first. Don't change shared things another fix session may be changing. Central passes your final message to the fix sessions still at work and tells you when theirs end. If the root cause is shared, say so plainly, e.g. \"root cause proxy1, not us\".\n\n", lines.join("\n"));
    (text, peers)
}

// --- opt-in per app, one per outage, never two at once (no pause: it can break again for another reason). the prompt is sent in the background
fn autofix(app: &Arc<App>, id: &str, name: &str) -> Option<(String, String, Vec<Arc<crate::session::Session>>)> {
    let a = app.apps.get(id)?;
    let (on, hint, cool, last) = {
        let g = a.lock().unwrap();
        (g.cfg.autofix, g.cfg.autofix_hint.clone(), g.cfg.autofix_cooldown_min, g.alerted.fix_at)
    };
    let now = crate::now_ms();
    if !on || (cool > 0 && now.saturating_sub(last) < cool * 60_000) || fixing(app, id).is_some() {
        return None;
    }
    let (ctx, peers) = others(app, id);
    let sname: String = format!("{name} {} {}", ddmm(now), hhmm(now)).chars().take(40).collect();
    let (a2, id2) = (app.clone(), id.to_string());
    let s = solo(app, &sname, "", id, "central", async move {
        match a2.apps.gather(&id2).await {
            Ok(f) => crate::apps::fix_prompt(&f, &hint, &ctx),
            Err(e) => format!("The app \"{id2}\" is down ({e}). Bring it back online. Work autonomously, no questions. Follow CLAUDE.md."),
        }
    });
    app.apps.set_fix(id, now, &s.id());
    app.apps.log_event(id, serde_json::json!({"k": "fix", "text": format!("fix session '{sname}' started"), "sid": s.id()}));
    Some((s.id(), sname, peers))
}

// --- visible session central starts on its own: auto mode, questions denied, first message sent in the background.
// fix = app id for an autofix, empty for other jobs (review, new app)
pub fn solo(app: &Arc<App>, name: &str, model: &str, fix: &str, origin: &str, text: impl std::future::Future<Output = String> + Send + 'static) -> Arc<crate::session::Session> {
    let mut meta = Meta::new(uuid::Uuid::new_v4().to_string(), name.chars().take(40).collect(), &app.home, model.into(), "auto".into(), origin.into());
    meta.fix = fix.into();
    meta.solo = fix.is_empty();
    meta.autofix = !fix.is_empty();
    if meta.autofix {
        meta.folder = "auto-fixes".into();
    }
    let s = crate::add_session(app, meta);
    let (app, s2) = (app.clone(), s.clone());
    tokio::spawn(async move {
        let text = text.await;
        if let Err(e) = s2.send(&app, &text, "central").await {
            eprintln!("session {}: {e}", s2.id());
        }
    });
    s
}

// --- local time of the box, for the session name
use crate::util::local_tm as local;

pub fn hhmm(ms: u64) -> String {
    let tm = local(ms);
    format!("{:02}:{:02}", tm.tm_hour, tm.tm_min)
}

// --- "04.12.", names of central's own sessions: <thema> <dd.mm.> [hh:mm]
pub fn ddmm(ms: u64) -> String {
    let tm = local(ms);
    format!("{:02}.{:02}.", tm.tm_mday, tm.tm_mon + 1)
}

// --- catch-up to the phone: None = not an app alert
pub fn still(app: &App, open: &str, what: &str) -> Option<bool> {
    if !matches!(what, "down" | "up" | "fix") {
        return None;
    }
    let Some(a) = open.strip_prefix("/apps/").and_then(|id| app.apps.get(id)) else { return Some(true) };
    let st = crate::apps::state(&a.lock().unwrap());
    Some(match what {
        "down" => st != "up",
        "up" => st != "down",
        _ => true,
    })
}
