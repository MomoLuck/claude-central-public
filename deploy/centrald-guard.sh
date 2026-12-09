#!/usr/bin/env bash
# ExecStartPre of claude-central: an auto update that never comes up goes back to centrald.bak
# centrald writes .update-pending after an update and removes it after 60 s up
B=${1:-/home/central/bin/centrald}
D=$(dirname "$B")
P=$D/.update-pending
[ -f "$P" ] || exit 0
echo start >> "$P"
[ "$(grep -c '^start$' "$P")" -le 3 ] && exit 0
v=$(head -1 "$P" | tr -cd '0-9.')
if [ -f "$B.bak" ]; then
  mv -f "$B" "$B.broken-${v:-x}"
  cp -p "$B.bak" "$B"
  echo "$v" > "$D/.update-skip"
  echo "guard: ${v:-update} did not start 3 times, rolled back to centrald.bak"
  # --- an older centrald knows no guest accounts: their tokens would pass as phones and their sessions run as root
  G=${CENTRAL_DATA:-/home/central/.local/share/claude-central}
  python3 -I - "$G" <<'PY' || true
import json, sys, os, time
d = sys.argv[1]
def strip(f, keep):
    p = os.path.join(d, f)
    try: v = json.load(open(p))
    except Exception: return
    out = [x for x in v if keep(x)]
    if len(out) != len(v):
        os.rename(p, f"{p}.guest-{int(time.time())}")
        json.dump(out, open(p, "w"), indent=2); os.chmod(p, 0o600)
strip("devices.json", lambda x: x.get("role") != "guest")
strip("sessions.json", lambda x: not x.get("owner"))
PY
else
  echo "guard: ${v:-update} did not start, no centrald.bak to roll back to"
fi
rm -f "$P"
