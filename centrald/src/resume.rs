// --- usage limit: a turn that died on it gets a "continue" as soon as the limit is back
use crate::{now_ms, session::Session, App};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{sync::Arc, time::Duration};

pub const TEXT: &str = "continue — the usage limit has reset";

// --- lives in Meta, so it survives a centrald restart. at = reset in ms, 0 = not known yet
#[derive(Clone, Copy, Serialize, Deserialize, PartialEq, Debug)]
pub struct Resume {
    pub at: u64,
    // the turn died on the network, not the limit: net.rs sends its own continue
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub net: bool,
}

// --- queued message the user moved to "at reset", sent by central once the limit is back
#[derive(Clone, Serialize, Deserialize, PartialEq, Debug)]
pub struct Held {
    pub text: String,
    pub at: u64,
}

// --- one stream-json line says the limit was hit -> reset time in ms (0 = unknown)
pub fn hit(v: &Value) -> Option<u64> {
    let info = &v["rate_limit_info"];
    if info["status"] == "rejected" {
        return Some(info["resetsAt"].as_u64().map_or(0, |s| s * 1000));
    }
    if v["type"] == "assistant" && v["error"] == "rate_limit" {
        return Some(0);
    }
    if v["type"] == "result" && v["is_error"] == true {
        let t = v["result"].as_str().unwrap_or("").to_lowercase();
        if t.contains("limit") && (t.contains("hit your") || t.contains("usage limit") || t.contains("rate_limit")) {
            return Some(0);
        }
    }
    None
}

pub fn reset_ms(l: &Value) -> Option<u64> {
    l["resets_at"].as_u64().map(|s| if s < 1 << 40 { s * 1000 } else { s }).or_else(|| crate::tokens::ms(l["resets_at"].as_str()?))
}

// --- None = usage unknown. back = session limit under 90 % and the week not used up
pub fn back(u: &Value) -> Option<bool> {
    let ls = u["limits"].as_array()?;
    let pct = |k: &str| ls.iter().find(|l| l["kind"] == k).and_then(|l| l["percent"].as_f64());
    Some(pct("session").unwrap_or(0.0) < 90.0 && pct("weekly_all").unwrap_or(0.0) < 100.0)
}

// --- reset of the session limit from usage, to show a time when claude did not tell one
pub fn next_reset(u: &Value) -> Option<u64> {
    u["limits"].as_array()?.iter().find(|l| l["kind"] == "session").and_then(reset_ms)
}

pub async fn run(app: Arc<App>) {
    // first look soon after start: sessions cut off by the restart should not wait half a minute
    tokio::time::sleep(Duration::from_secs(8)).await;
    loop {
        tick(&app).await;
        crate::quiet::flush(&app);
        tokio::time::sleep(Duration::from_secs(30)).await;
        // --- usage samples for the pace while something runs, also with the app closed
        if app.list().iter().any(|s| s.meta.lock().unwrap().status != "idle") {
            let u = crate::usage_get(&app, Duration::ZERO).await;
            handoff(&app, &u).await;
        }
    }
}

// --- central owes a session a continue: daemon restart mid-turn, claude died or hung.
// lives in Meta so a second restart before it went out does not forget it
#[derive(Clone, Serialize, Deserialize, PartialEq, Debug, Default)]
pub struct Revive {
    pub why: String,
    // not before (ms), gives a crash loop or a fresh start a moment
    pub at: u64,
    // subagents / background shells that died with the process
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub agents: Vec<String>,
    // queued user messages claude never took (not replayed back)
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub msgs: Vec<String>,
    // claude died / hung (not a restart of central): counts towards MAX_REVIVES
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub crash: bool,
}

// at = LATER: nothing to continue on its own (only background shells died), the note waits for the next message
pub const LATER: u64 = u64::MAX;

// continues in a row without claude finishing a turn, then central stops and tells the user
pub const MAX_REVIVES: u64 = 3;

pub const RESTART: &str = "central was restarted in the middle of your turn (update, crash or reboot)";
pub const RESTART_BG: &str = "central was restarted while your background agents were running (update, crash or reboot)";

