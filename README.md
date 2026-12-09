<div align="center">

<img src="app/web/icons/Icon-192.png" width="96" alt="claude-central logo" />

# claude-central

**An always-on home for Claude Code, driven from your phone.**

[![Release](https://img.shields.io/github/v/release/MomoLuck/claude-central-public?style=flat-square)](https://github.com/MomoLuck/claude-central-public/releases/latest)
[![Last commit](https://img.shields.io/github/last-commit/MomoLuck/claude-central-public?style=flat-square)](https://github.com/MomoLuck/claude-central-public/commits/main)
![Rust](https://img.shields.io/badge/server-Rust-555?style=flat-square)
![Flutter](https://img.shields.io/badge/app-Flutter-555?style=flat-square)

</div>

claude-central runs real Claude Code sessions on a box in your own network and gives you a phone app
(and a web app) to drive them: several sessions in parallel, approvals with a tap, mode switching,
live usage like `/usage`. Close the laptop, keep going on the phone.

It uses your normal Claude subscription login, **not** the API. It is meant for your LAN or VPN only.

> Not affiliated with Anthropic. You need your own Claude Code login.

## Features

- **Sessions everywhere**: start, read and steer Claude Code sessions from Android or any browser
- **Looks like Claude Code**: monospace transcript, `●` tool lines, prompt box, mode bar (default / plan / auto ...)
- **No arrow keys needed**: every prompt, permission and question is tappable
- **Approvals and questions** land on the device you are using, with notifications on the phone
- **Usage**: 5h window and weekly limit, polled live
- **Queue**: type the next message while Claude works, send it now or later
- **Images**: paste or drop screenshots into the prompt
- **Hosts and apps**: watch your servers and self-hosted apps, uptime bars, action buttons, autofix sessions when something goes down
- **Network map** of your machines, proxies and public sites
- **Laptop bridge**: an MCP server so the Claude on your laptop can hand work over to the central one
- **Pages**: embed your own small web apps into the menu, sandboxed
- **Guest accounts** (optional): separate users whose sessions run jailed with bubblewrap
- **Self-updating** server and app from GitHub releases, with rollback when a new version does not start

## How it works

```
phone / browser --TLS (pinned)--> centrald --stream-json--> claude -p   (one process per session)
laptop Claude   --MCP----------->  centrald
```

| Folder | What |
| --- | --- |
| `centrald/` | the server (Rust, axum): runs and supervises the `claude` processes, HTTP + WebSocket |
| `app/` | the app (Flutter), Android APK and web build served by centrald |
| `bridge/` | `central`: CLI + MCP server for your laptop |
| `deploy/` | setup, deploy, systemd unit and test scripts |
| `docs/` | design rules of the app |

## Install

You need a Debian or Ubuntu machine with root access, ideally a small VM.

```sh
git clone https://github.com/MomoLuck/claude-central-public.git
cd claude-central-public
sudo bash deploy/setup.sh
```

The setup asks once for:

- the listen address (default `0.0.0.0:7878`)
- your Claude login: a token from `claude setup-token`, or leave it empty and run `/login` at the end
- the update repo (`owner/repo` with the releases) and, for a private repo, a read-only GitHub token
- optionally a file-reptile file server: URL and key

It creates the user `central`, installs Rust and Claude Code, builds `centrald`, starts the service and prints a
pairing code. Run it again to change a single value (Enter keeps the old one).
Secrets are stored outside the repo, readable by root only: `/etc/claude-central.env` and `<data>/update.json`.

From another machine you can also use `bash deploy/deploy.sh root@<server>`.

### Pair your phone

Install the APK from the latest release, enter `<server>:7878` and the code from the setup. The app pins the
server's self-signed certificate on first contact and only talks to that one afterwards.

New code later: in the app under Settings > Devices, or on the server:

```sh
sudo env HOME=/home/central /home/central/bin/centrald pair          # phone: full access
sudo env HOME=/home/central /home/central/bin/centrald pair bridge   # laptop: restricted
```

The web app is at `https://<server>:7878`.

### Laptop bridge

```sh
cargo build --release -p central
central pair <server>:7878 <code> --fp <fingerprint>   # both from `centrald pair bridge`
claude mcp add -s user central -- /path/to/central mcp
```

Or straight from the terminal:

```sh
central sessions
central new --name fix --cwd projects/foo "do x"
central send fix "now do y"
central read fix
```

## Update

Server and app update themselves from the GitHub releases of the configured repo. The server checks every
30 minutes, waits while a session is working, verifies the sha256, swaps binary and web app and restarts. If the
new version does not start cleanly it rolls back on the next start. Right away: Settings > Updates > Check.

## Configuration

Environment variables, set in `/etc/claude-central.env` (written by `setup.sh`):

| Variable | Default | |
| --- | --- | --- |
| `CENTRAL_BIND` | `127.0.0.1:7878` | listen address |
| `CENTRAL_DATA` | `~/.local/share/claude-central` | sessions, devices, certificate |
| `CENTRAL_TLS` | on | `0` = no TLS (local development only) |
| `CENTRAL_UPDATE_REPO` | empty | update repo if `update.json` has none |
| `CENTRAL_FR_URL` | empty | file-reptile server, empty = off |
| `CENTRAL_IDLE_SECS` | `1800` | an idle `claude` process is stopped after this and comes back via `--resume` |
| `CENTRAL_HANG_SECS` | `3600` | a turn without output for this long counts as hanging |
| `CENTRAL_WEB` | `<data>/web` | web build of the app |
| `CENTRAL_CLAUDE` | `claude` | path to the claude binary |
| `CENTRAL_APPS` | `/etc/claude-central/apps` | app adapters (only root-owned ones run) |
| `CENTRAL_PAGES` | `/etc/claude-central/pages` | custom pages (only root-owned ones are served) |

Bridge: `CENTRAL_BRIDGE_CONFIG` (default `~/.config/claude-central/bridge.json`).

### Pages

A folder `/etc/claude-central/pages/<id>/` with `page.json` (`name`, `icon`, `dir`) adds a menu entry. centrald
serves `dir` under `/pages/<id>/<ticket>/`, tickets only go to paired devices. The page runs sandboxed
(`Content-Security-Policy: sandbox allow-scripts`, iframe in the browser, locked-down WebView on the phone) and
never sees the app's token. Options in `page.json`:

- `"feed": true`: read-only `_state` (sessions and their state, apps up/down, usage; no commands or texts)
- `"store": true`: a shared JSON store under `_store`, up to 512 KB

### File server

With `CENTRAL_FR_URL` and a key, paths from a file-reptile vault mentioned in a
chat open right in the app, and the `fr` CLI in `deploy/` gives sessions access to vaults that allow it.

## Security

- no access without a paired device; one token per device, revocable, only in the `Authorization` header
  (`?token=` only for the browser WebSocket)
- TLS with a pinned certificate on every client
- **the service and all sessions run as root** (`HOME=/home/central`) so Claude can manage the box.
  A phone token is root on that machine. Keep it inside your LAN or VPN, never expose it to the internet.
- adapters and pages only from root-owned folders nobody else can write

| | phone (phone, PC) | bridge (laptop) |
| --- | --- | --- |
| see, start, write, stop sessions | yes | yes |
| mode `default` / `plan` | yes | yes |
| mode `acceptEdits` / `auto` | yes | no |
| answer permissions, questions, sign-in requests | yes | no |
| delete sessions, undo, diff, view files | yes | no |
| hosts, app actions, quiet hours, updates, pairing codes | yes | no |
| folder picker | whole box | home only |
| reports, image upload, read history | yes | yes |

## Development

```sh
cargo test --workspace                     # server + bridge
cd app && flutter analyze && flutter test  # app
```

Test instance next to a real one: own `HOME`, `CENTRAL_DATA`, `CENTRAL_APPS`, `CENTRAL_PAGES` in `/tmp`,
`CENTRAL_TLS=0`, `CENTRAL_BIND=127.0.0.1:<port>`, `CENTRAL_CLAUDE=/bin/false` (like `deploy/start-check.sh`).

### Releases

1. Bump the version in `Cargo.toml` and `app/pubspec.yaml`, commit, push.
2. Push a tag `vX.Y.Z`. `.github/workflows/release.yml` checks that the tag matches `Cargo.toml`, runs the tests
   and `deploy/start-check.sh`, and publishes the bundle (`centrald` + web) and the APK.
3. For a signed APK set the repo secrets `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD` and
   `ANDROID_KEY_PASSWORD` (key alias `central`). Without them the APK is skipped.

## Built with

Rust: axum, tokio, rustls, rcgen, serde, ureq. Flutter: http, web_socket_channel, webview_flutter,
shared_preferences. Font: Roboto Mono (Apache 2.0).
