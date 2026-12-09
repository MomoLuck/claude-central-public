// --- network map: what central knows (hosts, apps, devices, proxmox vms, router, dns) + edges from map.json
// every 30 s one round: ping each machine once, vms from the hypervisor every 2 min, state changes -> map.jsonl
use crate::{now_ms, App};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    io::Write,
    net::{IpAddr, SocketAddr},
    path::Path,
    process::Stdio,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

const EVERY: Duration = Duration::from_secs(30);
const VMS_EVERY: Duration = Duration::from_secs(120);
const HIST: usize = 40;
const KEEP: u64 = 7 * 86_400_000;
// presence ping is every ~30 s while a tab/app is open
const SEEN: u64 = 120_000;
// downs closer than this are one incident, also the min length for a push
const JOIN: u64 = 60_000;
// most of the lan gone at once = the switch, not each machine
const SWITCH_MIN: usize = 3;
const SWITCH_SHARE: f64 = 0.7;
// bcast + mcast per s on pve (netwatch uses the same line for its pcap)
const STORM: u64 = 1000;

// --- map.json: only what no probe can know
#[derive(Deserialize, Default, Clone)]
#[serde(default)]
pub struct Decl {
    pub hypervisors: Vec<String>,
    pub nodes: Vec<DNode>,
    pub edges: Vec<DEdge>,
}

#[derive(Deserialize, Default, Clone)]
#[serde(default)]
pub struct DNode {
    pub id: String,
    pub label: String,
    pub kind: String,
    pub ip: String,
    // state from an app instead of a ping (public sites)
    pub app: String,
    pub note: String,
    pub zone: String,
}

#[derive(Deserialize, Default, Clone)]
#[serde(default)]
pub struct DEdge {
    pub a: String,
    pub b: String,
    pub kind: String,
}

pub const SEED: &str = r#"{
  "hypervisors": [],
  "nodes": [],
  "edges": []
}
"#;

#[derive(Clone, Debug)]
struct Vm {
    id: String,
    name: String,
    status: String,
    mem: String,
    mac: String,
    bridge: String,
}

#[derive(Default)]
struct Track {
    state: String,
    since: u64,
    hist: VecDeque<Option<f64>>,
    // last time it was down: (from, to or 0 while still down)
    down: Option<(u64, u64)>,
}

// --- one incident: ids down right now (open), all it touched (ids), to = all clear (0 = still down)
#[derive(Default)]
struct Inc {
    from: u64,
    to: u64,
    seen: u64,
    last_down: u64,
    open: std::collections::BTreeSet<String>,
    ids: std::collections::BTreeSet<String>,
    peak: usize,
    total: usize,
    causes: Vec<String>,
    why: String,
}

impl Inc {
    fn down(&mut self, id: &str, label: &str, cause: bool, t: u64) {
        self.open.insert(id.to_string());
        self.ids.insert(id.to_string());
        self.last_down = t;
        self.seen = t;
        self.to = 0;
        self.peak = self.peak.max(self.open.iter().filter(|k| *k != "switch").count());
        if cause && !self.causes.iter().any(|c| c == label) {
            self.causes.push(label.to_string());
        }
    }
}

// --- which incident a new down joins: its cause is down in there, it fell within a minute of the last down, or the last one just cleared
fn pick(incs: &[Inc], via: Option<&str>, t: u64) -> Option<usize> {
    let last = incs.iter().enumerate().filter(|(_, i)| i.open.is_empty()).max_by_key(|(_, i)| i.to).map(|(k, _)| k);
    let mut best: Option<(usize, u8)> = None;
    for (k, i) in incs.iter().enumerate() {
        let r = if via.is_some_and(|v| i.open.contains(v)) {
            3
        } else if !i.open.is_empty() && t.saturating_sub(i.last_down) <= JOIN {
            2
        } else if Some(k) == last && t.saturating_sub(i.to) <= JOIN {
            1
        } else {
            continue;
        };
        if best.is_none_or(|(b, br)| r > br || r == br && i.from >= incs[b].from) {
            best = Some((k, r));
        }
    }
    best.map(|b| b.0)
}

pub struct Map {
    vms: Mutex<(Option<Instant>, Vec<Vm>, String)>,
    // last netwatch line from the hypervisor: (when read, bcast/s, mcast/s, fdb)
    nw: Mutex<Option<(u64, u64, u64, u64)>>,
    alarm: Mutex<Vec<Inc>>,
    neigh: Mutex<HashMap<String, String>>,
    track: Mutex<HashMap<String, Track>>,
    snap: Mutex<Value>,
    round: tokio::sync::Mutex<()>,
    last: Mutex<Option<Instant>>,
}

impl Map {
    pub fn new(data: &Path) -> Arc<Self> {
        let m = Map { vms: Mutex::new((None, vec![], String::new())), nw: Mutex::new(None), alarm: Mutex::new(vec![]), neigh: Mutex::new(HashMap::new()), track: Mutex::new(HashMap::new()), snap: Mutex::new(Value::Null), round: tokio::sync::Mutex::new(()), last: Mutex::new(None) };
        // --- last known state + last outage per node survive a restart
        let p = data.join("map.jsonl");
        let cut = now_ms().saturating_sub(KEEP);
        let lines = read_log(&p, cut);
        {
            let mut tr = m.track.lock().unwrap();
            for v in &lines {
                let (Some(id), Some(s), Some(t)) = (v["id"].as_str(), v["s"].as_str(), v["t"].as_u64()) else { continue };
                let e = tr.entry(id.to_string()).or_default();
                if s == "down" {
                    e.down = Some((t, 0));
                } else if let Some((f, 0)) = e.down {
                    e.down = Some((f, t));
                }
                e.state = s.to_string();
                e.since = t;
            }
        }
        write_log(&p, &lines);
        // --- down at restart: its incident goes on, its push still comes
        {
            let tr = m.track.lock().unwrap();
            let down: Vec<(String, String, Option<String>, u64)> = tr.iter().filter(|(k, t)| t.state == "down" && !k.starts_with("dev:")).map(|(k, t)| {
                let last = lines.iter().rev().find(|v| v["id"] == k.as_str());
                let label = last.and_then(|v| v["label"].as_str()).unwrap_or(k).to_string();
                (k.clone(), label, last.and_then(|v| v["via"].as_str()).map(String::from), t.since)
            }).collect();
            *m.alarm.lock().unwrap() = seed(down);
        }
        Arc::new(m)
    }

    pub fn get(&self) -> Value {
        self.snap.lock().unwrap().clone()
    }
}

// --- map.jsonl: lossy (a torn line after a crash must not wipe the rest), newer than cut
fn read_log(p: &Path, cut: u64) -> Vec<Value> {
    crate::util::read_jsonl_since(p, cut)
}

fn write_log(p: &Path, lines: &[Value]) {
    if let Err(e) = crate::put_private(p, lines.iter().map(|v| format!("{v}\n")).collect::<String>().as_bytes()) {
        eprintln!("map log: {e}");
    }
}

