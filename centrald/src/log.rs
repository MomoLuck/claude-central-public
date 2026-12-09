// --- event log of a session: the last events in ram, the jsonl on disk cut back to a tail,
// the cut-off part goes into <id>.old.jsonl.gz. event numbers (n) stay global, the app indexes by them
use serde_json::{json, Value};
use std::{
    collections::{HashSet, VecDeque},
    io::{BufRead, Write},
    path::{Path, PathBuf},
};

pub const MEM_KEEP: usize = 2000;
const MEM_MAX: usize = 2500;
const FILE_KEEP: usize = 5000;
const FILE_MAX: usize = 10000;
const ARCHIVE_MAX: u64 = 32 << 20;

pub struct Log {
    // n of ev[0]
    pub base: u64,
    pub ev: Vec<Value>,
    lines: usize,
}

pub fn path(data: &Path, id: &str) -> PathBuf {
    data.join("sessions").join(format!("{id}.jsonl"))
}

pub fn archive(p: &Path) -> PathBuf {
    p.with_extension("old.jsonl.gz")
}

// --- streams the file: `each` sees every event (open asks etc.), only the last `keep` stay,
// sorted by n, doubles dropped, holes filled with skip (index == n - base must hold)
pub fn read(p: &Path, keep: usize, mut each: impl FnMut(&Value)) -> (Vec<Value>, usize) {
    let Ok(f) = std::fs::File::open(p) else { return (vec![], 0) };
    let mut lines = 0;
    let mut ev: VecDeque<Value> = VecDeque::new();
    for l in std::io::BufReader::new(f).lines().map_while(Result::ok) {
        lines += 1;
        if let Ok(v) = serde_json::from_str::<Value>(&l) {
            if v["n"].is_u64() {
                each(&v);
                ev.push_back(v);
                if ev.len() > keep {
                    ev.pop_front();
                }
            }
        }
    }
    let mut ev: Vec<Value> = ev.into();
    ev.sort_by_key(|e| e["n"].as_u64());
    let mut seen = HashSet::new();
    ev.retain(|e| seen.insert(e["n"].as_u64()));
    let mut out: Vec<Value> = Vec::with_capacity(ev.len());
    for e in ev {
        let n = e["n"].as_u64().unwrap();
        let last = out.last().and_then(|x| x["n"].as_u64());
        // absurd jump = broken numbers, start over there instead of filling millions of holes
        if last.is_some_and(|l| n - l > FILE_MAX as u64) {
            out.clear();
        }
        while let Some(l) = out.last().and_then(|x| x["n"].as_u64()).filter(|l| l + 1 < n) {
            out.push(json!({"t": "skip", "n": l + 1}));
        }
        out.push(e);
    }
    (out, lines)
}

// --- events [from, to) still on disk (older than the ram window)
pub fn older(p: &Path, from: u64, to: u64) -> Vec<Value> {
    let mut hit = vec![];
    read(p, 0, |e| {
        if e["n"].as_u64().is_some_and(|n| n >= from && n < to) {
            hit.push(e.clone());
        }
    });
    hit.sort_by_key(|e| e["n"].as_u64());
    hit.dedup_by_key(|e| e["n"].as_u64());
    hit
}

fn private(p: &Path, append: bool) -> std::io::Result<std::fs::File> {
    let mut o = std::fs::OpenOptions::new();
    o.create(true);
    if append {
        o.append(true);
    } else {
        o.write(true).truncate(true);
    }
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut o, 0o600);
    o.open(p)
}

// --- keep the last `keep` lines, the rest is appended to the gz archive (new one past 32 mb), streamed
fn compact(p: &Path, keep: usize) -> std::io::Result<usize> {
    let total = std::io::BufReader::new(std::fs::File::open(p)?).lines().count();
    if total <= keep {
        return Ok(total);
    }
    let cut = total - keep;
    let gz = archive(p);
    let fresh = std::fs::metadata(&gz).map(|m| m.len() > ARCHIVE_MAX).unwrap_or(false);
    let mut z = flate2::write::GzEncoder::new(std::io::BufWriter::new(private(&gz, !fresh)?), flate2::Compression::fast());
    let tmp = p.with_extension("tmp");
    let mut t = std::io::BufWriter::new(private(&tmp, false)?);
    for (i, l) in std::io::BufReader::new(std::fs::File::open(p)?).lines().enumerate() {
        let l = l?;
        if i < cut {
            writeln!(z, "{l}")?;
        } else {
            writeln!(t, "{l}")?;
        }
    }
    z.finish()?.flush()?;
    t.flush()?;
    drop(t);
    std::fs::rename(&tmp, p)?;
    Ok(keep)
}

impl Log {
    // --- from a full read: ram keeps the tail, a big file is cut back right away
    pub fn new(p: Option<&Path>, mut ev: Vec<Value>, mut lines: usize) -> Self {
        if let Some(p) = p.filter(|_| lines > FILE_MAX) {
            match compact(p, FILE_KEEP) {
                Ok(k) => lines = k,
                Err(e) => eprintln!("compact {}: {e}", p.display()),
            }
        }
        let base = ev.first().and_then(|e| e["n"].as_u64()).unwrap_or(0);
        let mut l = Log { base, ev: vec![], lines };
        if ev.len() > MEM_KEEP {
            let cut = ev.len() - MEM_KEEP;
            ev.drain(..cut);
            l.base += cut as u64;
        }
        l.ev = ev;
        l
    }

    pub fn next(&self) -> u64 {
        self.base + self.ev.len() as u64
    }

