#!/usr/bin/env bash
# --- setup on the server itself: run as root inside a checkout of this repo, asks for everything once.
# run it again to change a value (enter keeps the old one). nothing secret ends up in the repo:
#   /etc/claude-central.env              address, claude token, file server (root 600)
#   <data>/update.json                   update repo + github token (root 600)
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run as root: sudo bash deploy/setup.sh"; exit 1; }
cd "$(dirname "$0")/.."
SRC=$PWD
U=central
H=/home/$U
ENVF=/etc/claude-central.env
DATA=$H/.local/share/claude-central

# --- old value from the env file, so a second run only changes what you type
old() { [ -f "$ENVF" ] && sed -n "s/^$1=//p" "$ENVF" | tail -1 || true; }
ask() { # ask <text> <default> -> answer or default
  local a; read -r -p "$1${2:+ [$2]}: " a; printf '%s' "${a:-$2}"
}
secret() { # secret <text> <is-set> -> answer, empty = keep
  local a; read -r -s -p "$1${2:+ [set, enter keeps it]}: " a; echo >&2; printf '%s' "$a"
}

echo "== claude-central setup"
BIND=$(ask "listen address" "$(old CENTRAL_BIND || true)")
BIND=${BIND:-0.0.0.0:7878}

echo
echo "claude login: either a long-lived token from 'claude setup-token' (any machine),"
echo "or leave it empty and log in once interactively at the end."
OT=$(old CLAUDE_CODE_OAUTH_TOKEN)
T=$(secret "claude oauth token (optional)" "$OT")
OT=${T:-$OT}

echo
echo "updates: owner/repo whose github releases the server and app install (empty = no auto update)."
OLDREPO=""; [ -f "$DATA/update.json" ] && OLDREPO=$(sed -n 's/.*"repo": *"\([^"]*\)".*/\1/p' "$DATA/update.json")
REPO=$(ask "update repo" "$OLDREPO")
GT=""
if [ -n "$REPO" ]; then
  OLDGT=""; [ -f "$DATA/update.json" ] && OLDGT=$(sed -n 's/.*"token": *"\([^"]*\)".*/\1/p' "$DATA/update.json")
  T=$(secret "github token, read-only, only for a private repo (optional)" "$OLDGT")
  GT=${T:-$OLDGT}
fi

echo
echo "file-reptile file server (optional): lets sessions open vault paths."
FR=$(ask "file server url, e.g. http://fileserver.lan" "$(old CENTRAL_FR_URL)")
if [ -n "$FR" ]; then
  KEYF=$H/.config/fr-central/key
  T=$(secret "file server central key" "$([ -s "$KEYF" ] && echo 1)")
  if [ -n "$T" ]; then install -d -o "$U" -g "$U" -m 700 "$(dirname "$KEYF")"; (umask 077; printf '%s' "$T" > "$KEYF"); chown "$U": "$KEYF"; fi
fi

# --- user, rust, claude code: every step skips itself when done
export DEBIAN_FRONTEND=noninteractive
command -v cc >/dev/null && command -v git >/dev/null && command -v curl >/dev/null || {
  apt-get update -qq && apt-get install -y -qq build-essential pkg-config git curl ca-certificates openssh-client >/dev/null
}
id "$U" >/dev/null 2>&1 || useradd -m -s /bin/bash "$U"
runuser -l "$U" -c "test -x ~/.cargo/bin/cargo || curl -fsS https://sh.rustup.rs | sh -s -- -y -q --profile minimal >/dev/null"
runuser -l "$U" -c "test -x ~/.local/bin/claude || curl -fsSL https://claude.ai/install.sh | bash >/dev/null"

# --- env file: root only, the unit reads it
(umask 077; {
  echo "CENTRAL_BIND=$BIND"
  [ -n "$OT" ] && echo "CLAUDE_CODE_OAUTH_TOKEN=$OT"
  [ -n "$FR" ] && echo "CENTRAL_FR_URL=$FR"
  true
} > "$ENVF")

# --- build + install, same steps as deploy.sh
echo "== building (first time takes a few minutes)"
mkdir -p "$H/src" "$H/bin"
tar cf - --exclude=target --exclude=app Cargo.toml Cargo.lock centrald bridge deploy | tar xf - -C "$H/src"
chown -R "$U": "$H/src" "$H/bin"
runuser -l "$U" -c "cd src && cargo build --release --locked -p centrald 2>&1 | grep -E '^(error|warning)|Finished' | head -40"
cp "$H/src/deploy/claude-central.service" /etc/systemd/system/
install -m 755 "$H/src/deploy/centrald-guard.sh" "$H/bin/centrald-guard"
mkdir -p /root/.ssh "$H/.ssh" && chmod 700 /root/.ssh
if ! grep -qs "central.conf" /root/.ssh/config; then
  { printf "Include %s/.ssh/central.conf\n" "$H"; cat /root/.ssh/config 2>/dev/null || true; } > /root/.ssh/config.new
  mv -f /root/.ssh/config.new /root/.ssh/config && chmod 600 /root/.ssh/config
fi
for f in central.conf central-hosts.conf; do touch "$H/.ssh/$f" && chown root:root "$H/.ssh/$f" && chmod 600 "$H/.ssh/$f"; done

# --- update config straight into the data folder
install -d -m 700 "$DATA"
if [ -n "$REPO" ]; then
  python3 -c 'import json,sys; print(json.dumps({"repo": sys.argv[1], "token": sys.argv[2]}))' "$REPO" "$GT" > "$DATA/update.json"
  chmod 600 "$DATA/update.json"
fi
# --- web app: from a local flutter build if there is one, otherwise the first update brings it
[ -d "$SRC/app/build/web" ] && { rm -rf "$DATA/web"; cp -r "$SRC/app/build/web" "$DATA/web"; }

systemctl daemon-reload
systemctl stop claude-central 2>/dev/null || true
cp "$H/src/target/release/centrald" "$H/bin/centrald"
systemctl enable -q --now claude-central
sleep 2
systemctl is-active claude-central

# --- no token: log in once, as root with central's home (that is where the service looks)
if [ -z "$OT" ] && [ ! -s "$H/.claude/.credentials.json" ]; then
  echo
  echo "== claude login: type /login, finish it in the browser, then /exit"
  env HOME="$H" "$H/.local/bin/claude" || true
fi

echo
echo "== pair your phone: in the app enter <this server>:${BIND##*:} and this code"
env HOME="$H" "$H/bin/centrald" pair
