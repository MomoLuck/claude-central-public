# Theme (app)

Applies to every page except the transcript. Colors live in `class C` (main.dart),
building blocks in pages.dart: `_label`, `_card`, `_row`, `_kv`, `_dot`.
Inspired by Home Assistant (entities, repairs), Uptime Kuma, Gatus,
Healthchecks, the Proxmox summary and Tailscale machines.

## Principles

- Problems first, healthy things stay quiet. Color only where something needs doing.
- One line says one thing. No `·`, no dashes, no hint texts.
- Values short, relative ("2m ago"), right-aligned and muted.
- No glow, no gradients, no emojis, no big numbers at the top.

## Spacing

| Token | px | for |
|---|---|---|
| xs | 4 | badge to badge, label indent |
| s | 8 | dot to text, vertical row padding (single line) |
| m | 12 | vertical row padding (multi line), icon to text |
| l | 14 | horizontal row padding |
| gap | 10 | card right below a card it belongs to (action + output) |
| xl | 16 | page margin |
| section | 26 | before a section label |

## Type (always mono, `ts()`)

| Role | Size | Weight | Color |
|---|---|---|---|
| page title (app bar) | 15 | 700 | text |
| name of a thing (host, device, app) | 13.5 | 600 | text |
| row text, value | 13.5 | 400 | text / muted |
| value on the right, time, ping | 12.5 | 400 | muted |
| second line (address, reason) | 12 | 400 | muted, warn/danger on a problem |
| app badge | 11.5 | 500 | muted, danger when down |
| pill ("this device") | 11 | 400 | muted |
| section label | 11.5 | 700, UPPERCASE, spacing .8 | muted |

## Rows

- `_kv` key/value: min 46.
- Action or row with an icon: min 48-52, padding 8.
- Multi-line row (host, app without host, device): min 60, padding 12
  (`_row(pad: 12)`).
- 1 px `border` divider between rows of the same card, no nested cards.

## Cards and labels

- Card: `panel`, radius 12, 1 px `border`, no shadow. One card = one group of
  the same things (all hosts, all actions).
- Label above a card only when the page has more than one group. At most a
  number on the right of the label.

## State

| State | Shape | Color |
|---|---|---|
| host reachable | round dot 8 | ok |
| host, no access | round dot | warn |
| host down | round dot | muted (offline is not an error) |
| app up / down / unknown | window icon 14 (`web_asset`) | ok / danger / muted |
| app down next to its host | outlined badge in danger | danger |

- Hosts and apps use different shapes so two colors in one row can't be mixed up.
- Red only for a real error: app down, `level: error` from the adapter, a failed
  action. Yellow for "warn" (no access, update available, certificate expiring).

## Errors and notes

- In lists: a colored second line with the reason, with several apps the muted
  app name in front.
- On detail pages: right below the state row, with an icon
  (`error_outline` / `warning_amber`), before all normal values.

## History and metrics

- Uptime as a row of bars (`_upBar`), one bar per time slot, grey = no data.
  Number above, tapping a bar shows its slot.
- Load as a small 44x5 bar next to the number instead of "49% used", colored only
  from 85 % (warn) / 95 % or `level: error` (danger).
- A curve (response time) only from 6 data points on, before that just the number.

## Interaction

- The whole row is tappable when it has exactly one target, otherwise the badges are.
- Removing always asks first. In lists where an X would crowd state and badges
  (hosts), only in edit mode (pencil in the app bar).
- Host with several apps: tapping the row shows the apps with address, version
  and 24h uptime, the badge goes straight there.
- Context menu: right click on a PC = app-style menu at the pointer (`appMenu`),
  long press on the phone = sheet. Hosts: review/delete app, without an app create app.
- Theme switch: a circle grows from the center of the tapped button (420 ms,
  also with reduced motion).