// --- ip -> rtt, None = no answer to 3 pings a second apart (one lost packet is not an outage)
async fn ping(ip: &str) -> Option<f64> {
    for k in 0..3 {
        if k > 0 {
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        if let Some(v) = ping1(ip).await {
            return Some(v);
        }
    }
    None
}

async fn ping1(ip: &str) -> Option<f64> {
    let out = tokio::time::timeout(Duration::from_secs(4), tokio::process::Command::new("ping").args(["-n", "-q", "-c1", "-W2", ip]).stdin(Stdio::null()).kill_on_drop(true).output()).await.ok()?.ok()?;
    if !out.status.success() {
        return None;
    }
    // rtt min/avg/max/mdev = 0.231/0.231/0.231/0.000 ms
    let s = String::from_utf8_lossy(&out.stdout);
    let l = s.lines().find(|l| l.contains("min/avg/max"))?;
    let v = l.split('=').nth(1)?.trim().split('/').nth(1)?.parse::<f64>().ok()?;
    Some((v * 10.0).round() / 10.0)
}

async fn tcp(addr: SocketAddr) -> Option<f64> {
    let t = Instant::now();
    match tokio::time::timeout(Duration::from_secs(4), tokio::net::TcpStream::connect(addr)).await {
        Ok(Ok(_)) => Some((t.elapsed().as_secs_f64() * 10_000.0).round() / 10.0),
        _ => None,
    }
}

// --- vms + their nic from the hypervisor, plus its neighbour table (mac -> ip)
type Nw = Option<(u64, u64, u64, u64)>;

async fn vms(conf: &Path, host: &str) -> Option<(Vec<Vm>, Vec<(String, String)>, Nw)> {
    let script = r#"qm list | awk 'NR>1{print $1, $2, $3, $4}' | while read id name st mem; do n=$(grep -m1 '^net0:' /etc/pve/qemu-server/$id.conf | sed 's/^net0: *//'); echo "vm|$id|$name|$st|$mem|$n"; done; ip -4 neigh | awk '$5 ~ /:/ && $NF !~ /FAILED|INCOMPLETE/ {print "nb|" $1 "|" $5}'; l=$(tail -n1 /var/log/netwatch/$(date +%F).log 2>/dev/null); [ -n "$l" ] && echo "nw|$(( $(date +%s) - $(date -d "${l%% pps=*}" +%s) ))|$l""#;
    let mut cmd = tokio::process::Command::new("ssh");
    cmd.arg("-F").arg(conf).args(["-n", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "--", host, script]).stdin(Stdio::null()).stderr(Stdio::null()).kill_on_drop(true);
    let out = tokio::time::timeout(Duration::from_secs(15), cmd.output()).await.ok()?.ok()?;
    if !out.status.success() {
        return None;
    }
    let (mut v, mut nb, mut nw) = (vec![], vec![], None);
    for l in String::from_utf8_lossy(&out.stdout).lines() {
        if let Some(r) = l.strip_prefix("nw|") {
            nw = netwatch(r);
            continue;
        }
        let f: Vec<&str> = l.split('|').collect();
        match f.as_slice() {
            ["vm", id, name, st, mem, net] => {
                // virtio=BC:24:11:..,bridge=vmbr0,firewall=1
                let mac = net.split(',').next().and_then(|x| x.split('=').nth(1)).unwrap_or("").to_lowercase();
                let bridge = net.split(',').find_map(|x| x.strip_prefix("bridge=")).unwrap_or("").to_string();
                v.push(Vm { id: id.to_string(), name: name.to_string(), status: st.to_string(), mem: mem.to_string(), mac, bridge });
            }
            ["nb", ip, mac] => nb.push((mac.to_lowercase(), ip.to_string())),
            _ => {}
        }
    }
    Some((v, nb, nw))
}

// --- "<age s>|2026-11-24 19:38:09 pps=97 kbs=7 drop=0 bcast=11 mcast=5 fdb=105 gw=ok dns=ok", older than 1 min = netwatch is not running
fn netwatch(r: &str) -> Nw {
    let (age, line) = r.split_once('|')?;
    if age.trim().parse::<i64>().ok()?.abs() > 60 {
        return None;
    }
    let mut kv = HashMap::new();
    for x in line.split_whitespace() {
        if let Some((k, v)) = x.split_once('=') {
            kv.insert(k, v.parse::<u64>().unwrap_or(0));
        }
    }
    Some((now_ms(), *kv.get("bcast")?, *kv.get("mcast")?, kv.get("fdb").copied().unwrap_or(0)))
}

fn local_neigh() -> Vec<(String, String)> {
    // /proc/net/arp: IP HWtype Flags HWaddress Mask Device
    std::fs::read_to_string("/proc/net/arp").unwrap_or_default().lines().skip(1).filter_map(|l| {
        let f: Vec<&str> = l.split_whitespace().collect();
        (f.len() > 3 && f[2] != "0x0" && f[3] != "00:00:00:00:00:00").then(|| (f[3].to_lowercase(), f[0].to_string()))
    }).collect()
}

fn own_mac() -> Option<(String, String)> {
    let r = std::fs::read_to_string("/proc/net/route").ok()?;
    let dev = r.lines().skip(1).find(|l| l.split_whitespace().nth(1) == Some("00000000"))?.split_whitespace().next()?.to_string();
    let mac = std::fs::read_to_string(format!("/sys/class/net/{dev}/address")).ok()?.trim().to_lowercase();
    Some((mac, dev))
}

fn own_ip(gw: Option<SocketAddr>) -> Option<IpAddr> {
    let s = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    s.connect(gw.unwrap_or_else(|| "1.1.1.1:53".parse().unwrap())).ok()?;
    Some(s.local_addr().ok()?.ip())
}

fn dns_server() -> Option<String> {
    std::fs::read_to_string("/etc/resolv.conf").ok()?.lines().find_map(|l| l.strip_prefix("nameserver ").map(|s| s.trim().to_string())).filter(|s| !s.starts_with("127."))
}

fn zone(ip: &str) -> &'static str {
    match ip.parse::<IpAddr>() {
        Ok(IpAddr::V4(v)) => {
            let o = v.octets();
            match (o[0], o[1]) {
                (10, 10) => "10.10",
                (10, 11) => "10.11",
                (10, 8) => "vpn",
                _ if v.is_private() => "lan",
                _ => "internet",
            }
        }
        _ => "internet",
    }
}

struct N {
    id: String,
    label: String,
    kind: String,
    zone: String,
    ip: String,
    // None = ping it
    state: Option<(String, Option<String>)>,
    ping: bool,
    info: Vec<(String, String)>,
    // info line drawn as a bar in the app: (key, percent of the limit)
    bar: Option<(String, f64)>,
    app: Option<String>,
    host: Option<String>,
    // devices: phone, laptop or pc
    form: Option<String>,
}

