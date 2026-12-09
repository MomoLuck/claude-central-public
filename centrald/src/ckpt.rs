// --- undo a turn: snapshot of the session folder before each turn, in a git dir of our own
// (data/ckpt/<sid>), the project's own .git is never touched
use std::{
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, Instant},
};

const KEEP: usize = 20;
const MAX_BYTES: u64 = 50 << 20;
const MAX_FILES: u64 = 5000;
// --- slower than this and claude may already be writing: the snapshot is not trusted
pub const MAX_WAIT: Duration = Duration::from_secs(3);
const SKIP: [&str; 5] = [".git", "node_modules", "target", ".venv", "__pycache__"];

pub fn dir(data: &Path, sid: &str) -> PathBuf {
    data.join("ckpt").join(sid)
}

// --- a guest's snapshots live in its own home and git runs in its jail: root never reads or writes guest files
pub fn guest_dir(owner: &str, sid: &str) -> PathBuf {
    crate::accounts::home(owner).join(".central/ckpt").join(sid)
}

// --- where the snapshots of one session are, and who runs git on them ("" = central itself)
#[derive(Clone)]
pub struct Repo {
    pub g: PathBuf,
    pub guest: String,
}

impl Repo {
    pub fn of(app: &crate::App, s: &crate::session::Session) -> Repo {
        let owner = s.meta.lock().unwrap().owner.clone();
        let g = if owner.is_empty() { dir(&app.data, &s.id()) } else { guest_dir(&owner, &s.id()) };
        Repo { g, guest: owner }
    }
}

// --- small folder (walk stops early) or a git checkout; never / or a home dir
pub fn eligible(cwd: &Path, home: &Path) -> bool {
    let Ok(c) = std::fs::canonicalize(cwd) else { return false };
    let home = std::fs::canonicalize(home).unwrap_or(home.to_path_buf());
    if c.parent().is_none() || c == home || c == Path::new("/home/central") || c == Path::new("/root") {
        return false;
    }
    if c.ancestors().any(|a| a.join(".git").exists()) {
        return true;
    }
    let (mut files, mut bytes) = (0u64, 0u64);
    small(&c, &mut files, &mut bytes)
}

fn small(d: &Path, files: &mut u64, bytes: &mut u64) -> bool {
    let Ok(rd) = std::fs::read_dir(d) else { return true };
    for e in rd.flatten() {
        let Ok(t) = e.file_type() else { continue };
        if t.is_dir() {
            if SKIP.contains(&e.file_name().to_str().unwrap_or("")) {
                continue;
            }
            if !small(&e.path(), files, bytes) {
                return false;
            }
        } else if t.is_file() {
            *files += 1;
            *bytes += e.metadata().map(|m| m.len()).unwrap_or(0);
            if *files > MAX_FILES || *bytes > MAX_BYTES {
                return false;
            }
        }
    }
    true
}

fn git(r: &Repo, cwd: &Path, args: &[&str]) -> Result<String, String> {
    let g = &r.g;
    let mut c = if r.guest.is_empty() {
        Command::new("git")
    } else {
        let mut c = crate::accounts::jail(&r.guest, &cwd.to_string_lossy(), &[])?;
        c.arg("git").env("GIT_CONFIG_GLOBAL", "/dev/null");
        c
    };
    let o = c
        .args(["-c", "safe.directory=*", "-c", "core.autocrlf=false"])
        .args(args)
        .current_dir(cwd)
        .env("GIT_DIR", g)
        .env("GIT_WORK_TREE", cwd)
        .env("GIT_INDEX_FILE", g.join("index"))
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .envs([("GIT_AUTHOR_NAME", "central"), ("GIT_AUTHOR_EMAIL", "central@localhost"), ("GIT_COMMITTER_NAME", "central"), ("GIT_COMMITTER_EMAIL", "central@localhost")])
        .output()
        .map_err(|e| format!("git: {e}"))?;
    if !o.status.success() {
        return Err(String::from_utf8_lossy(&o.stderr).trim().chars().take(300).collect());
    }
    Ok(String::from_utf8_lossy(&o.stdout).trim().to_string())
}

fn tree(r: &Repo, cwd: &Path) -> Result<String, String> {
    let g = &r.g;
    if !g.join("HEAD").exists() {
        let ex = SKIP.map(|s| format!("{s}/\n")).concat();
        if r.guest.is_empty() {
            std::fs::create_dir_all(g).map_err(|e| e.to_string())?;
            git(r, cwd, &["init", "-q"])?;
            std::fs::write(g.join("info").join("exclude"), ex).map_err(|e| e.to_string())?;
        } else {
            let c = cwd.to_string_lossy();
            crate::accounts::jail_run(&r.guest, &c, "/usr/bin/mkdir", &["-p", "--", &g.to_string_lossy()], None)?;
            git(r, cwd, &["init", "-q"])?;
            crate::accounts::jail_run(&r.guest, &c, "/usr/bin/dd", &[&format!("of={}", g.join("info/exclude").display()), "status=none"], Some(ex.as_bytes()))?;
        }
    }
    git(r, cwd, &["add", "-A", "--", ":/"])?;
    git(r, cwd, &["write-tree"])
}

