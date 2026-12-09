#!/usr/bin/env bash
# release gate: the built centrald has to start and serve the web app, in a throwaway home
# usage: start-check.sh <centrald> <web dir>
set -u
BIN=$(realpath "${1:?centrald}")
WEB=$(realpath "${2:?web dir}")
PORT=${CHECK_PORT:-17878}

# --- one start: plain http and tls (prod runs tls, that server is built separately)
check() {
  local tls=$1 url=$2 T PID ok=0
  T=$(mktemp -d)
  mkdir -p "$T/apps" "$T/pages"
  HOME=$T CENTRAL_BIND=127.0.0.1:$PORT CENTRAL_TLS=$tls CENTRAL_WEB=$WEB CENTRAL_APPS=$T/apps CENTRAL_PAGES=$T/pages CENTRAL_CLAUDE=/bin/false \
    "$BIN" > "$T/out.log" 2>&1 &
  PID=$!
  for _ in $(seq 1 40); do
    kill -0 $PID 2>/dev/null || break
    if [ "$(curl -sk -o /dev/null -w '%{http_code}' "$url")" = 200 ]; then ok=1; break; fi
    sleep 0.5
  done
  # --- still alive a moment later: no panic in a task spawned right after start
  [ $ok = 1 ] && sleep 3 && { kill -0 $PID 2>/dev/null || ok=0; }
  kill $PID 2>/dev/null; wait $PID 2>/dev/null
  cat "$T/out.log"
  rm -rf "$T"
  [ $ok = 1 ]
}

if check 0 "http://127.0.0.1:$PORT/" && check 1 "https://127.0.0.1:$PORT/"; then echo "start check ok"; else echo "start check FAILED: centrald did not come up"; exit 1; fi