impl N {
    fn new(id: &str, label: &str, kind: &str, zone: &str, ip: &str) -> Self {
        N { id: id.into(), label: label.into(), kind: kind.into(), zone: zone.into(), ip: ip.into(), state: None, ping: !ip.is_empty(), info: vec![], bar: None, app: None, host: None, form: None }
    }
    fn set(&mut self, s: &str, why: Option<String>) {
        self.state = Some((s.into(), why));
        self.ping = false;
    }
}

fn mid(ip: &str) -> String {
    format!("m:{ip}")
}

// --- what a device is: what it said last, else its paired kind
fn device_form(said: Option<&str>, kind: &str, seen: Option<&str>) -> String {
    [said, Some(kind), seen].into_iter().flatten().find(|k| matches!(*k, "phone" | "laptop" | "pc")).unwrap_or("").to_string()
}

// --- default names (pc, phone) say nothing next to the icon, a laptop named pc gets its real word
fn device_label(name: &str, form: &str) -> String {
    let generic = matches!(name.to_lowercase().as_str(), "pc" | "phone" | "laptop" | "device");
    if generic && !form.is_empty() {
        if form == "pc" { "PC".into() } else { form.into() }
    } else {
        name.into()
    }
}

// --- one round: gather, probe, diff, store
pub async fn round(app: &Arc<App>) {
    let _g = app.map.round.lock().await;
    round_locked(app).await;
}

// --- first snapshot: callers that queued up behind a running round don't start another one
pub async fn round_once(app: &Arc<App>) {
    let _g = app.map.round.lock().await;
    if app.map.snap.lock().unwrap().is_null() {
        round_locked(app).await;
    }
}

// --- forced round (refresh button), at most one per 10 s
pub fn fresh(app: &App) -> bool {
    app.map.last.lock().unwrap().is_some_and(|t| t.elapsed() < Duration::from_secs(10))
}

// --- one round: what is there (hosts, vms, declared nodes, apps, devices), how it hangs together, probes,
// then causes and history. the steps below are plain functions on the node map, the pure ones have tests
async fn round_locked(app: &Arc<App>) {
    let m = app.map.clone();
    let decl: Decl = app.read("map.json").unwrap_or_default();
    let hosts: Vec<crate::ssh::Host> = app.read("hosts.json").unwrap_or_default();
    let conf = crate::ssh::conf(&app.home);
    refresh_vms(&m, &conf, &decl).await;
    let vm_list = m.vms.lock().unwrap().1.clone();
    // --- hypervisor table from its last refresh, central's own arp on top (fresh each round)
    let mut neigh = m.neigh.lock().unwrap().clone();
    neigh.extend(local_neigh());

    let mut nodes: Nodes = BTreeMap::new();
    let mut edges: Edges = vec![];

    let (me_ip, gw_id, gw_zone) = add_base(&mut nodes, &mut edges);
    let host_id = add_hosts(app, &hosts, &decl.hypervisors, &mut nodes).await;
    let hv_id = decl.hypervisors.iter().find_map(|h| host_id.get(h)).cloned();
    add_vms(&mut nodes, &mut edges, &vm_list, &neigh, &me_ip, hv_id.as_ref());
    add_declared(&mut nodes, &decl, &host_id);
    add_apps(app, &mut nodes, &mut edges, &host_id);
    let now = now_ms();
    add_devices(app, &mut nodes, &mut edges, &me_ip, now);
    link(&nodes, &mut edges, &decl, &host_id, gw_id.as_ref(), gw_zone.as_deref());
    let ms = probe(app, &mut nodes, &hosts, &host_id).await;
    let nw = *m.nw.lock().unwrap();
    switch_state(&mut nodes, &edges, nw, now);
    let via = causes(&nodes, &edges);
    let (out_nodes, log) = track(&m, &nodes, &via, &ms, now);
    if !log.is_empty() {
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(app.data.join("map.jsonl")) {
            for v in &log {
                let _ = writeln!(f, "{v}");
            }
        }
    }
    let out_edges = edge_states(&out_nodes, &edges);
    alarm(app, &out_nodes, &via, now);
    *m.last.lock().unwrap() = Some(Instant::now());
    *m.snap.lock().unwrap() = json!({"nodes": out_nodes, "edges": out_edges, "at": now, "me": mid(&me_ip)});
}

type Nodes = BTreeMap<String, N>;
type Edges = Vec<(String, String, String)>;

// --- vms from each hypervisor, cached
async fn refresh_vms(m: &Map, conf: &Path, decl: &Decl) {
    let stale = m.vms.lock().unwrap().0.is_none_or(|t| t.elapsed() >= VMS_EVERY);
    if stale {
        let (mut all, mut nbs) = (vec![], HashMap::new());
        let mut hv_host = String::new();
        for h in &decl.hypervisors {
            if let Some((v, nb, nw)) = vms(conf, h).await {
                all.extend(v);
                hv_host = h.clone();
                nbs.extend(nb);
                *m.nw.lock().unwrap() = nw;
            }
        }
        if !all.is_empty() || decl.hypervisors.is_empty() {
            *m.vms.lock().unwrap() = (Some(Instant::now()), all, hv_host);
            *m.neigh.lock().unwrap() = nbs;
        } else {
            // hypervisor not reachable: keep the old list, try again next round (None right after boot = due anyway)
            let mut g = m.vms.lock().unwrap();
            g.0 = Instant::now().checked_sub(VMS_EVERY - EVERY);
        }
    }
}

// --- internet, router, switch, dns, central itself -> (own ip, router id, router zone)
fn add_base(nodes: &mut Nodes, edges: &mut Edges) -> (String, Option<String>, Option<String>) {
    let gw = crate::net::gateway();
    let me_ip = own_ip(gw).map(|i| i.to_string()).unwrap_or_default();
    let mut inet = N::new("internet", "internet", "internet", "internet", "");
    inet.ping = false;
    nodes.insert("internet".into(), inet);
    let gw_id = gw.map(|g| {
        let ip = g.ip().to_string();
        let id = mid(&ip);
        nodes.insert(id.clone(), N::new(&id, "router", "router", zone(&ip), &ip));
        edges.push(("internet".into(), id.clone(), "uplink".into()));
        id
    });
    // --- the switch the router and the lan hang on, no probe of its own: state from its ports + netwatch
    let gw_zone = gw.map(|g| zone(&g.ip().to_string()).to_string());
    if let (Some(g), Some(z)) = (&gw_id, &gw_zone) {
        let mut n = N::new("switch", "switch", "switch", z, "");
        n.ping = false;
        nodes.insert("switch".into(), n);
        edges.push(("switch".into(), g.clone(), "lan".into()));
    }
    if let Some(d) = dns_server() {
        let id = mid(&d);
        if !nodes.contains_key(&id) {
            nodes.insert(id.clone(), N::new(&id, "dns", "dns", zone(&d), &d));
        }
    }
    if !me_ip.is_empty() {
        let id = mid(&me_ip);
        let mut n = N::new(&id, "central", "central", zone(&me_ip), &me_ip);
        n.set("up", None);
        n.info.push(("version".into(), crate::update::VERSION.into()));
        nodes.insert(id, n);
    }
    (me_ip, gw_id, gw_zone)
}