// --- right before a turn goes to claude, at most MAX_WAIT; event "ckpt" tells the app undo is possible
// (after sending, claude could already be writing and the snapshot would catch its changes)
pub async fn before_turn(app: &crate::App, s: &crate::session::Session, n: u64) {
    // --- guest folders: root never walks or copies them (symlinks), no undo there
    if s.hidden {
        return;
    }
    let (cwd, owner) = {
        let m = s.meta.lock().unwrap();
        (PathBuf::from(&m.cwd), m.owner.clone())
    };
    let r = Repo::of(app, s);
    // eligible() only looks at names and sizes (no symlink is followed), fine as root in a guest folder too
    let home = if owner.is_empty() { app.home.clone() } else { crate::accounts::home(&owner) };
    let job = tokio::task::spawn_blocking(move || if eligible(&cwd, &home) { snap(&r, &cwd, n).map(|_| true) } else { Ok(false) });
    match tokio::time::timeout(MAX_WAIT, job).await {
        Ok(Ok(Ok(true))) => {
            *s.ckpt_turn.lock().unwrap() = Some(n);
            s.push(app, serde_json::json!({"t": "ckpt", "turn": n}));
        }
        Ok(Ok(Err(e))) => eprintln!("checkpoint {}: {e}", s.id()),
        _ => {}
    }
}

// --- turn over: what it changed as "3 files +42 -7" under its end, nothing when it changed nothing
pub async fn after_turn(app: &crate::App, s: &crate::session::Session) {
    let Some(n) = s.ckpt_turn.lock().unwrap().take() else { return };
    let cwd = PathBuf::from(s.meta.lock().unwrap().cwd.clone());
    let r = Repo::of(app, s);
    match tokio::task::spawn_blocking(move || stat(&r, &cwd, n)).await {
        Ok(Ok((files, add, del))) if files > 0 => {
            s.push(app, serde_json::json!({"t": "diff", "turn": n, "files": files, "add": add, "del": del}));
        }
        Ok(Err(e)) => eprintln!("diffstat {}: {e}", s.id()),
        _ => {}
    }
}

// --- end of turn n kept as refs/after/<n>; (files, lines added, lines removed)
pub fn stat(g: &Repo, cwd: &Path, n: u64) -> Result<(usize, u64, u64), String> {
    let old = git(g, cwd, &["rev-parse", &format!("refs/turns/{n}^{{tree}}")])?;
    let now = tree(g, cwd)?;
    let h = git(g, cwd, &["commit-tree", &now, "-m", &format!("after {n}")])?;
    git(g, cwd, &["update-ref", &format!("refs/after/{n}"), &h])?;
    Ok(numstat(&git(g, cwd, &["diff", "--numstat", "--no-renames", &old, &now])?))
}

fn numstat(ns: &str) -> (usize, u64, u64) {
    let (mut files, mut add, mut del) = (0, 0, 0);
    for l in ns.lines() {
        let mut p = l.split('\t');
        files += 1;
        add += p.next().and_then(|x| x.parse::<u64>().ok()).unwrap_or(0);
        del += p.next().and_then(|x| x.parse::<u64>().ok()).unwrap_or(0);
    }
    (files, add, del)
}

// --- net change from the start of turn a to the end of turn b (a night of turns as one)
pub fn range_stat(g: &Repo, cwd: &Path, a: u64, b: u64) -> Result<(usize, u64, u64), String> {
    Ok(numstat(&git(g, cwd, &["diff", "--numstat", "--no-renames", &format!("refs/turns/{a}"), &format!("refs/after/{b}")])?))
}

// --- the whole diff of turns a..=b, for the viewer
pub fn diff(g: &Repo, cwd: &Path, a: u64, b: u64) -> Result<String, String> {
    git(g, cwd, &["diff", "--no-renames", "--no-color", "--no-ext-diff", &format!("refs/turns/{a}"), &format!("refs/after/{b}")]).map_err(|_| "no diff for this turn".to_string())
}

// --- before turn n; Err = no undo for this turn
pub fn snap(g: &Repo, cwd: &Path, n: u64) -> Result<(), String> {
    let t0 = Instant::now();
    let t = tree(g, cwd)?;
    let h = git(g, cwd, &["commit-tree", &t, "-m", &format!("turn {n}")])?;
    if t0.elapsed() > MAX_WAIT {
        return Err("snapshot too slow".into());
    }
    git(g, cwd, &["update-ref", &format!("refs/turns/{n}"), &h])?;
    let mut all: Vec<u64> = git(g, cwd, &["for-each-ref", "--format=%(refname:lstrip=2)", "refs/turns"])?.lines().filter_map(|l| l.parse().ok()).collect();
    all.sort_unstable();
    if all.len() > KEEP {
        for old in &all[..all.len() - KEEP] {
            git(g, cwd, &["update-ref", "-d", &format!("refs/turns/{old}")])?;
            let _ = git(g, cwd, &["update-ref", "-d", &format!("refs/after/{old}")]);
        }
        let _ = git(g, cwd, &["gc", "--prune=now", "--quiet"]);
    }
    Ok(())
}

