use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use serde_json::{json, Value};
use sha2::Digest;
use std::{
    io::{BufRead, Write},
    path::PathBuf,
    sync::{Arc, Mutex},
};

type R<T> = Result<T, String>;

// --- accept only the pinned self-signed cert, empty pin = first contact
#[derive(Debug)]
struct Pin(String, Arc<Mutex<String>>);

impl ServerCertVerifier for Pin {
    fn verify_server_cert(&self, cert: &CertificateDer, _: &[CertificateDer], _: &ServerName, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, rustls::Error> {
        let fp: String = sha2::Sha256::digest(cert.as_ref()).iter().map(|b| format!("{b:02x}")).collect();
        *self.1.lock().unwrap() = fp.clone();
        if self.0.is_empty() || self.0 == fp {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::General("central certificate changed".into()))
        }
    }
    fn verify_tls12_signature(&self, m: &[u8], c: &CertificateDer, d: &rustls::DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(m, c, d, &rustls::crypto::ring::default_provider().signature_verification_algorithms)
    }
    fn verify_tls13_signature(&self, m: &[u8], c: &CertificateDer, d: &rustls::DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(m, c, d, &rustls::crypto::ring::default_provider().signature_verification_algorithms)
    }
    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        rustls::crypto::ring::default_provider().signature_verification_algorithms.supported_schemes()
    }
}

struct Api {
    url: String,
    token: String,
    seen: Arc<Mutex<String>>,
    agent: ureq::Agent,
}

fn cfg_path() -> PathBuf {
    if let Ok(p) = std::env::var("CENTRAL_BRIDGE_CONFIG") {
        return PathBuf::from(p);
    }
    let home = std::env::var("HOME").or_else(|_| std::env::var("USERPROFILE")).unwrap_or_default();
    PathBuf::from(home).join(".config/claude-central/bridge.json")
}

// --- holds the device token: only for us, also on a laptop with umask 022
fn save_cfg(p: &std::path::Path, body: &str) -> std::io::Result<()> {
    let mut o = std::fs::OpenOptions::new();
    o.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut o, 0o600);
    o.open(p)?.write_all(body.as_bytes())?;
    #[cfg(unix)]
    std::fs::set_permissions(p, std::os::unix::fs::PermissionsExt::from_mode(0o600))?;
    Ok(())
}

impl Api {
    fn new(url: &str, token: &str, pin: &str) -> Self {
        let seen = Arc::new(Mutex::new(String::new()));
        let tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(Pin(pin.into(), seen.clone())))
            .with_no_client_auth();
        let agent = ureq::AgentBuilder::new().tls_config(Arc::new(tls)).timeout(std::time::Duration::from_secs(40)).build();
        Self { url: url.trim_end_matches('/').into(), token: token.into(), seen, agent }
    }

    fn load() -> R<Self> {
        let c: Value = std::fs::read(cfg_path()).ok().and_then(|b| serde_json::from_slice(&b).ok()).ok_or("not paired, run: central pair <url> <code>")?;
        Ok(Self::new(c["url"].as_str().unwrap_or(""), c["token"].as_str().unwrap_or(""), c["pin"].as_str().unwrap_or("")))
    }

    fn call(&self, method: &str, path: &str, body: Option<Value>) -> R<Value> {
        let r = self.agent.request(method, &format!("{}{path}", self.url)).set("authorization", &format!("Bearer {}", self.token));
        let res = match body {
            Some(b) => r.send_json(b),
            None => r.call(),
        };
        match res {
            Ok(r) => r.into_json().map_err(|e| e.to_string()),
            Err(ureq::Error::Status(_, r)) => Err(r.into_string().unwrap_or_else(|_| "request failed".into())),
            Err(e) => Err(format!("central is not reachable: {e}")),
        }
    }

    // --- id, id prefix or name
    fn find(&self, key: &str) -> R<Value> {
        let all = self.call("GET", "/api/sessions", None)?;
        let hit: Vec<&Value> = all.as_array().into_iter().flatten().filter(|s| s["id"].as_str().is_some_and(|i| i.starts_with(key)) || s["name"] == key).collect();
        match hit.len() {
            1 => Ok(hit[0].clone()),
            0 => Err(format!("no session matches '{key}'")),
            _ => Err(format!("'{key}' matches several sessions, use the id")),
        }
    }
}

fn arg(i: &Value) -> String {
    ["command", "file_path", "pattern", "url", "query", "description", "prompt"].iter().find_map(|k| i[*k].as_str()).unwrap_or("").chars().take(200).collect()
}