// --- hosts from the app -> host name to node id
async fn add_hosts(app: &App, hosts: &[crate::ssh::Host], hv: &[String], nodes: &mut Nodes) -> HashMap<String, String> {
    let mut host_id: HashMap<String, String> = HashMap::new();
    for h in hosts {
        let (ip, known) = match h.host.parse::<IpAddr>() {
            Ok(_) => (h.host.clone(), true),
            Err(_) => match tokio::time::timeout(Duration::from_secs(2), tokio::net::lookup_host(format!("{}:0", h.host))).await {
                Ok(Ok(mut a)) => a.find(|x| x.is_ipv4()).map(|x| (x.ip().to_string(), true)).unwrap_or((h.host.clone(), false)),
                _ => (h.host.clone(), false),
            },
        };
        let id = mid(&ip);
        host_id.insert(h.name.clone(), id.clone());
        let kind = if hv.contains(&h.name) { "hypervisor" } else { "server" };
        let e = nodes.entry(id.clone()).or_insert_with(|| N::new(&id, &h.name, kind, zone(&ip), &ip));
        e.label = h.name.clone();
        if kind == "hypervisor" {
            e.kind = kind.into();
        }
        e.host = Some(h.name.clone());
        if !known {
            e.ping = false;
        }
        let c = app.reach.get(h);
        e.info.push(("ssh".into(), match c.ms { Some(ms) => format!("{} {ms} ms", c.state), None => c.state.to_string() }));
        if c.state == "no access" {
            e.state = Some(("warn".into(), c.why.clone().map(|w| format!("ssh: {w}"))));
        }
    }
    host_id
}

// --- vms on the hypervisor
fn add_vms(nodes: &mut Nodes, edges: &mut Edges, vm_list: &[Vm], neigh: &HashMap<String, String>, me_ip: &str, hv_id: Option<&String>) {
    let (my_mac, _) = own_mac().unwrap_or_default();
    let my_bridge = vm_list.iter().find(|v| v.mac == my_mac).map(|v| v.bridge.clone()).unwrap_or_else(|| "vmbr0".into());
    for v in vm_list {
        let ip = if v.mac == my_mac { Some(me_ip.to_string()) } else if v.status == "running" { neigh.get(&v.mac).cloned() } else { None };
        let id = ip.as_ref().map(|i| mid(i)).unwrap_or_else(|| format!("vm:{}", v.id));
        let z = if v.bridge == "vmbr0" || ip.is_some() { ip.as_deref().map(zone).unwrap_or("10.10").to_string() } else { v.bridge.clone() };
        let e = nodes.entry(id.clone()).or_insert_with(|| N::new(&id, &v.name, "vm", &z, ip.as_deref().unwrap_or("")));
        if e.kind == "server" {
            e.kind = "vm".into();
        }
        if e.label == e.ip {
            e.label = v.name.clone();
        }
        e.info.insert(0, ("vm".into(), format!("{} {}", v.id, v.name)));
        e.info.push(("ram".into(), format!("{} GB", v.mem.parse::<u64>().unwrap_or(0) / 1024)));
        e.info.push(("bridge".into(), v.bridge.clone()));
        if v.status != "running" {
            e.set("off", Some(v.status.clone()));
        } else if ip.is_none() {
            e.set("up", Some("running, ip unknown".into()));
        } else if v.bridge != my_bridge && v.mac != my_mac && e.host.is_none() {
            // --- own subnet behind another bridge: no route from here, the hypervisor says it runs
            e.set("up", None);
        }
        if let Some(h) = hv_id {
            edges.push((h.clone(), id.clone(), "vm".into()));
        }
    }
}

// --- name of a host, an ip or a node id from map.json -> node id
fn resolve(s: &str, host_id: &HashMap<String, String>) -> String {
    if let Some(i) = host_id.get(s) {
        i.clone()
    } else if s.parse::<IpAddr>().is_ok() {
        mid(s)
    } else {
        s.to_string()
    }
}

// --- declared nodes
fn add_declared(nodes: &mut Nodes, decl: &Decl, host_id: &HashMap<String, String>) {
    for d in &decl.nodes {
        let ip = if !d.ip.is_empty() { d.ip.clone() } else if d.id.parse::<IpAddr>().is_ok() { d.id.clone() } else { String::new() };
        let id = if !ip.is_empty() { mid(&ip) } else { resolve(&d.id, host_id) };
        let kind = if d.kind.is_empty() { "server" } else { &d.kind };
        let z = if !d.zone.is_empty() { d.zone.clone() } else if ip.is_empty() { "internet".into() } else { zone(&ip).into() };
        let e = nodes.entry(id.clone()).or_insert_with(|| N::new(&id, &d.label, kind, &z, &ip));
        if !d.label.is_empty() {
            e.label = d.label.clone();
        }
        if !d.kind.is_empty() {
            e.kind = d.kind.clone();
        }
        if !d.note.is_empty() {
            e.info.push(("note".into(), d.note.clone()));
        }
        if !d.app.is_empty() {
            e.app = Some(d.app.clone());
            e.ping = false;
        }
    }
}

// --- apps on their hosts
fn add_apps(app: &App, nodes: &mut Nodes, edges: &mut Edges, host_id: &HashMap<String, String>) {
    let apps: Vec<Value> = {
        let l: Vec<_> = app.apps.list.lock().unwrap().values().cloned().collect();
        l.iter().map(|a| crate::apps::view(&a.lock().unwrap(), false)).collect()
    };
    let app_state = |a: &Value| -> (String, Option<String>) {
        let s = a["state"].as_str().unwrap_or("unknown");
        let note = a["note"]["text"].as_str().map(|t| t.to_string());
        if s == "up" && a["warns"].as_u64().unwrap_or(0) > 0 {
            ("warn".into(), note)
        } else {
            (s.into(), if s == "up" { None } else { note.or_else(|| a["error"].as_str().filter(|e| !e.is_empty()).map(String::from)) })
        }
    };
    for a in &apps {
        let aid = a["id"].as_str().unwrap_or("").to_string();
        let id = format!("app:{aid}");
        let mut n = N::new(&id, a["name"].as_str().unwrap_or(&aid), "app", "", "");
        let (s, why) = app_state(a);
        n.set(&s, why);
        n.app = Some(aid.clone());
        if let Some(v) = a["version"].as_str() {
            n.info.push(("version".into(), v.into()));
        }
        if let Some(p) = a["up24"].as_f64() {
            n.info.push(("24h".into(), format!("{p:.1} % up")));
        }
        if let Some(h) = a["host"].as_str().and_then(|h| host_id.get(h)) {
            n.zone = nodes.get(h).map(|x| x.zone.clone()).unwrap_or_default();
            edges.push((h.clone(), id.clone(), "runs".into()));
        }
        nodes.insert(id, n);
    }
    // --- sites etc. that take an app's state
    for n in nodes.values_mut() {
        if n.kind != "app" {
            if let Some(aid) = n.app.clone() {
                if let Some(a) = apps.iter().find(|a| a["id"] == aid.as_str()) {
                    let (s, why) = app_state(a);
                    n.set(&s, why);
                }
            }
        }
    }
}