#[cfg(test)]
fn has(g: &Repo, cwd: &Path, n: u64) -> bool {
    git(g, cwd, &["rev-parse", "--verify", "-q", &format!("refs/turns/{n}")]).is_ok()
}

// --- folder back to how it was before turn n: changed files restored, new files deleted.
// the state right before the undo stays in refs/undo/last, so a mistake can be fixed by hand
pub fn restore(g: &Repo, cwd: &Path, n: u64) -> Result<(usize, usize), String> {
    let old = git(g, cwd, &["rev-parse", &format!("refs/turns/{n}^{{tree}}")]).map_err(|_| "no snapshot for this turn".to_string())?;
    let now = tree(g, cwd)?;
    let h = git(g, cwd, &["commit-tree", &now, "-m", "before undo"])?;
    git(g, cwd, &["update-ref", "refs/undo/last", &h])?;
    let added = git(g, cwd, &["diff", "--name-only", "--no-renames", "--diff-filter=A", &old, &now])?;
    let changed = git(g, cwd, &["diff", "--name-only", "--no-renames", "--diff-filter=MDT", &old, &now])?.lines().count();
    let mut gone = 0;
    for f in added.lines().filter(|l| !l.is_empty()) {
        let p = cwd.join(f);
        let ok = if g.guest.is_empty() {
            std::fs::remove_file(&p).is_ok()
        } else {
            crate::accounts::jail_run(&g.guest, &cwd.to_string_lossy(), "/usr/bin/rm", &["-f", "--", &p.to_string_lossy()], None).is_ok()
        };
        if ok {
            gone += 1;
        }
    }
    if changed > 0 {
        git(g, cwd, &["checkout", "-q", &old, "--", ":/"])?;
    }
    Ok((changed, gone))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp() -> PathBuf {
        let d = std::env::temp_dir().join(format!("ckpt-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(d.join("w/sub")).unwrap();
        d
    }

    #[test]
    fn undo_restores_and_deletes() {
        let d = tmp();
        let (w, g) = (d.join("w"), Repo { g: d.join("g"), guest: String::new() });
        std::fs::write(w.join("a.txt"), "a").unwrap();
        std::fs::write(w.join("sub/b.txt"), "b").unwrap();
        snap(&g, &w, 3).unwrap();
        assert!(has(&g, &w, 3));
        std::fs::write(w.join("a.txt"), "changed").unwrap();
        std::fs::remove_file(w.join("sub/b.txt")).unwrap();
        std::fs::write(w.join("new.txt"), "new").unwrap();
        assert_eq!(restore(&g, &w, 3).unwrap(), (2, 1));
        assert_eq!(std::fs::read_to_string(w.join("a.txt")).unwrap(), "a");
        assert_eq!(std::fs::read_to_string(w.join("sub/b.txt")).unwrap(), "b");
        assert!(!w.join("new.txt").exists());
        assert!(restore(&g, &w, 4).is_err());
        snap(&g, &w, 5).unwrap();
        std::fs::write(w.join("a.txt"), "a\nb\n").unwrap();
        std::fs::write(w.join("n2.txt"), "x\n").unwrap();
        assert_eq!(stat(&g, &w, 5).unwrap(), (2, 3, 1));
        let patch = diff(&g, &w, 5, 5).unwrap();
        assert!(patch.contains("+b") && patch.contains("n2.txt"), "{patch}");
        assert!(diff(&g, &w, 6, 6).is_err());
        // two turns as one: the file touched twice counts once
        snap(&g, &w, 6).unwrap();
        std::fs::write(w.join("a.txt"), "a\nb\nc\n").unwrap();
        assert_eq!(stat(&g, &w, 6).unwrap(), (1, 1, 0));
        assert_eq!(range_stat(&g, &w, 5, 6).unwrap(), (2, 4, 1));
        assert!(diff(&g, &w, 5, 6).unwrap().contains("+c"));
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn keeps_last_20() {
        let d = tmp();
        let (w, g) = (d.join("w"), Repo { g: d.join("g"), guest: String::new() });
        for n in 0..25 {
            std::fs::write(w.join("a.txt"), n.to_string()).unwrap();
            snap(&g, &w, n).unwrap();
        }
        assert!(!has(&g, &w, 4));
        assert!(has(&g, &w, 5));
        assert!(has(&g, &w, 24));
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn who_gets_snapshots() {
        let d = tmp();
        assert!(eligible(&d.join("w"), Path::new("/nonexistent-home")));
        assert!(!eligible(Path::new("/"), Path::new("/x")));
        assert!(!eligible(&d.join("w"), &d.join("w")));
        assert!(!eligible(Path::new("/home/central"), Path::new("/x")));
        for i in 0..=MAX_FILES {
            std::fs::write(d.join(format!("w/sub/{i}")), "").unwrap();
        }
        assert!(!eligible(&d.join("w"), Path::new("/x")));
        std::fs::remove_dir_all(d).unwrap();
    }
}
