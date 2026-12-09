#!/usr/bin/env bash
# copy sources to the server, build as user central, restart the service
# works on a fresh debian/ubuntu box too: creates the user and installs rust + claude code
set -e
HOST=${1:?usage: deploy.sh root@<server>}
cd "$(dirname "$0")/.."

# --- first run on a new box, every step skips itself when already done
ssh -o BatchMode=yes "$HOST" '
  set -e
  export DEBIAN_FRONTEND=noninteractive
  command -v cc >/dev/null && command -v git >/dev/null && command -v curl >/dev/null || {
    apt-get update -qq && apt-get install -y -qq build-essential pkg-config git curl ca-certificates openssh-client >/dev/null
  }
  id central >/dev/null 2>&1 || useradd -m -s /bin/bash central
  runuser -l central -c "test -x ~/.cargo/bin/cargo || curl -fsS https://sh.rustup.rs | sh -s -- -y -q --profile minimal >/dev/null"
  runuser -l central -c "test -x ~/.local/bin/claude || curl -fsSL https://claude.ai/install.sh | bash >/dev/null"
  runuser -l central -c "~/.cargo/bin/cargo --version; ~/.local/bin/claude --version"'

tar czf - --mtime='2020-01-01' Cargo.toml centrald bridge deploy | ssh -o BatchMode=yes "$HOST" '
  set -e
  mkdir -p /home/central/src /home/central/bin && tar xzf - -C /home/central/src && chown -R central: /home/central/src /home/central/bin
  runuser -l central -c "cd src && cargo build --release -p centrald 2>&1 | grep -E \"^(error|warning)|^ +--> |Finished\" | head -40"
  cp /home/central/src/deploy/claude-central.service /etc/systemd/system/
  install -m 755 /home/central/src/deploy/centrald-guard.sh /home/central/bin/centrald-guard
  # --- service runs as root: ssh reads roots own config, so point it at centrals host list + key
  mkdir -p /root/.ssh && chmod 700 /root/.ssh
  # --- include goes first, after a Host line it would only apply to that host
  if ! grep -qs "central.conf" /root/.ssh/config; then
    { printf "Include /home/central/.ssh/central.conf\\n"; cat /root/.ssh/config 2>/dev/null || true; } > /root/.ssh/config.new
    mv -f /root/.ssh/config.new /root/.ssh/config && chmod 600 /root/.ssh/config
  fi
  # --- ssh refuses included files owned by another user; central-hosts.conf = hosts from the app, central.conf = by hand + include
  for f in central.conf central-hosts.conf; do touch /home/central/.ssh/$f && chown root:root /home/central/.ssh/$f && chmod 600 /home/central/.ssh/$f; done
  ln -sfn /home/central/.ssh/claude_central_ed25519 /root/.ssh/claude_central_ed25519
  ln -sfn /home/central/.ssh/claude_central_ed25519.pub /root/.ssh/claude_central_ed25519.pub
  systemctl daemon-reload
  systemctl stop claude-central 2>/dev/null || true
  runuser -l central -c "cp src/target/release/centrald bin/centrald"
  systemctl enable -q --now claude-central
  sleep 1; systemctl is-active claude-central; journalctl -u claude-central -n 3 --no-pager -o cat'

# web build of the app, served by centrald itself
if [ -d app/build/web ]; then
  tar czf - -C app/build web | ssh -o BatchMode=yes "$HOST" '
    D=/home/central/.local/share/claude-central
    mkdir -p $D && rm -rf $D/web && tar xzf - -C $D && chown -R central: $D/web && chmod 700 $D && chmod -f 600 $D/tls.key $D/*.json; echo "web app updated"'
fi