// --- paired devices hang off central
fn add_devices(app: &App, nodes: &mut Nodes, edges: &mut Edges, me_ip: &str, now: u64) {
    let seen = app.seen.lock().unwrap().clone();
    let forms = app.forms.lock().unwrap().clone();
    // bridges are a terminal relay, not a device
    let devs: Vec<(String, String, String)> = app.devices.lock().unwrap().iter().filter(|d| d.role != "bridge").map(|d| (d.id.clone(), d.name.clone(), d.kind.clone())).collect();
    for (did, name, kind) in devs {
        let id = format!("dev:{did}");
        let form = device_form(forms.get(&did).map(String::as_str), &kind, seen.get(&did).map(|s| s.0.as_str()));
        let mut n = N::new(&id, &device_label(&name, &form), "device", "devices", "");
        let last = seen.get(&did).map(|s| s.1).unwrap_or(0);
        if last > 0 && now.saturating_sub(last) < SEEN {
            n.set("up", None);
        } else {
            n.set("off", Some(if last == 0 { "not seen since restart".into() } else { format!("seen {} ago", crate::apps::span(now - last)) }));
        }
        n.info.push(("type".into(), if form.is_empty() { "device".into() } else { form.clone() }));
        n.form = (!form.is_empty()).then_some(form);
        if !me_ip.is_empty() {
            edges.push((mid(me_ip), id.clone(), "client".into()));
        }
        nodes.insert(id, n);
    }
}

// --- machines without a parent go to the router, dns too; then the edges from map.json
fn link(nodes: &Nodes, edges: &mut Edges, decl: &Decl, host_id: &HashMap<String, String>, gw_id: Option<&String>, gw_zone: Option<&str>) {
    if let Some(g) = gw_id {
        let has_parent: std::collections::HashSet<String> = edges.iter().filter(|e| e.2 == "vm").map(|e| e.1.clone()).collect();
        for n in nodes.values() {
            if n.id != *g && n.id.starts_with("m:") && !has_parent.contains(&n.id) && !decl.edges.iter().any(|e| resolve(&e.b, host_id) == n.id && e.kind == "lan")
                && matches!(n.kind.as_str(), "server" | "dns" | "hypervisor" | "proxy" | "central") {
                    // own subnet = same switch, other subnets are behind the router
                    let up = if gw_zone == Some(n.zone.as_str()) && nodes.contains_key("switch") { "switch".to_string() } else { g.clone() };
                    edges.push((up, n.id.clone(), "lan".into()));
                }
        }
    }
    for e in &decl.edges {
        let (a, b) = (resolve(&e.a, host_id), resolve(&e.b, host_id));
        if nodes.contains_key(&a) && nodes.contains_key(&b) {
            edges.push((a, b, if e.kind.is_empty() { "link".into() } else { e.kind.clone() }));
        }
    }
}

// --- probes, all at once -> rtt per node id (None = no answer)
async fn probe(app: &App, nodes: &mut Nodes, hosts: &[crate::ssh::Host], host_id: &HashMap<String, String>) -> HashMap<String, Option<f64>> {
    let mut set = tokio::task::JoinSet::new();
    for n in nodes.values() {
        if n.ping && n.state.is_none() || n.ping && n.state.as_ref().is_some_and(|s| s.0 == "warn") {
            let (id, ip) = (n.id.clone(), n.ip.clone());
            set.spawn(async move { (id, ping(&ip).await) });
        }
    }
    set.spawn(async { ("internet".to_string(), tcp("1.1.1.1:443".parse().unwrap()).await) });
    let mut ms: HashMap<String, Option<f64>> = HashMap::new();
    while let Some(Ok((id, r))) = set.join_next().await {
        ms.insert(id, r);
    }
    for (id, r) in &ms {
        if let Some(n) = nodes.get_mut(id) {
            match (r, &n.state) {
                (None, _) => n.state = Some(("down".into(), Some("no answer".into()))),
                (Some(_), None) => n.state = Some(("up".into(), None)),
                _ => {}
            }
        }
    }
    // --- a host whose ssh is down but answers ping: warn, the reach state says why
    for h in hosts {
        let Some(id) = host_id.get(&h.name) else { continue };
        let c = app.reach.get(h);
        if let Some(n) = nodes.get_mut(id) {
            if c.state == "down" && n.state.as_ref().is_some_and(|s| s.0 == "up") {
                n.state = Some(("warn".into(), Some(format!("ssh {}", c.why.unwrap_or_default()))));
            }
        }
    }
    ms
}

// --- switch: most of its ports silent = it is the cause, a broadcast storm = warn
fn switch_state(nodes: &mut Nodes, edges: &Edges, nw: Option<(u64, u64, u64, u64)>, now: u64) {
    if nodes.contains_key("switch") {
        let ports: Vec<&str> = edges.iter().filter(|e| e.0 == "switch").map(|e| e.1.as_str()).filter(|id| nodes.get(*id).is_some_and(|n| n.kind != "central" && n.state.as_ref().is_some_and(|s| s.0 == "up" || s.0 == "down"))).collect();
        let dn = ports.iter().filter(|id| nodes[**id].state.as_ref().is_some_and(|s| s.0 == "down")).count();
        let sw = nodes.get_mut("switch").unwrap();
        if let Some((at, b, mc, fdb)) = nw.filter(|x| now.saturating_sub(x.0) < 10 * 60_000) {
            sw.info.push(("bcast".into(), format!("{b}/s")));
            // bcast + mcast against the storm line, the same sum that turns the switch yellow
            sw.bar = Some(("bcast".into(), (b + mc) as f64 * 100.0 / STORM as f64));
            sw.info.push(("mcast".into(), format!("{mc}/s")));
            sw.info.push(("macs".into(), fdb.to_string()));
            sw.info.push(("read".into(), crate::apps::span(now.saturating_sub(at)) + " ago"));
            if b + mc > STORM {
                sw.state = Some(("warn".into(), Some(format!("broadcast storm {}/s", b + mc))));
            }
        }
        sw.info.push(("ports".into(), format!("{} down of {}", dn, ports.len())));
        if ports.len() >= SWITCH_MIN && dn as f64 >= ports.len() as f64 * SWITCH_SHARE {
            sw.state = Some(("down".into(), Some(format!("{dn}/{} ports silent", ports.len()))));
        } else if sw.state.is_none() {
            sw.state = Some((if ports.is_empty() { "unknown" } else { "up" }.into(), None));
        }
    }
}

