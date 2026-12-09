// --- host checks: a cheap `true` through the shared ssh master, a real login only when it is gone
// up = login works, no access = port open but ssh refuses us, down = nothing answers
use crate::ssh::Host;
use serde::Serialize;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::io::AsyncReadExt;

const EVERY: Duration = Duration::from_secs(60);
// failing logins back off up to this, an auth failure per minute looks like an attack
const MAX_BACKOFF: Duration = Duration::from_secs(600);
const PARALLEL: usize = 6;

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Check {
    pub state: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub why: Option<String>,
}

impl Check {
    fn up(ms: u64) -> Self {
        Check { state: "up", ms: Some(ms), why: None }
    }
    fn no(why: &str) -> Self {
        Check { state: "no access", ms: None, why: Some(why.into()) }
    }
    fn down(why: &str) -> Self {
        Check { state: "down", ms: None, why: Some(why.into()) }
    }
}

struct Entry {
    key: String,
    check: Check,
    due: Instant,
    fails: u32,
}

pub struct Reach {
    conf: PathBuf,
    data: PathBuf,
    last: Mutex<HashMap<String, Entry>>,
    // one round at a time, a forced one waits for the running one
    round: tokio::sync::Mutex<()>,
}

fn key(h: &Host) -> String {
    format!("{}@{}:{}", h.user, h.host, h.port)
}

impl Reach {
    pub fn new(conf: PathBuf, data: PathBuf) -> Arc<Self> {
        Arc::new(Reach { conf, data, last: Mutex::new(HashMap::new()), round: tokio::sync::Mutex::new(()) })
    }

    // --- cached state, `checking` until the first result for this exact target
    pub fn get(&self, h: &Host) -> Check {
        match self.last.lock().unwrap().get(&h.name) {
            Some(e) if e.key == key(h) => e.check.clone(),
            _ => Check { state: "checking", ms: None, why: None },
        }
    }

    // --- force: everything now, ignoring backoff (refresh button, new host)
    pub async fn run(self: &Arc<Self>, hosts: Vec<Host>, force: bool) {
        let _g = self.round.lock().await;
        let _ = crate::ssh::mux_prep(&self.data);
        let now = Instant::now();
        let todo: Vec<Host> = {
            let mut last = self.last.lock().unwrap();
            last.retain(|n, _| hosts.iter().any(|h| &h.name == n));
            hosts.into_iter().filter(|h| force || last.get(&h.name).is_none_or(|e| e.key != key(h) || e.due <= now)).collect()
        };
        let sem = Arc::new(tokio::sync::Semaphore::new(PARALLEL));
        let mut set = tokio::task::JoinSet::new();
        for h in todo {
            let (me, sem) = (self.clone(), sem.clone());
            set.spawn(async move {
                let _p = sem.acquire_owned().await;
                let c = tokio::time::timeout(Duration::from_secs(30), check(&me.conf, &h)).await.unwrap_or_else(|_| Check::down("timeout"));
                (h, c)
            });
        }
        while let Some(r) = set.join_next().await {
            let Ok((h, c)) = r else { continue };
            let mut last = self.last.lock().unwrap();
            let k = key(&h);
            let fails = match last.get(&h.name) {
                Some(e) if e.key == k && c.state == "no access" => e.fails + 1,
                _ if c.state == "no access" => 1,
                _ => 0,
            };
            let wait = if fails > 0 { (EVERY * 2u32.pow(fails.min(5) - 1)).min(MAX_BACKOFF) } else { EVERY };
            last.insert(h.name.clone(), Entry { key: k, check: c, due: Instant::now() + wait, fails });
        }
    }

    // --- removed host: master stops taking new clients, running ones finish
    pub async fn forget(&self, name: &str) {
        let _ = ssh(&self.conf, &["-O", "stop", "--", name], 3).await;
        self.last.lock().unwrap().remove(name);
    }
}

