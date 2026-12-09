// --- own internet: probe every 30 s, outages go to net.jsonl (internal only), turns that died on it get a "continue" once it is back
use crate::{now_ms, App};
use serde_json::{json, Value};
use std::{
    io::Write,
    net::SocketAddr,
    sync::Arc,
    time::Duration,
};
use tokio::net::TcpStream;

pub const TEXT: &str = "continue — the connection is back";
const API: &str = "api.anthropic.com:443";
const IP: &str = "1.1.1.1:443";

// --- one stream-json line says the api could not be reached (claude already retried for minutes)
pub fn hit(v: &Value) -> bool {
    let t = if v["type"] == "assistant" && !v["error"].is_null() && v["error"] != "rate_limit" {
        v["message"]["content"][0]["text"].as_str().unwrap_or("")
    } else if v["type"] == "result" && v["is_error"] == true {
        v["result"].as_str().unwrap_or("")
    } else {
        return false;
    };
    let t = t.to_lowercase();
    t.starts_with("api error") && ["reach the api", "connection error", "eai_again", "econnreset", "etimedout", "enotfound", "econnrefused", "timed out", "fetch failed", "socket hang up", "network", "overloaded"].iter().any(|k| t.contains(k))
}

// --- connect works or gets refused = the other side is there
async fn reach(addr: SocketAddr) -> bool {
    match tokio::time::timeout(Duration::from_secs(5), TcpStream::connect(addr)).await {
        Ok(Ok(_)) => true,
        Ok(Err(e)) => e.kind() == std::io::ErrorKind::ConnectionRefused,
        Err(_) => false,
    }
}

async fn api() -> bool {
    let Ok(Ok(addrs)) = tokio::time::timeout(Duration::from_secs(5), tokio::net::lookup_host(API)).await else { return false };
    let addrs: Vec<SocketAddr> = addrs.collect();
    for a in addrs.into_iter().take(2) {
        if reach(a).await {
            return true;
        }
    }
    false
}

// --- default gateway from /proc/net/route (hex, little endian)
pub fn gateway() -> Option<SocketAddr> {
    let r = std::fs::read_to_string("/proc/net/route").ok()?;
    let g = r.lines().skip(1).map(|l| l.split_whitespace().collect::<Vec<_>>()).find(|f| f.len() > 2 && f[1] == "00000000")?;
    let n = u32::from_str_radix(g[2], 16).ok()?;
    Some(SocketAddr::from((n.to_le_bytes(), 80)))
}

// --- why the api is gone: router, uplink or only dns
async fn why() -> &'static str {
    if let Some(g) = gateway() {
        if !reach(g).await {
            return "router";
        }
    }
    if reach(IP.parse().unwrap()).await {
        "dns"
    } else {
        "uplink"
    }
}

// --- (rx packets, rx multicast) of the default route card from /proc/net/dev + /sys
fn counters() -> Option<(u64, u64)> {
    let r = std::fs::read_to_string("/proc/net/route").ok()?;
    let dev = r.lines().skip(1).find(|l| l.split_whitespace().nth(1) == Some("00000000"))?.split_whitespace().next()?.to_string();
    let rd = |f: &str| std::fs::read_to_string(format!("/sys/class/net/{dev}/statistics/{f}")).ok()?.trim().parse::<u64>().ok();
    Some((rd("rx_packets")?, rd("multicast").unwrap_or(0)))
}

// --- per second over 5 s
async fn rate() -> (u64, u64) {
    let Some(a) = counters() else { return (0, 0) };
    tokio::time::sleep(Duration::from_secs(5)).await;
    let Some(b) = counters() else { return (0, 0) };
    ((b.0 - a.0) / 5, (b.1 - a.1) / 5)
}

fn note(app: &App, v: Value) {
    match std::fs::OpenOptions::new().create(true).append(true).open(app.data.join("net.jsonl")) {
        Ok(mut f) => {
            let _ = writeln!(f, "{v}");
        }
        Err(e) => eprintln!("net log: {e}"),
    }
}

pub async fn run(app: Arc<App>) {
    let (mut fails, mut since) = (0u32, 0u64);
    loop {
        let ok = api().await;
        if ok {
            if since > 0 {
                let now = now_ms();
                note(&app, json!({"t": "up", "at": now, "down": since, "min": (now - since) / 60_000}));
                eprintln!("net: back after {} min", (now - since) / 60_000);
            }
            (fails, since) = (0, 0);
            tick(&app).await;
        } else {
            fails += 1;
            // two misses in a row, one lost probe is no outage
            if fails == 2 {
                since = now_ms() - 30_000;
                let w = why().await;
                // packets/s on the lan card: a switch flooding everything shows here (storm), a dead line does not
                let pps = rate().await;
                note(&app, json!({"t": "down", "at": since, "why": w, "rx_pps": pps.0, "rx_bcast_pps": pps.1}));
                eprintln!("net: down ({w}, {} pkt/s in)", pps.0);
            }
        }
        tokio::time::sleep(Duration::from_secs(30)).await;
    }
}

// --- online again: idle sessions whose turn died on the network get one "continue" each
async fn tick(app: &Arc<App>) {
    let now = now_ms();
    for s in app.list() {
        let due = {
            let m = s.meta.lock().unwrap();
            m.status == "idle" && m.resume.is_some_and(|r| r.net && r.at <= now)
        };
        if !due {
            continue;
        }
        let at = s.meta.lock().unwrap().resume.map_or(0, |r| r.at);
        if let Err(e) = s.send(app, TEXT, "central").await {
            s.meta.lock().unwrap().resume = Some(crate::resume::Resume { at, net: true });
            s.changed(app);
            eprintln!("net resume {}: {e}", s.id());
        }
    }
}

// --- the same turn failing again and again (api down, not us): wait 1, 2, 4 ... 30 min
pub fn backoff(tries: u32) -> u64 {
    if tries == 0 {
        0
    } else {
        (60_000u64 << (tries - 1).min(5)).min(30 * 60_000)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spots_the_network() {
        let a = |e: &str, t: &str| json!({"type": "assistant", "error": e, "message": {"content": [{"type": "text", "text": t}]}});
        assert!(hit(&a("server_error", "API Error: Can't reach the API server — check your internet or DNS (EAI_AGAIN)")));
        assert!(hit(&json!({"type": "result", "is_error": true, "result": "API Error: Connection error."})));
        assert!(!hit(&a("rate_limit", "API Error: overloaded")));
        assert!(!hit(&a("authentication_failed", "Not logged in · Please run /login")));
        assert!(!hit(&json!({"type": "result", "is_error": false, "result": "API Error: fixed the network code"})));
        assert!(!hit(&json!({"type": "assistant", "message": {"content": [{"type": "text", "text": "API Error: Connection error."}]}})));
    }

    #[test]
    fn backoff_grows_and_stops() {
        assert_eq!(backoff(0), 0);
        assert_eq!(backoff(1), 60_000);
        assert_eq!(backoff(3), 240_000);
        assert_eq!(backoff(20), 30 * 60_000);
    }
}
