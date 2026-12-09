// --- usage pace: percent of the 5h limit over the last hour -> when it runs out at this rate.
// same for the week, over the last two days, with the samples on disk so an update does not wipe them
use serde_json::{json, Value};
use std::path::Path;
use std::sync::Mutex;

// (time ms, percent, reset ms) of the session limit
static SEEN: Mutex<Vec<(u64, f64, u64)>> = Mutex::new(Vec::new());
// same for weekly_all, None = not read from disk yet
static WEEK: Mutex<Option<Vec<(u64, f64, u64)>>> = Mutex::new(None);

const HOUR: u64 = 3_600_000;
const MIN_SPAN: u64 = 10 * 60_000;
const WEEK_EVERY: u64 = 10 * 60_000;
const WEEK_SPAN: u64 = 6 * HOUR;
const WEEK_KEEP: u64 = 48 * HOUR;
const WEEK_FILE: &str = "pace-week.json";

// --- remember this sample, add "pace" (ms) to the session and week limits when they run out before the reset
pub fn note(mut v: Value, now: u64, data: &Path) -> Value {
    week(&mut v, now, data);
    let Some(l) = v["limits"].as_array_mut().and_then(|a| a.iter_mut().find(|l| l["kind"] == "session")) else { return v };
    let (Some(p), Some(reset)) = (l["percent"].as_f64(), crate::resume::reset_ms(l)) else { return v };
    let mut s = SEEN.lock().unwrap();
    // --- new 5h window or old samples: gone
    s.retain(|x| x.2.abs_diff(reset) < 120_000 && now.saturating_sub(x.0) <= HOUR);
    if s.last().is_none_or(|x| now - x.0 >= 60_000) {
        s.push((now, p, reset));
    }
    if let Some(eta) = eta(&s, now, p, reset) {
        l["pace"] = json!(eta);
    }
    v
}

// --- the week: a sample every 10 min, the last 48 h, projection only after 6 h of samples
fn week(v: &mut Value, now: u64, data: &Path) {
    let Some(l) = v["limits"].as_array_mut().and_then(|a| a.iter_mut().find(|l| l["kind"] == "weekly_all")) else { return };
    let (Some(p), Some(reset)) = (l["percent"].as_f64(), crate::resume::reset_ms(l)) else { return };
    let f = data.join(WEEK_FILE);
    let mut g = WEEK.lock().unwrap();
    let s = g.get_or_insert_with(|| std::fs::read(&f).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default());
    if week_push(s, now, p, reset) {
        let _ = crate::put_private(&f, &serde_json::to_vec(&*s).unwrap_or_default());
    }
    if let Some(eta) = span_eta(s, now, p, reset, WEEK_SPAN) {
        l["pace"] = json!(eta);
    }
}

// --- true when the list changed (then it goes to disk)
fn week_push(s: &mut Vec<(u64, f64, u64)>, now: u64, p: f64, reset: u64) -> bool {
    let n = s.len();
    // a new week (reset moved) or the usage went down: start over
    s.retain(|x| x.2.abs_diff(reset) < 120_000 && now.saturating_sub(x.0) <= WEEK_KEEP && x.1 <= p);
    let mut changed = s.len() != n;
    if s.last().is_none_or(|x| now.saturating_sub(x.0) >= WEEK_EVERY) {
        s.push((now, p, reset));
        changed = true;
    }
    changed
}

fn eta(s: &[(u64, f64, u64)], now: u64, p: f64, reset: u64) -> Option<u64> {
    span_eta(s, now, p, reset, MIN_SPAN)
}

fn span_eta(s: &[(u64, f64, u64)], now: u64, p: f64, reset: u64, min: u64) -> Option<u64> {
    let &(t0, p0, _) = s.first()?;
    if now.saturating_sub(t0) < min || p <= p0 || p >= 100.0 {
        return None;
    }
    let rate = (p - p0) / (now - t0) as f64;
    let at = now + ((100.0 - p) / rate) as u64;
    (at < reset).then_some(at)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn projects_only_before_reset() {
        let m = 60_000;
        // 10 % in 20 min, 60 % now -> 40 % left = 80 min
        assert_eq!(eta(&[(0, 50.0, 0)], 20 * m, 60.0, 200 * m), Some(100 * m));
        assert_eq!(eta(&[(0, 50.0, 0)], 20 * m, 60.0, 90 * m), None);
        assert_eq!(eta(&[(0, 50.0, 0)], 5 * m, 60.0, 200 * m), None);
        assert_eq!(eta(&[(0, 60.0, 0)], 20 * m, 60.0, 200 * m), None);
    }

    #[test]
    fn note_adds_pace() {
        let m = 60_000;
        let u = |p: f64| json!({"limits": [{"kind": "session", "percent": p, "resets_at": 10_000_000_000_000u64}]});
        let base = 1_800_000_000_000;
        let d = std::env::temp_dir().join(format!("pace-test-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&d);
        assert!(note(u(10.0), base, &d)["limits"][0]["pace"].is_null());
        let v = note(u(20.0), base + 30 * m, &d);
        assert_eq!(v["limits"][0]["pace"], base + 30 * m + 240 * m);
    }

    #[test]
    fn week_needs_six_hours() {
        let h = HOUR;
        let reset = 100 * h;
        let mut s = vec![];
        // 2 % per hour from 50 %: 25 h left, reset 60 h away -> runs out first
        for i in 0..=8u64 {
            week_push(&mut s, i * h, 50.0 + 2.0 * i as f64, reset);
        }
        assert_eq!(span_eta(&s, 8 * h, 66.0, reset, WEEK_SPAN), Some(8 * h + 17 * h));
        // only 3 h of samples -> nothing yet
        assert_eq!(span_eta(&s[5..], 8 * h, 66.0, reset, WEEK_SPAN), None);
        // flat -> nothing
        assert_eq!(span_eta(&[(0, 66.0, reset)], 8 * h, 66.0, reset, WEEK_SPAN), None);
        // would last past the reset -> nothing
        assert_eq!(span_eta(&s, 8 * h, 66.0, 20 * h, WEEK_SPAN), None);
    }

    #[test]
    fn week_starts_over() {
        let h = HOUR;
        let mut s = vec![(0, 70.0, 50 * h), (h, 72.0, 50 * h)];
        // new week: other reset, lower percent
        assert!(week_push(&mut s, 2 * h, 3.0, 218 * h));
        assert_eq!(s, vec![(2 * h, 3.0, 218 * h)]);
        // within 10 min: no new sample, nothing to write
        assert!(!week_push(&mut s, 2 * h + 60_000, 3.5, 218 * h));
        // older than 48 h falls out
        week_push(&mut s, 51 * h, 30.0, 218 * h);
        assert_eq!(s.len(), 1);
    }

    #[test]
    fn week_survives_restart() {
        let h = HOUR;
        let d = std::env::temp_dir().join(format!("pace-week-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&d);
        let base = 1_800_000_000_000u64;
        let reset = base + 100 * h;
        let u = |p: f64| json!({"limits": [{"kind": "weekly_all", "percent": p, "resets_at": reset}]});
        note(u(40.0), base, &d);
        // centrald restarts: the samples come back from the file
        *WEEK.lock().unwrap() = None;
        let v = note(u(52.0), base + 6 * h, &d);
        assert_eq!(v["limits"][0]["pace"], base + 6 * h + 24 * h);
        let _ = std::fs::remove_dir_all(&d);
    }
}