async fn check(conf: &Path, h: &Host) -> Check {
    let n = h.name.as_str();
    let batch = ["-n", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "--", n, "true"];
    // --- master alive: no login, just a round trip through it
    if ssh(conf, &["-O", "check", "--", n], 3).await.0 == Some(0) {
        let t = Instant::now();
        match ssh(conf, &batch, 8).await {
            (Some(0), _) => return Check::up(t.elapsed().as_millis() as u64),
            (Some(c), e) if c != 255 => return Check::no(&shell_why(&e)),
            // dead link or stuck master: let it go, the login below is the real test
            _ => drop(ssh(conf, &["-O", "stop", "--", n], 3).await),
        }
    }
    // --- port first: down without spawning ssh or leaving a failed login on the host
    let addr = format!("{}:{}", h.host, h.port);
    match tokio::time::timeout(Duration::from_secs(4), tokio::net::TcpStream::connect(addr)).await {
        Err(_) => return Check::down("timeout"),
        Ok(Err(e)) => return Check::down(&tcp_why(&e)),
        Ok(Ok(_)) => {}
    }
    let t = Instant::now();
    match ssh(conf, &batch, 15).await {
        (Some(0), _) => {
            let first = t.elapsed().as_millis() as u64;
            // --- the login itself is slow, the round trip through the fresh master is the number
            let t = Instant::now();
            let ms = if ssh(conf, &batch, 8).await.0 == Some(0) { t.elapsed().as_millis() as u64 } else { first };
            Check::up(ms)
        }
        (Some(255), e) => classify(&e),
        (Some(_), e) => Check::no(&shell_why(&e)),
        (None, _) => Check::no("login timed out"),
    }
}

// --- ssh failed (exit 255): read why from stderr
pub fn classify(err: &str) -> Check {
    let l = err.to_lowercase();
    let has = |s: &str| l.contains(s);
    if has("remote host identification has changed") || has("host key for") && has("has changed") {
        return Check::no("host key changed");
    }
    if has("host key verification failed") || has("no ") && has("host key is known") {
        return Check::no("host key unknown");
    }
    if has("no such identity") || has("load key") && !has("permission denied") {
        return Check::no("key missing");
    }
    if has("too many authentication failures") || has("permission denied") {
        return Check::no("key not accepted");
    }
    if has("connection refused") {
        return Check::down("refused");
    }
    if has("timed out") {
        return Check::down("timeout");
    }
    if has("no route to host") || has("network is unreachable") {
        return Check::down("unreachable");
    }
    if has("could not resolve") || has("name or service not known") || has("temporary failure in name resolution") {
        return Check::down("unknown host");
    }
    if has("connection closed") || has("connection reset") || has("kex_exchange_identification") {
        return Check::no("ssh closed the connection");
    }
    Check::no(&last_line(err).unwrap_or_else(|| "ssh failed".into()))
}

// --- logged in, but the remote command failed (nologin shell, broken profile)
fn shell_why(err: &str) -> String {
    last_line(err).unwrap_or_else(|| "login shell failed".into())
}

fn last_line(err: &str) -> Option<String> {
    let l = err.lines().map(str::trim).rfind(|l| !l.is_empty() && !l.starts_with("Warning:"))?;
    Some(l.chars().take(80).collect())
}

fn tcp_why(e: &std::io::Error) -> String {
    use std::io::ErrorKind::*;
    match e.kind() {
        ConnectionRefused => "refused".into(),
        TimedOut => "timeout".into(),
        HostUnreachable | NetworkUnreachable => "unreachable".into(),
        _ => {
            let s = e.to_string();
            if s.contains("lookup") || s.contains("resolve") || s.contains("not known") {
                "unknown host".into()
            } else {
                s.split(" (os error").next().unwrap_or(&s).to_lowercase()
            }
        }
    }
}

