---
name: app-adapter
description: Connect an app or server to claude-central so it shows up under Hosts > Apps with status, uptime graph, metrics and action buttons (update, restart, logs...). Use when the user asks to "connect", "anbinden", "add an integration / Anbindung" for some app, service or host, or to change an existing adapter.
---

# app-adapter

An app is a folder `/etc/claude-central/apps/<id>/` (root-owned, mode 755 or
stricter, `<id>` = letters, digits, `-`, `_`) with two files. centrald picks up
new folders within ~5 s, no restart needed.

## app.json

```json
{
  "name": "file-reptile",
  "interval": 60,
  "actions": [
    {"id": "check", "label": "Check for update"},
    {"id": "update", "label": "Update now", "confirm": "Install the newest release and restart?"},
    {"id": "restart", "label": "Restart", "confirm": "Restart the service?", "danger": true},
    {"id": "logs", "label": "Recent log"}
  ]
}
```

Only actions listed here can be started from the app (paired phone/pc role).

Optional `"host": "<name>"` = the host name from the Hosts page (hosts.json) the
app runs on; the page then shows the app directly under that machine.

Optional autofix: `"autofix": true` -> when the app goes down, central starts a
visible session "fix <name> HH:MM" (cwd = home, mode auto, no questions) with
status, error note and the `logs` action output, goal = bring it back online.
`"autofix_hint"` is added to its first message. No pause between fixes (an app can
break again soon for another reason), but never two at once per app; optional
`"autofix_cooldown_min"` > 0 adds one. Fix sessions sit in the "auto-fixes" folder.
If other apps are down at the same time, every fix session is told about the
others and central passes each one's final verdict to those still at work
(shared cause like shared proxy -> one says "root cause proxy1, not us").

Delete in the app moves the folder to `apps-removed/<id>-<date>` next to the
apps folder (history stays). Re-evaluate starts a session that reviews the
adapter against what runs on the host now.

## adapter (executable, any language, no args from users)

- `adapter status` -> print ONE json object to stdout, exit 0:

```json
{
  "v": 1,
  "up": true,
  "ms": 42,
  "version": "1.2.1",
  "subtitle": "files.example.com",
  "metrics": [
    {"label": "Disk free", "value": "632 GB", "pct": 2},
    {"label": "Vaults", "value": "2"}
  ],
  "notes": [{"level": "warn", "text": "Update available: v1.2.2"}]
}
```

  `up` = the app works the way its users reach it: for anything public that means
  through the public URL (proxy, DNS, TLS included), not just "service active on the box".
  `ms` = response time of that check. If it's down, say in an `error` note where it breaks
  (e.g. "not reachable from outside, service is running"). `pct` (0-100) draws a small bar. `level` is
  `info`, `warn` or `error`. Everything except `up` is optional.
  Exit non-zero or invalid json = "unknown" (adapter broke), which does NOT count
  as downtime. Two `up: false` in a row = one alert "<name> down — <error note>"
  (also in quiet hours), the first `up: true` after = "<name> back after 1h 16m". Keep it fast (timeout 25 s), one ssh round trip per run.
- `adapter action <id>` -> do it, print plain text for the user (shown in a
  mono box), exit 0 = ok. Timeout 10 min. Output is capped at 64 KB.

## Rules

- Values read short and calm: one value per metric, or two only if it stays clean.
  No "·" chains, no em dashes, no filler ("31 ms", not "ok · 31 ms"), nothing the
  owner wouldn't understand (no backend RSS in MB). Dates short with days left:
  "expires 5.1. (43d)", "renews 9.6. (198d)"; runtimes "up 33 min".
- Per metric optional `"level": "error"|"warn"` colours the value (red only for a
  real problem); `pct` (0-100) draws a small bar next to the value — don't repeat
  the percent as text.

- Install: `install -d -m 755 -o root /etc/claude-central/apps/<id>` and
  `install -m 755 -o root adapter app.json ...`. centrald refuses to run
  adapters that are not root-owned or are group/other writable.
- Remote hosts: `ssh -o BatchMode=yes -o ConnectTimeout=5 <alias>`, aliases in
  `/root/.ssh/config`. Read-only in `status`, changes only in actions.
- Expensive lookups (GitHub releases etc.): cache in `/var/cache/claude-central/<id>/`
  and refresh at most every 30 min, plus on an explicit "check" action.
- Never print secrets. Test with `sudo /etc/claude-central/apps/<id>/adapter status | jq`.
- History (7 days) lives in `~/.local/share/claude-central/apps/<id>.jsonl`, the event
  log (state/notes changes, alerts, actions with output, fix sessions) in `<id>.log.jsonl`.
  The app shows it under "Log"; diagnose and fix sessions get it in their first message.
- Warn notes get a "Fix warnings" entry (app menu + app page): an autonomous session in
  the "chores" folder works through them. So write warnings someone can act on.
