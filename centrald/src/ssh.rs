// --- hosts from the app live in their own file, central.conf only includes it
// hand-written blocks in central.conf (e.g. push aliases) are never touched
use serde::{Deserialize, Serialize};
use std::path::Path;

pub const KEY: &str = "claude_central_ed25519";
const GEN: &str = "central-hosts.conf";

#[derive(Clone, Serialize, Deserialize)]
pub struct Host {
    pub name: String,
    pub user: String,
    pub host: String,
    #[serde(default = "p22")]
    pub port: u16,
}
fn p22() -> u16 {
    22
}

// --- one shared master per host: the checker and every `ssh <host>` in a session reuse it
// absolute paths, ssh resolves ~ via passwd (root -> /root), not via $HOME
fn block(h: &Host, home: &Path, data: &Path) -> String {
    format!(
        "Host {}\n  HostName {}\n  User {}\n  Port {}\n  IdentityFile {}\n  ControlMaster auto\n  ControlPath {}/%C\n  ControlPersist 10m\n  ServerAliveInterval 15\n  ServerAliveCountMax 3\n\n",
        h.name,
        h.host,
        h.user,
        h.port,
        home.join(".ssh").join(KEY).display(),
        mux_dir(data).display()
    )
}

// --- sockets live here, root-only; ssh does not create the dir itself
pub fn mux_dir(data: &Path) -> std::path::PathBuf {
    data.join("ssh")
}

pub fn mux_prep(data: &Path) -> std::io::Result<()> {
    let d = mux_dir(data);
    std::fs::create_dir_all(&d)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

pub fn conf(home: &Path) -> std::path::PathBuf {
    home.join(".ssh").join("central.conf")
}

// --- old centrald wrote its blocks straight into central.conf, exactly in this shape
fn old_block(l: &[&str]) -> bool {
    l.len() >= 5
        && l[0].starts_with("Host ")
        && l[1].starts_with("  HostName ")
        && l[2].starts_with("  User ")
        && l[3].starts_with("  Port ")
        && l[4] == format!("  IdentityFile ~/.ssh/{KEY}")
}

// --- include first: after a Host line it would only apply to that host
// absolute path: root reads this file through its own ~/.ssh, a relative one would miss
fn merge(old: &str, inc: &str) -> String {
    let lines: Vec<&str> = old.lines().collect();
    let mut keep: Vec<&str> = vec![];
    let mut i = 0;
    while i < lines.len() {
        if old_block(&lines[i..]) {
            i += 5;
            while i < lines.len() && lines[i].trim().is_empty() {
                i += 1;
            }
            continue;
        }
        if lines[i].trim() != inc {
            keep.push(lines[i]);
        }
        i += 1;
    }
    let rest = keep.join("\n");
    let rest = rest.trim_matches('\n');
    if rest.is_empty() {
        format!("{inc}\n")
    } else {
        format!("{inc}\n\n{rest}\n")
    }
}

// --- atomic, keeps owner + mode of the file it replaces (ssh rejects foreign or writable configs)
fn put(p: &Path, body: &str, like: Option<&std::fs::Metadata>) -> std::io::Result<()> {
    if std::fs::read_to_string(p).is_ok_and(|c| c == body) {
        return Ok(());
    }
    let tmp = p.with_extension("tmp");
    std::fs::write(&tmp, body)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let mode = like.map(|m| m.mode() & 0o644).unwrap_or(0o600);
        std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(mode))?;
        if let Some(m) = like {
            let _ = std::os::unix::fs::chown(&tmp, Some(m.uid()), Some(m.gid()));
        }
    }
    #[cfg(not(unix))]
    let _ = like;
    std::fs::rename(tmp, p)
}

// --- a test instance (own CENTRAL_DATA) shares $HOME: it must not rewrite the real hosts (24.11.: emptied them, every app down)
pub fn sync(home: &Path, data: &Path, hosts: &[Host]) -> std::io::Result<()> {
    mux_prep(data)?;
    if data != home.join(".local/share/claude-central") {
        return Ok(());
    }
    let dir = home.join(".ssh");
    std::fs::create_dir_all(&dir)?;
    let (conf, gen) = (conf(home), dir.join(GEN));
    let meta = std::fs::metadata(&conf).ok();
    put(&gen, &hosts.iter().map(|h| block(h, home, data)).collect::<String>(), meta.as_ref())?;
    let old = std::fs::read_to_string(&conf).unwrap_or_default();
    put(&conf, &merge(&old, &format!("Include {}", gen.display())), meta.as_ref())?;
    let main = dir.join("config");
    let cur = std::fs::read_to_string(&main).unwrap_or_default();
    if !cur.contains("Include central.conf") {
        std::fs::write(&main, format!("Include central.conf\n{cur}"))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const INC: &str = "Include /h/.ssh/central-hosts.conf";

    #[test]
    fn keeps_hand_written_blocks() {
        let old = "\nHost github-cc\n  HostName github.com\n  User git\n  IdentityFile /h/.ssh/cc\n  IdentitiesOnly yes\n";
        let new = merge(old, INC);
        assert!(new.starts_with(&format!("{INC}\n\nHost github-cc\n")));
        assert!(new.contains("IdentitiesOnly yes"));
        assert_eq!(merge(&new, INC), new);
    }

    #[test]
    fn moves_old_generated_blocks_out() {
        let b = format!("Host box\n  HostName 10.0.0.1\n  User root\n  Port 22\n  IdentityFile ~/.ssh/{KEY}\n\n");
        let old = format!("{b}Host github-cc\n  HostName github.com\n  User git\n\n{b}");
        let new = merge(&old, INC);
        assert!(!new.contains("Host box"));
        assert!(new.contains("Host github-cc\n  HostName github.com\n  User git"));
        assert_eq!(merge("", INC), format!("{INC}\n"));
    }

    #[test]
    fn block_shares_one_master() {
        let h = Host { name: "box".into(), user: "root".into(), host: "10.0.0.1".into(), port: 2222 };
        let b = block(&h, Path::new("/h"), Path::new("/d"));
        assert!(b.starts_with("Host box\n  HostName 10.0.0.1\n  User root\n  Port 2222\n"));
        assert!(b.contains(&format!("  IdentityFile /h/.ssh/{KEY}\n")));
        assert!(b.contains("  ControlMaster auto\n  ControlPath /d/ssh/%C\n  ControlPersist 10m\n"));
        assert!(!old_block(&b.lines().collect::<Vec<_>>()));
    }
}