// --- cause: walk up while the parent is down too, the topmost one is it, the rest is "via" it
fn causes(nodes: &Nodes, edges: &Edges) -> HashMap<String, String> {
    let parent: HashMap<String, String> = edges.iter().filter_map(|(a, b, k)| match k.as_str() {
        "vm" | "runs" | "lan" => Some((b.clone(), a.clone())),
        "uplink" => Some((a.clone(), b.clone())),
        _ => None,
    }).collect();
    let is_down = |id: &str| nodes.get(id).is_some_and(|n| n.state.as_ref().is_some_and(|s| s.0 == "down"));
    let mut via: HashMap<String, String> = HashMap::new();
    for id in nodes.keys() {
        if !is_down(id) {
            continue;
        }
        let (mut cur, mut cause) = (id.clone(), None);
        for _ in 0..12 {
            match parent.get(&cur) {
                Some(p) if is_down(p) => {
                    cause = Some(p.clone());
                    cur = p.clone();
                }
                _ => break,
            }
        }
        if let Some(c) = cause {
            via.insert(id.clone(), c);
        }
    }
    via
}

// --- diff against the last round + history per node -> nodes for the snapshot and new lines for map.jsonl
fn track(m: &Map, nodes: &Nodes, via: &HashMap<String, String>, ms: &HashMap<String, Option<f64>>, now: u64) -> (Vec<Value>, Vec<Value>) {
    let mut log = vec![];
    let out_nodes: Vec<Value> = {
        let mut tr = m.track.lock().unwrap();
        // --- left the map while down: say so, or its incident never ends
        for (k, t) in tr.iter().filter(|(k, t)| t.state == "down" && !nodes.contains_key(*k)) {
            log.push(json!({"t": now, "id": k, "label": k, "s": "gone", "was": t.state}));
        }
        tr.retain(|k, _| nodes.contains_key(k));
        nodes.values().map(|n| {
            let (s, why) = n.state.clone().unwrap_or(("unknown".into(), None));
            let t = tr.entry(n.id.clone()).or_default();
            if t.state != s {
                {
                    let mut l = json!({"t": now, "id": n.id, "label": n.label, "s": s, "was": t.state});
                    if let Some(c) = via.get(&n.id) {
                        l["via"] = json!(c);
                    }
                    if let (true, Some(w)) = (s == "down", why.as_ref().filter(|w| !w.is_empty())) {
                        l["why"] = json!(w);
                    }
                    log.push(l);
                }
                if s == "down" {
                    t.down = Some((now, 0));
                } else if let Some((f, 0)) = t.down {
                    t.down = Some((f, now));
                }
                t.state = s.clone();
                t.since = now;
            }
            if let Some(sample) = ms.get(&n.id) {
                t.hist.push_back(*sample);
                while t.hist.len() > HIST {
                    t.hist.pop_front();
                }
            }
            let last_ms = t.hist.back().copied().flatten();
            json!({
                "id": n.id, "label": n.label, "kind": n.kind, "zone": n.zone, "ip": n.ip,
                "state": s, "why": why, "ms": last_ms, "since": t.since,
                "via": via.get(&n.id).map(|c| json!({"id": c, "label": nodes.get(c).map(|x| x.label.as_str()).unwrap_or(c)})),
                "hist": t.hist.iter().collect::<Vec<_>>(),
                "down": t.down.map(|(f, to)| json!({"from": f, "to": to})),
                "info": n.info.iter().map(|(k, v)| json!([k, v])).collect::<Vec<_>>(),
                "bar": n.bar.as_ref().map(|(k, p)| json!({"key": k, "pct": (p * 10.0).round() / 10.0})),
                "app": n.app, "host": n.host, "form": n.form,
            })
        }).collect()
    };
    (out_nodes, log)
}

// --- an edge is as bad as its worse end
fn edge_states(out_nodes: &[Value], edges: &Edges) -> Vec<Value> {
    let st: HashMap<&str, &str> = out_nodes.iter().map(|n| (n["id"].as_str().unwrap_or(""), n["state"].as_str().unwrap_or(""))).collect();
    let mut seen_e = std::collections::HashSet::new();
    let out_edges: Vec<Value> = edges.iter().filter(|(a, b, _)| a != b && seen_e.insert(if a < b { (a.clone(), b.clone()) } else { (b.clone(), a.clone()) })).map(|(a, b, k)| {
        let (sa, sb) = (st.get(a.as_str()).copied().unwrap_or(""), st.get(b.as_str()).copied().unwrap_or(""));
        let s = if sa == "down" || sb == "down" { "down" } else if sa == "off" || sb == "off" { "off" } else if sa == "unknown" || sb == "unknown" { "unknown" } else { "up" };
        json!({"a": a, "b": b, "kind": k, "state": s})
    }).collect();
    out_edges
}

pub async fn run(app: Arc<App>) {
    if !app.data.join("map.json").exists() {
        let _ = std::fs::write(app.data.join("map.json"), SEED);
    }
    // --- reach + apps get their first results first
    tokio::time::sleep(Duration::from_secs(8)).await;
    let mut n = 0u64;
    loop {
        round(&app).await;
        // --- cut map.jsonl to 7 days every ~6 h, not only on start
        n += 1;
        if n.is_multiple_of(720) {
            let p = app.data.join("map.jsonl");
            let _g = app.map.round.lock().await;
            write_log(&p, &read_log(&p, now_ms().saturating_sub(KEEP)));
        }
        tokio::time::sleep(EVERY).await;
    }
}

// --- state changes of one node, newest first
pub fn events(data: &Path, id: &str) -> Vec<Value> {
    let mut v: Vec<Value> = read_log(&data.join("map.jsonl"), 0).into_iter().filter(|v| v["id"] == id).collect();
    v.reverse();
    v.truncate(30);
    v
}

// --- one push per incident: a minute after it cleared, only if it lasted a minute
fn alarm(app: &App, nodes: &[Value], via: &HashMap<String, String>, now: u64) {
    let real: Vec<&Value> = nodes.iter().filter(|n| n["kind"] != "device").collect();
    let total = real.iter().filter(|n| n["id"] != "switch").count();
    let down: Vec<(String, String, Option<String>)> = real.iter().filter(|n| n["state"] == "down").filter_map(|n| {
        let id = n["id"].as_str()?;
        Some((id.to_string(), n["label"].as_str().unwrap_or(id).to_string(), via.get(id).cloned()))
    }).collect();
    let msgs = alarm_step(&mut app.map.alarm.lock().unwrap(), &down, total, now);
    for text in msgs {
        crate::alert_open(app, "", "/network", "up", "network", &text);
    }
}