fn line(s: &Value) -> String {
    let st = if s["pending"].as_u64().unwrap_or(0) > 0 { "needs approval" } else { s["status"].as_str().unwrap_or("") };
    let id = s["id"].as_str().unwrap_or("");
    format!("{}  {}  [{}] mode={} cwd={}\n    {}", id.get(..8).unwrap_or(id), s["name"].as_str().unwrap_or(""), st, s["mode"].as_str().unwrap_or(""), s["cwd"].as_str().unwrap_or(""), s["last"].as_str().unwrap_or(""))
}

fn sessions(api: &Api) -> R<String> {
    let all = api.call("GET", "/api/sessions", None)?;
    let v: Vec<String> = all.as_array().into_iter().flatten().map(line).collect();
    Ok(if v.is_empty() { "no sessions".into() } else { v.join("\n") })
}

fn transcript(api: &Api, key: &str, n: usize) -> R<String> {
    let s = api.find(key)?;
    let r = api.call("GET", &format!("/api/sessions/{}/events?limit={n}", s["id"].as_str().unwrap()), None)?;
    let mut out = vec![line(&r["session"])];
    for e in r["events"].as_array().into_iter().flatten() {
        let t = e["text"].as_str().unwrap_or("");
        out.push(match e["t"].as_str().unwrap_or("") {
            "user" => format!("> {t}"),
            "text" => t.to_string(),
            "tool" => format!("* {}({})", e["name"].as_str().unwrap_or(""), arg(&e["input"])),
            "result" => format!("  -> {}{}", if e["ok"] == false { "ERROR " } else { "" }, t.lines().take(6).collect::<Vec<_>>().join("\n     ")),
            "ask" => format!("[waiting for approval on the phone: {}({})]", e["tool"].as_str().unwrap_or(""), arg(&e["input"])),
            "ask_done" => format!("[{}]", if e["allow"] == true { "approved" } else { "denied" }),
            "done" => "[turn finished]".into(),
            "error" => format!("ERROR {t}"),
            _ => continue,
        });
    }
    Ok(out.join("\n"))
}

fn new_session(api: &Api, a: &Value) -> R<String> {
    let s = api.call("POST", "/api/sessions", Some(json!({"name": a["name"].as_str().unwrap_or(""), "cwd": a["cwd"].as_str().unwrap_or(""),
        "model": a["model"].as_str().unwrap_or(""), "mode": a["mode"].as_str().unwrap_or("default"), "prompt": a["prompt"].as_str().unwrap_or("")})))?;
    Ok(format!("started\n{}", line(&s)))
}

fn send(api: &Api, key: &str, text: &str) -> R<String> {
    let s = api.find(key)?;
    api.call("POST", &format!("/api/sessions/{}/message", s["id"].as_str().unwrap()), Some(json!({"text": text})))?;
    Ok(format!("sent to {}", s["name"].as_str().unwrap_or("")))
}

// --- mcp over stdio, so a local claude can hand work to central
fn tools() -> Value {
    let t = |name: &str, desc: &str, props: Value, req: Value| json!({"name": name, "description": desc, "inputSchema": {"type": "object", "properties": props, "required": req}});
    json!([
        t("central_sessions", "List the Claude Code sessions running on the always-on central server, with status and last activity.", json!({}), json!([])),
        t("central_new_session", "Start a new Claude Code session on the central server and give it a task. It keeps running when this machine is off; the user continues it from their phone. Approvals for risky actions happen on the phone, not here. Write the prompt as a complete, self-contained handover: the central session shares no context with this one.",
            json!({"prompt": {"type": "string", "description": "Full task description for the central session"}, "name": {"type": "string", "description": "Short session name"},
                "cwd": {"type": "string", "description": "Working directory on the central server, absolute or relative to its home"},
                "mode": {"type": "string", "enum": ["default", "plan"]}, "model": {"type": "string"}}), json!(["prompt"])),
        t("central_send", "Send a follow-up message to an existing session on the central server.", json!({"session": {"type": "string", "description": "Session id, id prefix or name"}, "text": {"type": "string"}}), json!(["session", "text"])),
        t("central_read", "Read the recent transcript of a session on the central server.", json!({"session": {"type": "string", "description": "Session id, id prefix or name"}, "last": {"type": "integer", "description": "How many recent events, default 40"}}), json!(["session"])),
    ])
}

