// --- notifications: who gets one, and proof it arrived.
// every alert goes into an outbox per device. the feed sends it, then a ws ping; the pong (browser, okhttp and
// dart answer pings by themselves, also in a throttled tab) is the ack. not acked = the device never had it:
// replayed when it connects again. an active pc that does not ack within ACK_WAIT (asleep, socket half dead)
// loses it to the phone right away; the old rule stays on top: pc got it but nobody touched it for 5 min -> phone
use crate::{now_ms, outage, App};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::Duration,
};

// presence ping from a pc tab, input on it
pub const PC_OPEN: u64 = 90_000;
pub const PC_IDLE: u64 = 300_000;
// a pc counts only with a socket that answered lately (server pings every 25 s)
pub const LIVE: u64 = 40_000;
// a socket without anything from the other side for this long is dead (sleeping pc, lost wifi)
pub const DEAD: u64 = 70_000;
// an active pc has this long to ack, then the phone gets it
pub const ACK_WAIT: u64 = 10_000;
// replay on reconnect only this far back
pub const KEEP: u64 = 12 * 3_600_000;
// sent this often without an ack: given up (a client that never acks must not buzz on every reconnect)
pub const TRIES: u32 = 3;

#[derive(Clone, Serialize, Deserialize, PartialEq, Debug)]
pub struct Out {
    pub id: u64,
    pub dev: String,
    pub sid: String,
    #[serde(default)]
    pub open: String,
    pub what: String,
    pub title: String,
    pub text: String,
    pub at: u64,
    // went to an active pc: no ack in ACK_WAIT -> phone
    #[serde(default)]
    pub pc: bool,
    // times it went out on a socket
    #[serde(default)]
    pub tries: u32,
}

#[derive(Clone, Serialize, Deserialize, PartialEq, Debug)]
pub struct Catchup {
    pub sid: String,
    pub open: String,
    pub what: String,
    pub title: String,
    pub text: String,
    pub pc: String,
    pub at: u64,
}

#[derive(Default, Serialize, Deserialize)]
struct Book {
    outbox: Vec<Out>,
    catchup: Vec<Catchup>,
}

pub struct Alerts {
    file: Option<PathBuf>,
    book: Mutex<Book>,
    seq: AtomicU64,
    // open sockets: conn -> (device, last frame from it)
    feeds: Mutex<HashMap<u64, (String, u64)>>,
    conn: AtomicU64,
}

impl Alerts {
    pub fn new(file: Option<PathBuf>) -> Self {
        let book = file.as_ref().and_then(|f| serde_json::from_slice(&std::fs::read(f).ok()?).ok()).unwrap_or_default();
        // ids stay unique over restarts
        Alerts { file, book: Mutex::new(book), seq: AtomicU64::new(now_ms()), feeds: Mutex::new(HashMap::new()), conn: AtomicU64::new(1) }
    }

    fn save(&self, b: &Book) {
        if let Some(f) = &self.file {
            let _ = crate::put_private(f, &serde_json::to_vec(b).unwrap_or_default());
        }
    }

    pub fn next_id(&self) -> u64 {
        self.seq.fetch_add(1, Ordering::SeqCst)
    }

    // --- sockets
    pub fn feed_open(&self, dev: &str, now: u64) -> u64 {
        let c = self.conn.fetch_add(1, Ordering::SeqCst);
        self.feeds.lock().unwrap().insert(c, (dev.into(), now));
        c
    }

    pub fn feed_rx(&self, conn: u64, now: u64) {
        if let Some(f) = self.feeds.lock().unwrap().get_mut(&conn) {
            f.1 = now;
        }
    }

    pub fn feed_close(&self, conn: u64) {
        self.feeds.lock().unwrap().remove(&conn);
    }

    pub fn last_rx(&self, conn: u64) -> u64 {
        self.feeds.lock().unwrap().get(&conn).map_or(0, |f| f.1)
    }

    // --- some socket of this device answered within LIVE
    pub fn live(&self, dev: &str, now: u64) -> bool {
        self.feeds.lock().unwrap().values().any(|(d, rx)| d == dev && now.saturating_sub(*rx) < LIVE)
    }

    // --- one entry per device; a newer alert of the same kind for the same thing replaces an unacked older one
    pub fn post(&self, o: Out) {
        let mut b = self.book.lock().unwrap();
        b.outbox.retain(|x| !(x.dev == o.dev && x.sid == o.sid && x.open == o.open && x.what == o.what) && o.at.saturating_sub(x.at) < KEEP);
        b.outbox.push(o);
        self.save(&b);
    }