impl Revive {
    // --- a second cause before the first went out: both reasons, all agents and messages
    pub fn merge(old: Option<Revive>, new: Revive) -> Revive {
        let Some(mut o) = old else { return new };
        if !o.why.contains(&new.why) {
            o.why = format!("{}; then {}", o.why, new.why);
        }
        for a in new.agents {
            if !o.agents.contains(&a) {
                o.agents.push(a);
            }
        }
        o.msgs.extend(new.msgs);
        o.at = match (o.at, new.at) {
            (LATER, b) => b,
            (a, LATER) => a,
            (a, b) => a.max(b),
        };
        o.crash |= new.crash;
        o
    }

    // --- after a restart of central, from what sessions.json says. dead = running rows (subagents + shells),
    // msgs = queued messages claude never took. only background shells gone from an idle session: no turn of its own
    pub fn on_start(status: &str, limited: bool, dead: &[(String, bool)], msgs: Vec<String>) -> Option<Revive> {
        let mid = status == "running" || status == "waiting";
        let agents = dead.iter().any(|(_, shell)| !shell);
        if limited || (!mid && dead.is_empty() && msgs.is_empty()) {
            return None;
        }
        let at = if mid || agents || !msgs.is_empty() { 0 } else { LATER };
        Some(Revive { why: (if mid { RESTART } else { RESTART_BG }).into(), at, agents: dead.iter().map(|(l, _)| l.clone()).collect(), msgs, crash: false })
    }

    // --- what claude gets, alone as a continue or in front of the user's next message
    pub fn text(&self, alone: bool) -> String {
        let mut t = format!("[central: {}.", self.why);
        if alone {
            t.push_str(" Pick up where you left off.");
        }
        if !self.agents.is_empty() {
            t.push_str(" These subagents / background shells were still running and are gone now, their results will never arrive, do not wait for them. Start them again if you still need them:");
            for a in &self.agents {
                t.push_str(&format!("\n- {a}"));
            }
            t.push('\n');
        } else {
            t.push_str(" Background shells and subagents from before are gone: start them again if you still need them.");
        }
        if !self.msgs.is_empty() {
            t.push_str("\nThe user sent these messages while you were working, they were still queued and most likely never reached you (skip any you already see above):");
            for m in &self.msgs {
                t.push_str(&format!("\n---\n{m}"));
            }
            t.push_str("\n---\n");
        }
        t.push(']');
        if alone {
            t.insert_str(0, "continue — ");
        }
        t
    }
}

// --- due revives go out one per tick; after MAX_REVIVES in a row without a finished turn: stop + tell the user
async fn revive(app: &Arc<App>, now: u64) {
    for s in app.list() {
        let r = {
            let mut m = s.meta.lock().unwrap();
            let due = m.revive.as_ref().is_some_and(|r| r.at <= now) && m.status == "idle" && m.resume.is_none();
            if !due {
                continue;
            }
            let crash = m.revive.as_ref().is_some_and(|r| r.crash);
            if crash && m.revives >= MAX_REVIVES {
                m.revive = None;
                Err(m.name.clone())
            } else {
                if crash {
                    m.revives += 1;
                }
                Ok(m.revive.take().unwrap())
            }
        };
        match r {
            Err(name) => {
                let text = format!("claude died {MAX_REVIVES} times in a row, central stopped continuing. Send a message to carry on.");
                s.push(app, serde_json::json!({"t": "error", "text": text}));
                s.changed(app);
                crate::alert(app, &s.id(), "done", &name, &text);
            }
            Ok(r) => {
                if let Err(e) = s.send(app, &r.text(true), "central").await {
                    eprintln!("revive {}: {e}", s.id());
                    let mut m = s.meta.lock().unwrap();
                    m.revive = Some(Revive::merge(m.revive.take(), Revive { at: now + 60_000, ..r }));
                }
            }
        }
    }
}

// --- pace says the 5h limit is gone in < 5 min -> (reset of that window, minutes left)
pub fn handoff_due(u: &Value, now: u64) -> Option<(u64, u64)> {
    let l = u["limits"].as_array()?.iter().find(|l| l["kind"] == "session")?;
    let (pace, reset) = (l["pace"].as_u64()?, reset_ms(l)?);
    (pace > now && pace - now < 5 * 60_000).then(|| (reset, (pace - now) / 60_000 + 1))
}