// --- one ssh call: no tty, no prompt, own process group, killed on timeout
// waits on the exit, not the pipe: a fresh master daemonizes and must not hold us up
async fn ssh(conf: &Path, args: &[&str], secs: u64) -> (Option<i32>, String) {
    let mut cmd = tokio::process::Command::new("ssh");
    cmd.arg("-F").arg(conf).args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped()).kill_on_drop(true).process_group(0);
    let Ok(mut child) = cmd.spawn() else { return (None, "ssh not found".into()) };
    let pid = child.id();
    let mut se = child.stderr.take().unwrap();
    let rd = tokio::spawn(async move {
        let mut b = Vec::new();
        let _ = (&mut se).take(8192).read_to_end(&mut b).await;
        String::from_utf8_lossy(&b).into_owned()
    });
    let code = match tokio::time::timeout(Duration::from_secs(secs), child.wait()).await {
        Ok(Ok(st)) => st.code(),
        _ => {
            if let Some(p) = pid {
                unsafe { libc::killpg(p as i32, libc::SIGKILL) };
            }
            let _ = child.kill().await;
            None
        }
    };
    let err = tokio::time::timeout(Duration::from_millis(500), rd).await.ok().and_then(|r| r.ok()).unwrap_or_default();
    (code, err)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn st(e: &str) -> (&'static str, Option<String>) {
        let c = classify(e);
        (c.state, c.why)
    }

    #[test]
    fn auth_and_host_keys() {
        assert_eq!(st("root@10.0.0.1: Permission denied (publickey,password)."), ("no access", Some("key not accepted".into())));
        assert_eq!(
            st("Warning: Identity file /h/.ssh/k not accessible: No such file or directory.\nno such identity: /h/.ssh/k: No such file or directory\nroot@x: Permission denied (publickey)."),
            ("no access", Some("key missing".into()))
        );
        assert_eq!(
            st("@@@@@@@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n...\nHost key for [127.0.0.1]:2222 has changed and you have requested strict checking.\nHost key verification failed."),
            ("no access", Some("host key changed".into()))
        );
        assert_eq!(st("No ED25519 host key is known for [127.0.0.1]:2222 and you have requested strict checking.\nHost key verification failed."), ("no access", Some("host key unknown".into())));
        assert_eq!(st("Received disconnect from 1.2.3.4 port 22:2: Too many authentication failures"), ("no access", Some("key not accepted".into())));
    }

    #[test]
    fn network() {
        assert_eq!(st("ssh: connect to host 127.0.0.1 port 2299: Connection refused"), ("down", Some("refused".into())));
        assert_eq!(st("ssh: connect to host 10.255.255.1 port 22: Connection timed out"), ("down", Some("timeout".into())));
        assert_eq!(st("ssh: connect to host 10.0.0.9 port 22: No route to host"), ("down", Some("unreachable".into())));
        assert_eq!(st("ssh: Could not resolve hostname nope: Name or service not known"), ("down", Some("unknown host".into())));
        assert_eq!(st("kex_exchange_identification: read: Connection reset by peer"), ("no access", Some("ssh closed the connection".into())));
        assert_eq!(st("Connection closed by 10.0.0.1 port 22"), ("no access", Some("ssh closed the connection".into())));
        assert_eq!(st("weird thing\n\n"), ("no access", Some("weird thing".into())));
        assert_eq!(st(""), ("no access", Some("ssh failed".into())));
    }

    #[test]
    fn shell() {
        assert_eq!(shell_why("This account is currently not available.\n"), "This account is currently not available.");
        assert_eq!(shell_why(""), "login shell failed");
    }

    #[test]
    fn cache_is_per_target() {
        let r = Reach::new("/x".into(), "/y".into());
        let h = Host { name: "a".into(), user: "root".into(), host: "1.2.3.4".into(), port: 22 };
        r.last.lock().unwrap().insert("a".into(), Entry { key: key(&h), check: Check::up(3), due: Instant::now(), fails: 0 });
        assert_eq!(r.get(&h), Check::up(3));
        let moved = Host { host: "1.2.3.5".into(), ..h };
        assert_eq!(r.get(&moved).state, "checking");
    }
}