    pub fn ack(&self, dev: &str, ids: &[u64]) {
        if ids.is_empty() {
            return;
        }
        let mut b = self.book.lock().unwrap();
        let n = b.outbox.len();
        b.outbox.retain(|x| !(x.dev == dev && ids.contains(&x.id)));
        if b.outbox.len() != n {
            self.save(&b);
        }
    }

    // --- what this device never acked, oldest first
    pub fn pending(&self, dev: &str, now: u64) -> Vec<Out> {
        self.book.lock().unwrap().outbox.iter().filter(|x| x.dev == dev && now.saturating_sub(x.at) < KEEP && x.tries < TRIES).cloned().collect()
    }

    // --- went out once more on a socket of dev
    pub fn tried(&self, dev: &str, id: u64) {
        let mut b = self.book.lock().unwrap();
        if let Some(o) = b.outbox.iter_mut().find(|x| x.dev == dev && x.id == id) {
            o.tries += 1;
            self.save(&b);
        }
    }

    // --- pc entries without ack after ACK_WAIT: out of the pc's box (no replay there later), to the phone instead
    pub fn pc_missed(&self, now: u64) -> Vec<Out> {
        let mut b = self.book.lock().unwrap();
        let (miss, keep): (Vec<Out>, Vec<Out>) = b.outbox.drain(..).partition(|x| x.pc && now.saturating_sub(x.at) >= ACK_WAIT);
        b.outbox = keep;
        if !miss.is_empty() {
            let keys: Vec<(String, String, String)> = miss.iter().map(|x| (x.sid.clone(), x.open.clone(), x.what.clone())).collect();
            b.catchup.retain(|c| !keys.contains(&(c.sid.clone(), c.open.clone(), c.what.clone())));
            self.save(&b);
        }
        miss
    }

    pub fn add_catchup(&self, c: Catchup) {
        let mut b = self.book.lock().unwrap();
        b.catchup.retain(|x| !(x.sid == c.sid && x.open == c.open && x.what == c.what));
        b.catchup.push(c);
        self.save(&b);
    }

    // --- pc alerts older than PC_IDLE; input on that pc after the alert = seen there. seen = device -> last input
    pub fn catchup_due(&self, now: u64, input: &HashMap<String, u64>) -> Vec<Catchup> {
        let mut b = self.book.lock().unwrap();
        let (due, keep): (Vec<_>, Vec<_>) = b.catchup.drain(..).partition(|x| now.saturating_sub(x.at) >= PC_IDLE);
        b.catchup = keep;
        if !due.is_empty() {
            self.save(&b);
        }
        due.into_iter().filter(|x| input.get(&x.pc).is_none_or(|act| *act <= x.at)).collect()
    }
}

pub fn msg(o: &Out, to: &[String]) -> String {
    let mut v = json!({"k": "alert", "id": o.id, "to": to, "sid": o.sid, "what": o.what, "title": o.title, "text": o.text});
    if !o.open.is_empty() {
        v["open"] = json!(o.open);
    }
    v.to_string()
}

// --- the phone that had the session last, else every phone
pub fn phones(app: &App, sid: &str) -> Vec<String> {
    let owner = app.touch.lock().unwrap().get(sid).map(|(d, _)| d.clone());
    let devs = app.devices.lock().unwrap();
    let phones: Vec<&crate::Device> = devs.iter().filter(|d| d.role == "phone" && d.kind != "pc").collect();
    match owner.and_then(|o| phones.iter().find(|d| d.id == o).map(|d| d.id.clone())) {
        Some(id) => vec![id],
        None => phones.iter().map(|d| d.id.clone()).collect(),
    }
}

// --- what an alert says, the same for every device it goes to
struct Note<'a> {
    sid: &'a str,
    open: &'a str,
    what: &'a str,
    title: &'a str,
    text: &'a str,
}

// --- into every target's outbox, then out on the live sockets
fn send(app: &App, to: &[String], n: &Note, pc: bool) {
    let now = now_ms();
    let mut o = Out { id: app.alerts.next_id(), dev: String::new(), sid: n.sid.into(), open: n.open.into(), what: n.what.into(), title: n.title.into(), text: n.text.into(), at: now, pc, tries: 0 };
    for d in to {
        o.dev = d.clone();
        app.alerts.post(o.clone());
    }
    let _ = app.tx.send(msg(&o, to));
}