// --- incidents still down at a restart, joined like live ones (causes first)
fn seed(mut down: Vec<(String, String, Option<String>, u64)>) -> Vec<Inc> {
    down.sort_by_key(|d| (d.2.is_some(), d.3));
    let mut incs: Vec<Inc> = vec![];
    for (id, label, v, t) in down {
        let k = pick(&incs, v.as_deref(), t).unwrap_or_else(|| {
            incs.push(Inc { from: t, ..Default::default() });
            incs.len() - 1
        });
        incs[k].down(&id, &label, v.is_none(), t);
    }
    incs
}

// --- live incidents: a down that stays does not hold back the push of a later one
fn alarm_step(incs: &mut Vec<Inc>, down: &[(String, String, Option<String>)], total: usize, now: u64) -> Vec<String> {
    for i in incs.iter_mut() {
        i.open.retain(|x| down.iter().any(|d| &d.0 == x));
        if i.open.is_empty() && i.to == 0 {
            i.to = now;
        }
    }
    let mut fresh: Vec<&(String, String, Option<String>)> = down.iter().filter(|d| !incs.iter().any(|i| i.open.contains(&d.0))).collect();
    fresh.sort_by_key(|d| d.2.is_some());
    for (id, label, v) in fresh {
        let k = pick(incs, v.as_deref(), now).unwrap_or_else(|| {
            incs.push(Inc { from: now, ..Default::default() });
            incs.len() - 1
        });
        incs[k].total = total;
        incs[k].down(id, label, v.is_none(), now);
    }
    for i in incs.iter_mut().filter(|i| !i.open.is_empty()) {
        i.total = total;
    }
    let mut out = vec![];
    incs.retain(|i| {
        if i.to == 0 || now.saturating_sub(i.to) < JOIN {
            return true;
        }
        if i.to.saturating_sub(i.from) >= JOIN {
            out.push(format!("{} {}, {}/{} down, {}", crate::outage::hhmm(i.from), crate::apps::span(i.to - i.from), i.peak, i.total, i.causes.join(", ")));
        }
        false
    });
    out
}

