// --- tokens used on this machine, summed from claude's own transcripts (~/.claude/projects/**.jsonl)
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    sync::Mutex,
    time::{Duration, SystemTime},
};

const DAY: u64 = 86_400_000;
const DAYS: u64 = 7;

#[derive(Clone, Default)]
struct Use {
    ts: u64,
    // claude's conversation id + model family ("Opus")
    sid: String,
    model: String,
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
}

// --- per file: size + mtime it was read at, and its messages by id
type FileCache = HashMap<PathBuf, (u64, SystemTime, HashMap<String, Use>)>;

#[derive(Default)]
pub struct Tokens {
    files: Mutex<FileCache>,
}

pub fn ms(iso: &str) -> Option<u64> {
    // --- 2026-11-20T23:29:20.254Z, utc only
    let b = iso.as_bytes();
    if b.len() < 19 || b[4] != b'-' || b[10] != b'T' {
        return None;
    }
    let n = |a: usize, z: usize| iso.get(a..z)?.parse::<i64>().ok();
    let (y, mo, d, h, mi, s) = (n(0, 4)?, n(5, 7)?, n(8, 10)?, n(11, 13)?, n(14, 16)?, n(17, 19)?);
    let frac = iso.get(20..23).and_then(|f| f.parse::<i64>().ok()).unwrap_or(0);
    // --- days since epoch (howard hinnant's civil_from_days, inverted)
    let (y, mo) = if mo <= 2 { (y - 1, mo + 9) } else { (y, mo - 3) };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * mo + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    u64::try_from(((days * 24 + h) * 60 + mi) * 60_000 + s * 1000 + frac).ok()
}

// --- claude-opus-5-5 -> Opus, claude-3-5-haiku-x -> Haiku, unknown -> as is
fn family(m: &str) -> String {
    let Some(rest) = m.strip_prefix("claude-") else { return m.to_string() };
    let Some(w) = rest.split('-').find(|w| w.chars().next().is_some_and(|c| c.is_ascii_alphabetic())) else { return m.to_string() };
    let mut c = w.chars();
    c.next().map(|f| f.to_ascii_uppercase().to_string() + c.as_str()).unwrap_or_default()
}

fn read(p: &Path) -> HashMap<String, Use> {
    let mut out = HashMap::new();
    let Ok(f) = std::fs::File::open(p) else { return out };
    for line in BufReader::new(f).lines().map_while(Result::ok) {
        if !line.contains("\"usage\"") || !line.contains("\"assistant\"") {
            continue;
        }
        let Ok(v) = serde_json::from_str::<Value>(&line) else { continue };
        let m = &v["message"];
        let (Some(id), Some(ts)) = (m["id"].as_str(), v["timestamp"].as_str().and_then(ms)) else { continue };
        let u = &m["usage"];
        let g = |k: &str| u[k].as_u64().unwrap_or(0);
        // --- one message is logged once per content block, same id -> last one wins
        let sid = v["sessionId"].as_str().unwrap_or("").to_string();
        let model = family(m["model"].as_str().unwrap_or(""));
        out.insert(id.to_string(), Use { ts, sid, model, input: g("input_tokens"), output: g("output_tokens"), cache_read: g("cache_read_input_tokens"), cache_write: g("cache_creation_input_tokens") });
    }
    out
}

fn walk(dir: &Path, depth: u32, since: SystemTime, out: &mut Vec<(PathBuf, u64, SystemTime)>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let Ok(md) = e.metadata() else { continue };
        let p = e.path();
        if md.is_dir() && depth > 0 {
            walk(&p, depth - 1, since, out);
        } else if md.is_file() && p.extension().is_some_and(|x| x == "jsonl") {
            let mt = md.modified().unwrap_or(SystemTime::UNIX_EPOCH);
            if mt >= since {
                out.push((p, md.len(), mt));
            }
        }
    }
}