fn mcp() -> R<()> {
    let out = std::io::stdout();
    for l in std::io::stdin().lock().lines() {
        let Ok(l) = l else { break };
        let Ok(m) = serde_json::from_str::<Value>(&l) else { continue };
        if m["id"].is_null() {
            continue;
        }
        let res = match m["method"].as_str().unwrap_or("") {
            "initialize" => Ok(json!({"protocolVersion": m["params"]["protocolVersion"].as_str().unwrap_or("2025-06-18"), "capabilities": {"tools": {}},
                "serverInfo": {"name": "central", "version": env!("CARGO_PKG_VERSION")}})),
            "ping" => Ok(json!({})),
            "tools/list" => Ok(json!({"tools": tools()})),
            "tools/call" => {
                let a = &m["params"]["arguments"];
                let r = Api::load().and_then(|api| match m["params"]["name"].as_str().unwrap_or("") {
                    "central_sessions" => sessions(&api),
                    "central_new_session" => new_session(&api, a),
                    "central_send" => send(&api, a["session"].as_str().unwrap_or(""), a["text"].as_str().unwrap_or("")),
                    "central_read" => transcript(&api, a["session"].as_str().unwrap_or(""), a["last"].as_u64().unwrap_or(40) as usize),
                    _ => Err("unknown tool".into()),
                });
                Ok(match r {
                    Ok(t) => json!({"content": [{"type": "text", "text": t}]}),
                    Err(e) => json!({"content": [{"type": "text", "text": e}], "isError": true}),
                })
            }
            _ => Err(json!({"code": -32601, "message": "method not found"})),
        };
        let msg = match res {
            Ok(r) => json!({"jsonrpc": "2.0", "id": m["id"], "result": r}),
            Err(e) => json!({"jsonrpc": "2.0", "id": m["id"], "error": e}),
        };
        let mut o = out.lock();
        let _ = writeln!(o, "{msg}");
        let _ = o.flush();
    }
    Ok(())
}

fn run(a: &[String]) -> R<String> {
    let rest = |n: usize| a.get(n..).map(|x| x.join(" ")).unwrap_or_default();
    match a.first().map(String::as_str) {
        Some("pair") => {
            // --- --fp <sha256> (printed by `centrald pair bridge`): the code only goes to that certificate
            const USAGE: &str = "usage: central pair <url> <code> [name] [--fp <fingerprint>]";
            let mut pos = vec![];
            let mut fp = String::new();
            let mut it = a[1..].iter();
            while let Some(x) = it.next() {
                if x == "--fp" {
                    fp = it.next().ok_or(USAGE)?.trim().to_lowercase().replace(':', "");
                } else {
                    pos.push(x.clone());
                }
            }
            let (url, code) = (pos.first().ok_or(USAGE)?, pos.get(1).ok_or(USAGE)?);
            let url = if url.contains("://") { url.clone() } else { format!("https://{url}") };
            let api = Api::new(&url, "", &fp);
            let r = api.call("POST", "/api/pair", Some(json!({"code": code, "name": pos.get(2).cloned().unwrap_or_else(|| "laptop".into()), "kind": "pc"})))?;
            let p = cfg_path();
            std::fs::create_dir_all(p.parent().unwrap()).map_err(|e| e.to_string())?;
            let pin = api.seen.lock().unwrap().clone();
            save_cfg(&p, &json!({"url": api.url, "token": r["token"], "pin": pin}).to_string()).map_err(|e| e.to_string())?;
            let check = if fp.is_empty() && !pin.is_empty() { format!("\nfingerprint {pin}\n(not checked, compare it with the one centrald printed or pass --fp next time)") } else { String::new() };
            Ok(format!("paired as {} ({}){check}", r["name"].as_str().unwrap_or(""), r["role"].as_str().unwrap_or("")))
        }
        Some("sessions") | Some("ls") => sessions(&Api::load()?),
        Some("new") => {
            let mut o = json!({});
            let mut i = 1;
            while i + 1 < a.len() && a[i].starts_with("--") {
                o[a[i].trim_start_matches("--")] = json!(a[i + 1]);
                i += 2;
            }
            o["prompt"] = json!(rest(i));
            new_session(&Api::load()?, &o)
        }
        Some("send") => send(&Api::load()?, a.get(1).ok_or("usage: central send <session> <text>")?, &rest(2)),
        Some("read") => transcript(&Api::load()?, a.get(1).ok_or("usage: central read <session> [n]")?, a.get(2).and_then(|n| n.parse().ok()).unwrap_or(40)),
        Some("mcp") => mcp().map(|_| String::new()),
        _ => Ok("central pair <url> <code> [name] [--fp <fingerprint>]\ncentral sessions\ncentral new [--name N] [--cwd DIR] [--mode M] [--model M] <prompt>\ncentral send <session> <text>\ncentral read <session> [n]\ncentral mcp".into()),
    }
}

fn main() {
    let a: Vec<String> = std::env::args().skip(1).collect();
    match run(&a) {
        Ok(s) => {
            // --- `central read x | head` closes the pipe early, that is fine
            if !s.is_empty() {
                let _ = writeln!(std::io::stdout(), "{s}");
            }
        }
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(1);
        }
    }
}