// --- incidents from the log (joined like the push), newest first
// now_down: down in the last round, a node that left the map while down does not keep it open forever
pub fn incidents(data: &Path, since: u64, total: usize, now_down: &std::collections::HashSet<String>, on_map: &std::collections::HashSet<String>) -> Vec<Value> {
    let mut lines = read_log(&data.join("map.jsonl"), since);
    lines.sort_by_key(|v| v["t"].as_u64().unwrap_or(0));
    // --- a down that only ends by leaving the map (renamed, removed) does not count: next = what came after it
    let mut next: Vec<Option<&str>> = vec![None; lines.len()];
    let mut seen: HashMap<&str, usize> = HashMap::new();
    for (i, v) in lines.iter().enumerate() {
        if let Some(id) = v["id"].as_str() {
            if let Some(j) = seen.insert(id, i) {
                next[j] = v["s"].as_str();
            }
        }
    }
    let mut incs: Vec<Inc> = vec![];
    for (i, v) in lines.iter().enumerate() {
        let (Some(id), Some(s), Some(t)) = (v["id"].as_str(), v["s"].as_str(), v["t"].as_u64()) else { continue };
        let lost = match next[i] {
            Some(n) => n == "gone",
            None => !on_map.contains(id),
        };
        if id.starts_with("dev:") || s == "gone" || s == "down" && lost {
            continue;
        }
        let at = incs.iter().position(|c| c.open.contains(id));
        if s == "down" {
            // --- a restart logs the same down again
            if at.is_some() {
                continue;
            }
            let via = v["via"].as_str();
            let k = pick(&incs, via, t).unwrap_or_else(|| {
                incs.push(Inc { from: t, ..Default::default() });
                incs.len() - 1
            });
            incs[k].down(id, v["label"].as_str().unwrap_or(id), v["via"].is_null(), t);
            // --- first reason of a cause, "no answer" says nothing a ping does not
            if let Some(w) = v["why"].as_str().filter(|w| v["via"].is_null() && *w != "no answer") {
                if incs[k].why.is_empty() {
                    incs[k].why = w.to_string();
                }
            }
        } else if let Some(k) = at {
            let c = &mut incs[k];
            c.open.remove(id);
            c.seen = t;
            if c.open.is_empty() {
                c.to = t;
            }
        }
    }
    let mut out: Vec<Value> = incs.into_iter().map(|mut c| {
        c.open.retain(|k| now_down.contains(k));
        let still = !c.open.is_empty();
        if !still && c.to == 0 {
            c.to = c.seen;
        }
        json!({"from": c.from, "to": if still { 0 } else { c.to }, "nodes": c.ids.iter().filter(|k| *k != "switch").count(), "ids": c.ids, "peak": c.peak, "total": total, "causes": c.causes, "why": c.why})
    }).collect();
    out.sort_by_key(|v| std::cmp::Reverse(v["from"].as_u64().unwrap_or(0)));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn incidents_join_within_a_minute() {
        let d = std::env::temp_dir().join(format!("cc-inc-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let l = [
            r#"{"t":1000,"id":"m:1","label":"router","s":"down","was":"up","why":"no answer"}"#,
            r#"{"t":2000,"id":"m:2","label":"a","s":"down","was":"up","via":"m:1","why":"ssh refused"}"#,
            r#"{"t":5000,"id":"dev:x","label":"phone","s":"down","was":"up"}"#,
            r#"{"t":9000,"id":"m:1","label":"router","s":"up","was":"down"}"#,
            r#"{"t":10000,"id":"m:2","label":"a","s":"up","was":"down"}"#,
            // 30 s later: still the same incident
            r#"{"t":40000,"id":"m:3","label":"b","s":"down","was":"up","why":"server is stopping"}"#,
            r#"{"t":50000,"id":"m:3","label":"b","s":"up","was":"down"}"#,
            // way later: a new one, still going
            r#"{"t":500000,"id":"m:2","label":"a","s":"down","was":"up"}"#,
            // renamed away while down: no incident of its own
            r#"{"t":900000,"id":"app:old","label":"old","s":"down","was":"up"}"#,
            r#"{"t":950000,"id":"app:gone","label":"g","s":"down","was":"up"}"#,
            r#"{"t":990000,"id":"app:gone","label":"g","s":"gone","was":"down"}"#,
        ];
        std::fs::write(d.join("map.jsonl"), l.join("\n")).unwrap();
        let v = incidents(&d, 0, 5, &["m:2".to_string()].into(), &["m:1", "m:2", "m:3"].map(String::from).into());
        assert_eq!(v.len(), 2);
        assert_eq!(v[0]["from"], 500000);
        assert_eq!(v[0]["to"], 0);
        assert_eq!(v[1]["from"], 1000);
        assert_eq!(v[1]["to"], 50000);
        assert_eq!(v[1]["nodes"], 3);
        assert_eq!(v[1]["peak"], 2);
        assert_eq!(v[1]["causes"], json!(["router", "b"]));
        assert_eq!(v[1]["why"], "server is stopping");
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn long_down_does_not_swallow() {
        let d = std::env::temp_dir().join(format!("cc-inc-long-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let l = [
            r#"{"t":1000,"id":"m:9","label":"testbox","s":"down","was":"up"}"#,
            // restart logs it again
            r#"{"t":400000,"id":"m:9","label":"testbox","s":"down","was":""}"#,
            r#"{"t":500000,"id":"m:1","label":"router","s":"down","was":"up"}"#,
            r#"{"t":500500,"id":"switch","label":"switch","s":"down","was":"up","via":"m:1"}"#,
            r#"{"t":520000,"id":"m:1","label":"router","s":"up","was":"down"}"#,
            r#"{"t":520000,"id":"switch","label":"switch","s":"up","was":"down"}"#,
        ];
        std::fs::write(d.join("map.jsonl"), l.join("\n")).unwrap();
        let v = incidents(&d, 0, 5, &["m:9".to_string()].into(), &["m:1", "m:9", "switch"].map(String::from).into());
        assert_eq!(v.len(), 2);
        assert_eq!(v[0]["from"], 500000);
        assert_eq!(v[0]["to"], 520000);
        assert_eq!(v[0]["causes"], json!(["router"]));
        assert_eq!(v[0]["ids"], json!(["m:1", "switch"]));
        assert_eq!(v[0]["nodes"], 1);
        assert_eq!(v[1]["from"], 1000);
        assert_eq!(v[1]["to"], 0);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn push_despite_long_down() {
        let dn = |ids: &[&str]| ids.iter().map(|i| (i.to_string(), i.to_string(), None)).collect::<Vec<_>>();
        let mut incs = vec![];
        let mut sent = vec![];
        let mut t = 0;
        // m:9 down all along, m:1 down for 2 min in between
        for (from, to, ids) in [(0, 600_000, dn(&["m:9"])), (600_000, 720_000, dn(&["m:9", "m:1"])), (720_000, 1_000_000, dn(&["m:9"]))] {
            while t < to.max(from) {
                sent.extend(alarm_step(&mut incs, &ids, 5, t));
                t += 30_000;
            }
        }
        assert_eq!(sent.len(), 1);
        assert!(sent[0].ends_with("1/5 down, m:1"), "{}", sent[0]);
        assert_eq!(incs.len(), 1);
        assert!(incs[0].open.contains("m:9"));
    }

    #[test]
    fn push_after_restart() {
        let mut incs = seed(vec![("m:8".into(), "vm".into(), Some("m:9".into()), 1000), ("m:9".into(), "host".into(), None, 1000)]);
        let mut sent = vec![];
        let mut t = 300_000;
        while t < 600_000 {
            let down = if t < 400_000 { vec![("m:9".to_string(), "host".to_string(), None), ("m:8".to_string(), "vm".to_string(), Some("m:9".to_string()))] } else { vec![] };
            sent.extend(alarm_step(&mut incs, &down, 5, t));
            t += 30_000;
        }
        assert_eq!(sent.len(), 1);
        assert!(sent[0].ends_with("2/5 down, host"), "{}", sent[0]);
    }

    #[test]
    fn netwatch_line() {
        assert_eq!(netwatch("2|2026-11-24 19:40:21 pps=49 kbs=16 drop=0 bcast=10 mcast=3 fdb=106 gw=ok dns=ok").map(|x| (x.1, x.2, x.3)), Some((10, 3, 106)));
        assert!(netwatch("400|2026-11-24 19:40:21 pps=49 bcast=10 mcast=3").is_none());
    }

    #[test]
    fn device_form_and_label() {
        assert_eq!(device_form(Some("laptop"), "pc", Some("pc")), "laptop");
        assert_eq!(device_form(None, "", Some("pc")), "pc");
        assert_eq!(device_form(Some("tv"), "", None), "");
        assert_eq!(device_label("PC", "laptop"), "laptop");
        assert_eq!(device_label("pc", "pc"), "PC");
        assert_eq!(device_label("My Phone", "phone"), "My Phone");
        assert_eq!(device_label("PC", ""), "PC");
    }

    fn node(id: &str, kind: &str, state: &str) -> (String, N) {
        let mut n = N::new(id, id, kind, "10.10", "");
        n.set(state, None);
        (id.to_string(), n)
    }

    // --- only the topmost down node is the cause, everything below says "via" it
    #[test]
    fn causes_walk_up() {
        let nodes: Nodes = [node("router", "router", "down"), node("pve", "hypervisor", "down"), node("vm1", "vm", "down"), node("vm2", "vm", "up")].into_iter().collect();
        let edges: Edges = vec![("router".into(), "pve".into(), "lan".into()), ("pve".into(), "vm1".into(), "vm".into()), ("pve".into(), "vm2".into(), "vm".into())];
        let via = causes(&nodes, &edges);
        assert_eq!(via.get("vm1").map(String::as_str), Some("router"));
        assert_eq!(via.get("pve").map(String::as_str), Some("router"));
        assert!(!via.contains_key("router") && !via.contains_key("vm2"));
    }

    // --- switch down once most of at least SWITCH_MIN ports are silent, storm = warn, edges take the worse end
    #[test]
    fn switch_and_edges() {
        let mut nodes: Nodes = [node("a", "server", "down"), node("b", "server", "down"), node("c", "server", "down"), node("d", "server", "up")].into_iter().collect();
        let (id, mut sw) = node("switch", "switch", "up");
        sw.state = None;
        nodes.insert(id, sw);
        let edges: Edges = ["a", "b", "c", "d"].iter().map(|p| ("switch".to_string(), p.to_string(), "lan".to_string())).collect();
        switch_state(&mut nodes, &edges, None, 0);
        assert_eq!(nodes["switch"].state.as_ref().unwrap().0, if 4 >= SWITCH_MIN && 3.0 >= 4.0 * SWITCH_SHARE { "down" } else { "up" });
        let mut quiet: Nodes = [node("d", "server", "up")].into_iter().collect();
        let (id, mut sw) = node("switch", "switch", "up");
        sw.state = None;
        quiet.insert(id, sw);
        let e1: Edges = vec![("switch".into(), "d".into(), "lan".into())];
        switch_state(&mut quiet, &e1, Some((1000, STORM, 1, 5)), 1000);
        assert_eq!(quiet["switch"].state.as_ref().unwrap().0, "warn");
        let out = vec![json!({"id": "x", "state": "up"}), json!({"id": "y", "state": "down"}), json!({"id": "z", "state": "off"})];
        let e: Edges = vec![("x".into(), "y".into(), "lan".into()), ("x".into(), "z".into(), "vm".into()), ("y".into(), "x".into(), "lan".into()), ("x".into(), "x".into(), "lan".into())];
        let v = edge_states(&out, &e);
        assert_eq!(v.len(), 2);
        assert_eq!(v[0]["state"], "down");
        assert_eq!(v[1]["state"], "off");
    }

}