// --- running turns get one note per window: write down where you are before the limit cuts you off
async fn handoff(app: &Arc<App>, u: &Value) {
    let Some((reset, left)) = handoff_due(u, now_ms()) else { return };
    let text = format!("[central: at the current pace the 5h usage limit runs out in about {left} min. Before that, write a short HANDOFF.md in the session folder: what you are doing, the current state, the next steps. Keep it brief, then carry on. Once the limit resets you get a continue.]");
    for s in app.list() {
        let go = {
            let mut m = s.meta.lock().unwrap();
            let go = m.status == "running" && m.handoff != reset;
            if go {
                m.handoff = reset;
            }
            go
        };
        if go {
            if let Err(e) = s.send(app, &text, "central").await {
                eprintln!("handoff {}: {e}", s.id());
            }
        }
    }
}

async fn tick(app: &Arc<App>) {
    let now = now_ms();
    revive(app, now).await;
    // --- (session, reset, auto continue or the first held message)
    let due: Vec<(Arc<Session>, u64, bool)> = app.list().into_iter().filter_map(|s| {
        let (r, h) = {
            let m = s.meta.lock().unwrap();
            (m.resume, m.held.first().map(|h| h.at))
        };
        match (r, h) {
            (Some(r), _) if !r.net && r.at <= now => Some((s, r.at, true)),
            (_, Some(at)) if at <= now => Some((s, at, false)),
            _ => None,
        }
    }).collect();
    if due.is_empty() {
        return;
    }
    let u = crate::usage_get(app, Duration::from_secs(25)).await;
    let ok = if u["error"].is_null() { back(&u) } else { None };
    for (s, at, auto) in due {
        // --- no usage: trust the reset time claude gave, with 2 min slack
        if !ok.unwrap_or(at != 0 && now > at + 120_000) {
            if let Some(r) = next_reset(&u).filter(|r| at == 0 && *r > now) {
                let mut m = s.meta.lock().unwrap();
                match (auto, m.held.first_mut()) {
                    (true, _) => m.resume = Some(Resume { at: r, net: false }),
                    (false, Some(h)) => h.at = r,
                    _ => {}
                }
                drop(m);
                s.changed(app);
            }
            continue;
        }
        if s.meta.lock().unwrap().status != "idle" {
            continue;
        }
        // --- one message per tick and session; a failed start puts it back for the next tick
        let r = if auto {
            s.send(app, TEXT, "central").await.inspect_err(|_| s.meta.lock().unwrap().resume = Some(Resume { at, net: false }))
        } else {
            let Some(h) = ({
                let mut m = s.meta.lock().unwrap();
                (!m.held.is_empty()).then(|| m.held.remove(0))
            }) else { continue };
            let r = s.send(app, &h.text, "central").await;
            if r.is_err() {
                s.meta.lock().unwrap().held.insert(0, h);
            }
            r
        };
        if let Err(e) = r {
            s.changed(app);
            eprintln!("resume {}: {e}", s.id());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn spots_the_limit() {
        assert_eq!(hit(&json!({"type": "rate_limit_event", "rate_limit_info": {"status": "rejected", "resetsAt": 1795323600}})), Some(1795323600000));
        assert_eq!(hit(&json!({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed_warning", "resetsAt": 1}})), None);
        assert_eq!(hit(&json!({"type": "assistant", "error": "rate_limit", "message": {}})), Some(0));
        assert_eq!(hit(&json!({"type": "result", "is_error": true, "result": "You've hit your 5-hour limit · resets 6am (Europe/Vienna)"})), Some(0));
        assert_eq!(hit(&json!({"type": "result", "is_error": true, "result": "interrupted"})), None);
        assert_eq!(hit(&json!({"type": "result", "is_error": false, "result": "fixed the rate limit hit your code had"})), None);
    }

    #[test]
    fn revive_note() {
        let r = Revive { why: RESTART.into(), at: 0, agents: vec!["agent: fix tests".into()], msgs: vec!["also check X".into()], crash: false };
        let t = r.text(true);
        assert!(t.starts_with("continue — [central: central was restarted"));
        assert!(t.contains("- agent: fix tests") && t.contains("do not wait for them") && t.contains("also check X"));
        assert!(!r.text(false).starts_with("continue") && !r.text(false).contains("Pick up"));
        let plain = Revive { why: "x".into(), ..Default::default() }.text(true);
        assert!(plain.contains("start them again if you still need them") && !plain.contains("queued"));
    }

    #[test]
    fn revive_merge_keeps_both() {
        let a = Revive { why: RESTART_BG.into(), at: 5, agents: vec!["agent: a".into()], msgs: vec![], crash: false };
        let b = Revive { why: "claude died".into(), at: 9, agents: vec!["agent: a".into(), "shell: b".into()], msgs: vec!["m".into()], crash: true };
        let m = Revive::merge(Some(a), b.clone());
        assert_eq!(m.agents, vec!["agent: a", "shell: b"]);
        assert_eq!(m.msgs, vec!["m"]);
        assert_eq!(m.at, 9);
        assert!(m.why.contains(RESTART_BG) && m.why.contains("claude died"));
        assert!(m.crash);
        assert_eq!(Revive::merge(None, b.clone()), b);
        // a waiting note does not hold back a due one
        let later = Revive { at: LATER, ..Default::default() };
        assert_eq!(Revive::merge(Some(later.clone()), Revive { at: 7, ..Default::default() }).at, 7);
        assert_eq!(Revive::merge(Some(Revive { at: 7, ..Default::default() }), later).at, 7);
        // saved by an older daemon without the field: still loads
        let old: crate::session::Meta = serde_json::from_value(json!({"id": "x", "name": "n", "cwd": "/", "mode": "default", "created": 1, "updated": 1})).unwrap();
        assert!(old.revive.is_none() && old.revives == 0);
    }

    #[test]
    fn what_a_restart_wakes() {
        let agent = ("general-purpose: research".to_string(), false);
        let shell = ("shell: npm run dev".to_string(), true);
        // idle, nothing ran: nothing
        assert_eq!(Revive::on_start("idle", false, &[], vec![]), None);
        // mid turn: continue now
        assert_eq!(Revive::on_start("running", false, &[], vec![]).unwrap().at, 0);
        assert_eq!(Revive::on_start("waiting", false, &[], vec![]).unwrap().why, RESTART);
        // the usage limit continues it already
        assert_eq!(Revive::on_start("running", true, std::slice::from_ref(&agent), vec![]), None);
        // idle, a subagent was running (the parent waits for it): continue now
        let r = Revive::on_start("idle", false, &[agent.clone(), shell.clone()], vec![]).unwrap();
        assert_eq!((r.at, r.why.as_str(), r.agents.len()), (0, RESTART_BG, 2));
        // idle with only a dev server shell: no turn, the note waits for the next message
        assert_eq!(Revive::on_start("idle", false, &[shell], vec![]).unwrap().at, LATER);
        // never a crash: restarts do not count towards MAX_REVIVES
        assert!(!Revive::on_start("running", false, &[agent], vec!["m".into()]).unwrap().crash);
    }

    #[test]
    fn handoff_only_close_to_the_end() {
        let now = 1_795_000_000_000u64;
        let u = |pace: u64| json!({"limits": [{"kind": "session", "percent": 95, "resets_at": now + 3_600_000, "pace": pace}]});
        assert_eq!(handoff_due(&u(now + 4 * 60_000), now), Some((now + 3_600_000, 5)));
        assert_eq!(handoff_due(&u(now + 6 * 60_000), now), None);
        assert_eq!(handoff_due(&u(now - 1), now), None);
        assert_eq!(handoff_due(&json!({"limits": [{"kind": "session", "percent": 95}]}), now), None);
    }

    #[test]
    fn limit_back() {
        let u = |s: f64, w: f64| json!({"limits": [{"kind": "session", "percent": s, "resets_at": "2026-11-22T05:00:00.000Z"}, {"kind": "weekly_all", "percent": w}]});
        assert_eq!(back(&u(100.0, 40.0)), Some(false));
        assert_eq!(back(&u(3.0, 40.0)), Some(true));
        assert_eq!(back(&u(3.0, 100.0)), Some(false));
        assert_eq!(back(&json!({"error": "x"})), None);
        assert_eq!(next_reset(&u(1.0, 1.0)), Some(1795323600000));
    }
}