impl Tokens {
    // --- totals for 24h + 7d, one bucket per day (oldest first), 7d per session + per model.
    // owners: claude conversation id -> (central session id, name). blocking, call from spawn_blocking
    pub fn scan(&self, home: &Path, now: u64, owners: &HashMap<String, (String, String)>) -> Value {
        let since = SystemTime::now() - Duration::from_millis(DAY * (DAYS + 1));
        let mut found = vec![];
        walk(&home.join(".claude/projects"), 3, since, &mut found);
        let mut files = self.files.lock().unwrap();
        files.retain(|p, _| found.iter().any(|(f, ..)| f == p));
        for (p, size, mt) in found {
            if files.get(&p).is_some_and(|(s, t, _)| *s == size && *t == mt) {
                continue;
            }
            files.insert(p.clone(), (size, mt, read(&p)));
        }
        // --- the same message id can show up in a resumed session's file too
        let mut all: HashMap<&str, &Use> = HashMap::new();
        for (_, _, m) in files.values() {
            for (id, u) in m {
                all.insert(id, u);
            }
        }
        sum(all.into_values(), now, owners)
    }
}

const TOP: usize = 8;

fn sum<'a>(all: impl Iterator<Item = &'a Use>, now: u64, owners: &HashMap<String, (String, String)>) -> Value {
    let start = now.saturating_sub(DAY * DAYS);
    let mut days = vec![Use::default(); DAYS as usize];
    let (mut day, mut week) = (Use::default(), Use::default());
    let mut msgs = 0u64;
    let add = |a: &mut Use, u: &Use| {
        a.input += u.input;
        a.output += u.output;
        a.cache_read += u.cache_read;
        a.cache_write += u.cache_write;
    };
    let mut by_sess: HashMap<&str, (&str, u64)> = HashMap::new();
    let mut by_model: HashMap<&str, u64> = HashMap::new();
    let mut other = 0u64;
    for u in all.filter(|u| u.ts >= start && u.ts <= now) {
        let t = u.input + u.output + u.cache_read + u.cache_write;
        match owners.get(&u.sid) {
            Some((id, name)) => by_sess.entry(id).or_insert((name, 0)).1 += t,
            None => other += t,
        }
        if !u.model.is_empty() && !u.model.starts_with('<') && t > 0 {
            *by_model.entry(&u.model).or_default() += t;
        }
        add(&mut week, u);
        msgs += 1;
        if u.ts >= now - DAY {
            add(&mut day, u);
        }
        add(&mut days[((u.ts - start) / DAY).min(DAYS - 1) as usize], u);
    }
    let mut sess: Vec<_> = by_sess.into_iter().collect();
    sess.sort_by(|a, b| b.1.1.cmp(&a.1.1).then(a.0.cmp(b.0)));
    other += sess.iter().skip(TOP).map(|s| s.1.1).sum::<u64>();
    let mut by_session: Vec<Value> = sess.iter().take(TOP).filter(|s| s.1.1 > 0).map(|(id, (name, t))| json!({"sid": id, "name": name, "total": t})).collect();
    if other > 0 {
        by_session.push(json!({"sid": null, "name": "other", "total": other}));
    }
    let mut models: Vec<_> = by_model.into_iter().collect();
    models.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(b.0)));
    let j = |u: &Use| json!({"input": u.input, "output": u.output, "cache_read": u.cache_read, "cache_write": u.cache_write, "total": u.input + u.output + u.cache_read + u.cache_write});
    json!({"day": j(&day), "week": j(&week), "messages": msgs,
        "days": days.iter().enumerate().map(|(i, u)| { let mut v = j(u); v["start"] = json!(start + i as u64 * DAY); v }).collect::<Vec<_>>(),
        "by_session": by_session,
        "by_model": models.iter().map(|(m, t)| json!({"model": m, "total": t})).collect::<Vec<_>>()})
}

#[cfg(test)]
mod t {
    use super::*;

    fn line(id: &str, sid: &str, model: &str, ts: &str, out: u64) -> String {
        json!({"type": "assistant", "sessionId": sid, "timestamp": ts, "message": {"id": id, "model": model, "usage": {"input_tokens": 1, "output_tokens": out, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0}}}).to_string()
    }