pub fn to_phones(app: &App, sid: &str, open: &str, what: &str, title: &str, text: &str) {
    send(app, &phones(app, sid), &Note { sid, open, what, title, text }, false);
}

// --- active pc = tab open (ping < 90 s), input < 5 min and a socket that answers; several: the one used last
pub fn active_pc(app: &App, now: u64) -> Option<String> {
    let seen = app.seen.lock().unwrap().clone();
    seen.into_iter()
        .filter(|(id, (k, seen, act))| k == "pc" && now.saturating_sub(*seen) < PC_OPEN && now.saturating_sub(*act) < PC_IDLE && app.alerts.live(id, now))
        .max_by_key(|(_, (_, _, act))| *act)
        .map(|(id, _)| id)
}

// --- open: a page to show on tap ("/apps/<id>") instead of the session
pub fn alert_open(app: &App, sid: &str, open: &str, what: &str, title: &str, text: &str) {
    // --- guest sessions only notify that account's devices (the one that touched it last, else all of them),
    // never the owner's, no quiet hours (those are his)
    let owner = app.sessions.read().unwrap().get(sid).map(|s| s.meta.lock().unwrap().owner.clone()).unwrap_or_default();
    if !owner.is_empty() {
        let last = app.touch.lock().unwrap().get(sid).map(|(d, _)| d.clone());
        let devs: Vec<String> = app.devices.lock().unwrap().iter().filter(|d| d.role == "guest" && d.account == owner).map(|d| d.id.clone()).collect();
        let to = match last.filter(|l| devs.contains(l)) {
            Some(l) => vec![l],
            None => devs,
        };
        if !to.is_empty() {
            send(app, &to, &Note { sid, open, what, title, text }, false);
        }
        return;
    }
    if what == "done" && crate::quiet::hold(app, sid, title) {
        return;
    }
    let now = now_ms();
    match active_pc(app, now) {
        Some(id) => {
            app.alerts.add_catchup(Catchup { sid: sid.into(), open: open.into(), what: what.into(), title: title.into(), text: text.into(), pc: id.clone(), at: now });
            send(app, &[id], &Note { sid, open, what, title, text }, true);
        }
        None => to_phones(app, sid, open, what, title, text),
    }
}

pub fn alert(app: &App, sid: &str, what: &str, title: &str, text: &str) {
    alert_open(app, sid, "", what, title, text)
}

// --- still worth a notification (late from a pc, or replayed)
pub fn still(app: &App, sid: &str, open: &str, what: &str, at: u64) -> bool {
    if let Some(st) = outage::still(app, open, what) {
        return st;
    }
    // approvals from other apps run out after 3 min
    if open == "/" {
        return now_ms().saturating_sub(at) < 180_000;
    }
    let Ok(s) = app.get(sid) else { return false };
    let v = s.view();
    match what {
        "done" => v["status"] == "idle",
        "wait" => v["pending"].as_u64().unwrap_or(0) > 0,
        _ => v["asks"].as_array().is_some_and(|a| !a.is_empty()),
    }
}

