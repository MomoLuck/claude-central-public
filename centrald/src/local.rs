// --- models on the pc gpu: claude code talks to ollama through pc-llm on 127.0.0.1:11434 (wakes the pc,
// keeps it awake, lets go when idle). a model name with a ':' ("gemma4:12b") is one of those
use tokio::process::Command;

pub const URL: &str = "http://127.0.0.1:11434";
// must match NUM_CTX in pc-llm: ollama copy "cc-<model>" with this context
pub const CTX: u32 = 32768;

pub fn is_local(m: &str) -> bool {
    m.contains(':')
}

// --- name of the ollama copy with the bigger context, "gemma4:12b" -> "cc-gemma4-12b"
pub fn alias(m: &str) -> String {
    format!("cc-{}", m.replace([':', '.'], "-"))
}

// --- point the claude process at ollama: every model slot (also the small one for titles) goes local,
// the token beats the subscription login, the real window makes it compact in time
pub fn apply(c: &mut Command, m: &str) {
    let a = alias(m);
    c.env("ANTHROPIC_BASE_URL", URL).env("ANTHROPIC_AUTH_TOKEN", "ollama");
    for k in ["ANTHROPIC_MODEL", "ANTHROPIC_SMALL_FAST_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL"] {
        c.env(k, &a);
    }
    c.env("CLAUDE_CODE_MAX_CONTEXT_TOKENS", CTX.to_string()).env("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        assert!(is_local("gemma4:12b") && !is_local("opus") && !is_local("") && !is_local("claude-opus-5-5[1m]"));
        assert_eq!(alias("gemma4:12b"), "cc-gemma4-12b");
        assert_eq!(alias("qwen3.5:35b-a3b"), "cc-qwen3-5-35b-a3b");
    }
}