    #[test]
    fn family_names() {
        assert_eq!(family("claude-opus-5-5"), "Opus");
        assert_eq!(family("claude-haiku-5-5"), "Haiku");
        assert_eq!(family("claude-3-5-sonnet-20241022"), "Sonnet");
        assert_eq!(family("<synthetic>"), "<synthetic>");
    }

    #[test]
    fn per_session_and_model() {
        let home = std::env::temp_dir().join(format!("cc-tokens-{}", std::process::id()));
        let dir = home.join(".claude/projects/-p");
        std::fs::create_dir_all(dir.join("c1/subagents")).unwrap();
        let ts = "2026-11-20T12:00:00.000Z";
        let now = ms(ts).unwrap() + 1000;
        // --- c1 = session a before /clear, c2 = after, c3 nobody's; m1 logged twice (two content blocks + resumed file)
        let a = [line("m1", "c1", "claude-opus-5-5", ts, 9), line("m1", "c1", "claude-opus-5-5", ts, 99), line("m2", "c2", "claude-opus-5-5", ts, 49)].join("\n");
        std::fs::write(dir.join("c1.jsonl"), a).unwrap();
        std::fs::write(dir.join("c2.jsonl"), line("m1", "c1", "claude-opus-5-5", ts, 99)).unwrap();
        std::fs::write(dir.join("c1/subagents/agent-x.jsonl"), line("m3", "c1", "claude-haiku-5-5", ts, 19)).unwrap();
        std::fs::write(dir.join("c3.jsonl"), [line("m4", "c3", "claude-opus-5-5", ts, 29), line("m5", "c3", "<synthetic>", ts, 0)].join("\n")).unwrap();
        let owners: HashMap<String, (String, String)> = [("c1", "a"), ("c2", "a")].iter().map(|(c, s)| (c.to_string(), (s.to_string(), "alpha".to_string()))).collect();
        let v = Tokens::default().scan(&home, now, &owners);
        std::fs::remove_dir_all(&home).unwrap();
        assert_eq!(v["week"]["total"], 100 + 50 + 20 + 30 + 1);
        assert_eq!(v["by_session"], json!([{"sid": "a", "name": "alpha", "total": 170}, {"sid": null, "name": "other", "total": 31}]));
        assert_eq!(v["by_model"], json!([{"model": "Opus", "total": 180}, {"model": "Haiku", "total": 20}]));
    }

    #[test]
    fn top_eight_then_other() {
        let now = 10 * DAY;
        let mut owners = HashMap::new();
        let mut all = vec![];
        for i in 0..10u64 {
            owners.insert(format!("c{i}"), (format!("s{i}"), format!("n{i}")));
            all.push(Use { ts: now - 1, sid: format!("c{i}"), model: "Opus".into(), output: 10 + i, ..Default::default() });
        }
        all.push(Use { ts: now - 1, sid: "laptop".into(), model: "Opus".into(), output: 5, ..Default::default() });
        // --- older than 7 days: not counted anywhere
        all.push(Use { ts: now - 8 * DAY, sid: "c0".into(), model: "Opus".into(), output: 1000, ..Default::default() });
        let v = sum(all.iter(), now, &owners);
        let s = v["by_session"].as_array().unwrap();
        assert_eq!(s.len(), 9);
        assert_eq!(s[0], json!({"sid": "s9", "name": "n9", "total": 19}));
        assert_eq!(s[7]["sid"], "s2");
        assert_eq!(s[8], json!({"sid": null, "name": "other", "total": 10 + 11 + 5}));
        assert_eq!(v["by_model"][0]["total"], (10..20).sum::<u64>() + 5);
    }

    #[test]
    fn iso() {
        assert_eq!(ms("1970-01-01T00:00:01.500Z"), Some(1500));
        assert_eq!(ms("2026-11-20T23:29:20.254Z"), Some(1_795_217_360_254));
        assert_eq!(ms("nope"), None);
    }
}