// --- every 5 s: pcs that did not ack -> phone now; pcs that acked but stayed untouched for 5 min -> phone
pub async fn run(app: std::sync::Arc<App>) {
    loop {
        tokio::time::sleep(Duration::from_secs(5)).await;
        let now = now_ms();
        for o in app.alerts.pc_missed(now) {
            eprintln!("alert {}: pc {} did not ack, to the phone", o.id, o.dev);
            if still(&app, &o.sid, &o.open, &o.what, o.at) {
                to_phones(&app, &o.sid, &o.open, &o.what, &o.title, &o.text);
            }
        }
        let input: HashMap<String, u64> = app.seen.lock().unwrap().iter().map(|(k, v)| (k.clone(), v.2)).collect();
        for c in app.alerts.catchup_due(now, &input) {
            if still(&app, &c.sid, &c.open, &c.what, c.at) {
                to_phones(&app, &c.sid, &c.open, &c.what, &c.title, &c.text);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn out(id: u64, dev: &str, what: &str, at: u64, pc: bool) -> Out {
        Out { id, dev: dev.into(), sid: "s".into(), open: String::new(), what: what.into(), title: "t".into(), text: "x".into(), at, pc, tries: 0 }
    }

    #[test]
    fn unacked_waits_for_the_device() {
        let a = Alerts::new(None);
        a.post(out(1, "phone", "done", 1000, false));
        a.post(out(2, "phone", "wait", 1001, false));
        a.post(out(3, "other", "done", 1002, false));
        assert_eq!(a.pending("phone", 2000).iter().map(|o| o.id).collect::<Vec<_>>(), vec![1, 2]);
        a.ack("phone", &[1]);
        assert_eq!(a.pending("phone", 2000).iter().map(|o| o.id).collect::<Vec<_>>(), vec![2]);
        // an ack from another device does not count
        a.ack("other", &[2]);
        assert_eq!(a.pending("phone", 2000).len(), 1);
        // too old: no replay
        assert!(a.pending("phone", 1001 + KEEP).is_empty());
    }

    #[test]
    fn gives_up_after_tries() {
        let a = Alerts::new(None);
        a.post(out(1, "phone", "done", 1000, false));
        for _ in 0..TRIES - 1 {
            a.tried("phone", 1);
        }
        assert_eq!(a.pending("phone", 2000).len(), 1);
        a.tried("phone", 1);
        assert!(a.pending("phone", 2000).is_empty());
    }

    #[test]
    fn newer_alert_replaces_unacked_same_kind() {
        let a = Alerts::new(None);
        a.post(out(1, "phone", "done", 1000, false));
        a.post(out(2, "phone", "done", 2000, false));
        assert_eq!(a.pending("phone", 3000).iter().map(|o| o.id).collect::<Vec<_>>(), vec![2]);
    }

    #[test]
    fn sleeping_pc_hands_over_after_ack_wait() {
        let a = Alerts::new(None);
        a.add_catchup(Catchup { sid: "s".into(), open: String::new(), what: "done".into(), title: "t".into(), text: "x".into(), pc: "pc".into(), at: 1000 });
        a.post(out(7, "pc", "done", 1000, true));
        assert!(a.pc_missed(1000 + ACK_WAIT - 1).is_empty());
        let m = a.pc_missed(1000 + ACK_WAIT);
        assert_eq!(m.len(), 1);
        // gone from the pc (no replay there later) and no second copy via the 5 min catch-up
        assert!(a.pending("pc", 20_000).is_empty());
        assert!(a.catchup_due(1000 + PC_IDLE, &HashMap::new()).is_empty());
    }

    #[test]
    fn awake_pc_acks_and_keeps_the_5_min_rule() {
        let a = Alerts::new(None);
        a.add_catchup(Catchup { sid: "s".into(), open: String::new(), what: "done".into(), title: "t".into(), text: "x".into(), pc: "pc".into(), at: 1000 });
        a.post(out(7, "pc", "done", 1000, true));
        a.ack("pc", &[7]);
        assert!(a.pc_missed(1000 + ACK_WAIT).is_empty());
        // untouched for 5 min -> phone
        assert_eq!(a.catchup_due(1000 + PC_IDLE, &HashMap::new()).len(), 1);
        // touched after the alert -> nothing
        a.add_catchup(Catchup { sid: "s".into(), open: String::new(), what: "done".into(), title: "t".into(), text: "x".into(), pc: "pc".into(), at: 1000 });
        assert!(a.catchup_due(1000 + PC_IDLE, &HashMap::from([("pc".to_string(), 5000)])).is_empty());
    }

    #[test]
    fn live_needs_a_recent_frame() {
        let a = Alerts::new(None);
        let c = a.feed_open("pc", 1000);
        assert!(a.live("pc", 1000 + LIVE - 1));
        assert!(!a.live("pc", 1000 + LIVE));
        a.feed_rx(c, 50_000);
        assert!(a.live("pc", 50_000 + LIVE - 1));
        a.feed_close(c);
        assert!(!a.live("pc", 50_001));
    }

    #[test]
    fn book_survives_a_restart() {
        let f = std::env::temp_dir().join(format!("alerts-test-{}.json", std::process::id()));
        {
            let a = Alerts::new(Some(f.clone()));
            a.post(out(1, "phone", "done", 1000, false));
        }
        let a = Alerts::new(Some(f.clone()));
        assert_eq!(a.pending("phone", 2000).len(), 1);
        let _ = std::fs::remove_file(f);
    }
}