    // --- events [from, to) that are in ram
    pub fn range(&self, from: u64, to: u64) -> &[Value] {
        let a = from.max(self.base).min(self.next()) - self.base;
        let b = to.max(self.base).min(self.next()) - self.base;
        &self.ev[a as usize..(b as usize).max(a as usize)]
    }

    // --- caller holds the lock: n, ram and file stay in the same order
    pub fn add(&mut self, p: Option<&Path>, ev: Value) {
        if let Some(p) = p {
            if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(p) {
                let _ = writeln!(f, "{ev}");
                self.lines += 1;
            }
            if self.lines > FILE_MAX {
                self.lines = match compact(p, FILE_KEEP) {
                    Ok(k) => k,
                    Err(e) => {
                        eprintln!("compact {}: {e}", p.display());
                        FILE_KEEP
                    }
                };
            }
        }
        self.ev.push(ev);
        if self.ev.len() > MEM_MAX {
            let cut = self.ev.len() - MEM_KEEP;
            self.ev.drain(..cut);
            self.base += cut as u64;
        }
    }

    // --- event n changed afterwards (ticked checkbox): same n + ts in ram, its line in the file rewritten (tmp + rename)
    pub fn replace(&mut self, p: Option<&Path>, ev: Value) -> std::io::Result<()> {
        let n = ev["n"].as_u64().ok_or_else(|| std::io::Error::other("no n"))?;
        if n < self.base || n >= self.next() {
            return Err(std::io::Error::other("not in ram"));
        }
        if let Some(p) = p {
            let tmp = p.with_extension("tmp");
            let mut t = std::io::BufWriter::new(private(&tmp, false)?);
            for l in std::io::BufReader::new(std::fs::File::open(p)?).lines() {
                let l = l?;
                let hit = serde_json::from_str::<Value>(&l).is_ok_and(|v| v["n"].as_u64() == Some(n));
                if hit {
                    writeln!(t, "{ev}")?;
                } else {
                    writeln!(t, "{l}")?;
                }
            }
            t.flush()?;
            drop(t);
            std::fs::rename(&tmp, p)?;
        }
        self.ev[(n - self.base) as usize] = ev;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp() -> PathBuf {
        let d = std::env::temp_dir().join(format!("cc-log-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(d.join("sessions")).unwrap();
        path(&d, "s")
    }

    #[test]
    fn bounded_and_numbered() {
        let p = tmp();
        let mut l = Log::new(Some(&p), vec![], 0);
        for i in 0..12000u64 {
            let n = l.next();
            assert_eq!(n, i);
            l.add(Some(&p), json!({"t": "text", "n": n}));
        }
        assert!(l.ev.len() <= MEM_MAX);
        assert_eq!(l.next(), 12000);
        assert_eq!(l.range(11990, 12000).len(), 10);
        assert_eq!(l.range(11990, 12000)[0]["n"], 11990);
        assert!(l.range(0, 10).is_empty());
        let (ev, lines) = read(&p, usize::MAX, |_| {});
        assert!((FILE_KEEP..=FILE_MAX).contains(&lines));
        assert_eq!(ev.last().unwrap()["n"], 11999);
        // archive holds the head
        let gz = std::fs::File::open(archive(&p)).unwrap();
        let mut s = String::new();
        std::io::Read::read_to_string(&mut flate2::read::MultiGzDecoder::new(gz), &mut s).unwrap();
        assert_eq!(s.lines().count() + lines, 12000);
        let old = older(&p, 9000, 9010);
        assert_eq!(old.len(), 10);
        // reload continues the numbering
        let l2 = Log::new(Some(&p), ev, lines);
        assert_eq!(l2.next(), 12000);
        assert_eq!(l2.ev.len(), MEM_KEEP);
        std::fs::remove_dir_all(p.parent().unwrap().parent().unwrap()).unwrap();
    }

    #[test]
    fn read_sorts_and_fills() {
        let p = tmp();
        std::fs::write(&p, "{\"n\":0}\n{\"n\":2}\nbroken\n{\"n\":1}\n{\"n\":1}\n{\"n\":5}\n").unwrap();
        let (ev, lines) = read(&p, usize::MAX, |_| {});
        assert_eq!(lines, 6);
        let ns: Vec<u64> = ev.iter().map(|e| e["n"].as_u64().unwrap()).collect();
        assert_eq!(ns, vec![0, 1, 2, 3, 4, 5]);
        assert_eq!(ev[3]["t"], "skip");
        std::fs::remove_dir_all(p.parent().unwrap().parent().unwrap()).unwrap();
    }

    // --- replaced event survives a reload, the others stay as they were
    #[test]
    fn replace_rewrites_one_line() {
        let p = tmp();
        let mut l = Log::new(Some(&p), vec![], 0);
        for i in 0..5u64 {
            l.add(Some(&p), json!({"t": "text", "n": i, "text": format!("t{i}")}));
        }
        l.replace(Some(&p), json!({"t": "text", "n": 3, "text": "new"})).unwrap();
        assert!(l.replace(Some(&p), json!({"t": "text", "n": 9})).is_err());
        assert_eq!(l.ev[3]["text"], "new");
        let (ev, lines) = read(&p, usize::MAX, |_| {});
        assert_eq!(lines, 5);
        assert_eq!(ev[3]["text"], "new");
        assert_eq!(ev[4]["text"], "t4");
        std::fs::remove_dir_all(p.parent().unwrap().parent().unwrap()).unwrap();
    }
}
