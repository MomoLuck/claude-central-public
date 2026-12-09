<div align="center">

<img src="app/web/icons/Icon-192.png" width="96" alt="claude-central logo" />

# claude-central

**Claude Code on a box at home, driven from your phone.**

[![Release](https://img.shields.io/github/v/release/MomoLuck/claude-central-public?style=flat-square)](https://github.com/MomoLuck/claude-central-public/releases/latest)
[![Build](https://img.shields.io/github/actions/workflow/status/MomoLuck/claude-central-public/release.yml?style=flat-square&label=build)](https://github.com/MomoLuck/claude-central-public/actions)
[![License](https://img.shields.io/badge/license-MIT-blue.svg?style=flat-square)](LICENSE)
![Rust](https://img.shields.io/badge/server-Rust-555?style=flat-square)
![Flutter](https://img.shields.io/badge/app-Flutter-555?style=flat-square)

[Installation](#installation) •
[Pairing](#pairing-a-phone) •
[Configuration](#configuration) •
[Security](#security) •
[Releases](https://github.com/MomoLuck/claude-central-public/releases)

</div>

claude-central keeps Claude Code running on a machine in your own network and
lets you drive it from your phone or a browser. You start a session on the
laptop, close the lid, and pick it up on the phone on the bus. Sessions keep
running when nobody is watching, and when Claude needs a decision you get a
notification and answer it with one tap.

It runs the real `claude` CLI with your normal subscription login, not the API.
It is meant for a LAN or a VPN, never for the open internet.

Not affiliated with Anthropic.

![Session, usage and hosts on the phone](docs/screenshots/overview.png)

Pros
----

- Feels like Claude Code: same transcript, same modes, same tool lines
- Works with fingers: no arrow keys, every permission and question is a button
- Many sessions at once, each one keeps its own history
- Shows your 5 hour and weekly usage live
- One setup script, one Rust binary, one systemd service
- Updates itself from GitHub releases and rolls back if a version does not start

Table of contents
-----------------

* [Installation](#installation)
* [Pairing a phone](#pairing-a-phone)
* [Laptop bridge](#laptop-bridge)
* [Updating](#updating)
* [Configuration](#configuration)
* [Pages](#pages)
* [Security](#security)
* [Building](#building)
* [How it works](#how-it-works)

Installation
------------

You need a Debian or Ubuntu machine (a small VM is fine) and root on it.

```sh
git clone https://github.com/MomoLuck/claude-central-public.git
cd claude-central-public
sudo bash deploy/setup.sh
```

The script asks a few questions and then does the rest:

1. the address to listen on (default `0.0.0.0:7878`)
2. your Claude login: paste a token from `claude setup-token`, or leave it
   empty and run `/login` once at the end
3. where updates come from (`owner/repo` with releases) and, only for a
   private repo, a read-only GitHub token
4. optionally a file-reptile file server (URL and key)

It creates a user `central`, installs Rust and Claude Code, builds `centrald`,
starts the service and prints a pairing code. Answers end up in
`/etc/claude-central.env` and `<data>/update.json`, both readable by root only,
never in the repo. Run the script again to change one answer; pressing Enter
keeps the old value.

If you prefer to push from your own machine: `bash deploy/deploy.sh root@<server>`.

Pairing a phone
---------------

Get the APK from the [latest release](https://github.com/MomoLuck/claude-central-public/releases/latest),
enter `<server>:7878` and the code from the setup. The app remembers the
server's self-signed certificate on first contact and refuses anything else
afterwards. The same app runs in the browser at `https://<server>:7878`.

A new code later comes from Settings > Devices, or from the server:

```sh
sudo env HOME=/home/central /home/central/bin/centrald pair          # phone, full access
sudo env HOME=/home/central /home/central/bin/centrald pair bridge   # laptop, restricted
```

Laptop bridge
-------------

The bridge is a small CLI and MCP server, so the Claude on your laptop can hand
work to the central one.

```sh
cargo build --release -p central
central pair <server>:7878 <code> --fp <fingerprint>   # both from `centrald pair bridge`
claude mcp add -s user central -- /path/to/central mcp
```

It also works by hand:

```sh
central sessions
central new --name fix --cwd projects/foo "do x"
central send fix "now do y"
central read fix
```

Updating
--------

The server looks for a new release every 30 minutes. It waits until no session
is working, checks the sha256, swaps binary and web app and restarts. If the new
version does not come up, it goes back to the old one on the next start. To
update right away use Settings > Updates > Check. The app updates itself the same way.

Configuration
-------------

Everything is an environment variable in `/etc/claude-central.env`:

| Variable | Default | |
| --- | --- | --- |
| `CENTRAL_BIND` | `127.0.0.1:7878` | listen address |
| `CENTRAL_DATA` | `~/.local/share/claude-central` | sessions, devices, certificate |
| `CENTRAL_TLS` | on | `0` turns TLS off, for local development only |
| `CENTRAL_UPDATE_REPO` | empty | update repo, if `update.json` has none |
| `CENTRAL_FR_URL` | empty | file-reptile server, empty turns it off |
| `CENTRAL_IDLE_SECS` | `1800` | idle `claude` processes stop after this and come back with `--resume` |
| `CENTRAL_HANG_SECS` | `3600` | a turn silent for this long counts as stuck |
| `CENTRAL_WEB` | `<data>/web` | web build of the app |
| `CENTRAL_CLAUDE` | `claude` | path to the claude binary |
| `CENTRAL_APPS` | `/etc/claude-central/apps` | app adapters, only root-owned ones run |
| `CENTRAL_PAGES` | `/etc/claude-central/pages` | custom pages, only root-owned ones are served |

The bridge reads `CENTRAL_BRIDGE_CONFIG` (default `~/.config/claude-central/bridge.json`).

Pages
-----

You can put your own small web apps into the menu. Create
`/etc/claude-central/pages/<id>/page.json` with `name`, `icon` and `dir`, and
centrald serves `dir` to paired devices. Pages run in a sandbox with their own
origin and never see the app's token. With `"feed": true` a page may read a
summary of sessions, apps and usage (no texts or commands), with `"store": true`
it gets a small shared JSON store.

Security
--------

Please read this before you install it.

- **The service and every session run as root**, so Claude can look after the
  machine. Whoever has a phone token has root on that box. Keep it in your LAN
  or VPN.
- Nothing works without a paired device. Every device has its own token, sent
  only in the `Authorization` header, and you can revoke it.
- TLS everywhere, and clients pin the certificate.
- Adapters and pages are only loaded from root-owned folders nobody else can write.
- A bridge (laptop) token can do less than a phone:

| | phone / PC | bridge |
| --- | --- | --- |
| see, start, write, stop sessions | yes | yes |
| modes `default` / `plan` | yes | yes |
| modes `acceptEdits` / `auto` | yes | no |
| answer permissions and questions | yes | no |
| delete sessions, undo, diff, view files | yes | no |
| hosts, app actions, updates, pairing codes | yes | no |
| folder picker | whole machine | home only |

Building
--------

```sh
cargo test --workspace
cargo build --release -p centrald

cd app
flutter analyze && flutter test
flutter build web --release        # copy build/web to <data>/web
flutter build apk --release
```

Releases are built by `.github/workflows/release.yml` when you push a tag
`vX.Y.Z` that matches the version in `Cargo.toml`. For a signed APK set the
secrets `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD` and
`ANDROID_KEY_PASSWORD` (key alias `central`); without them the APK is skipped.

For a test instance next to a real one give it its own `HOME`, `CENTRAL_DATA`,
`CENTRAL_APPS` and `CENTRAL_PAGES` in `/tmp`, plus `CENTRAL_TLS=0`,
`CENTRAL_BIND=127.0.0.1:<port>` and `CENTRAL_CLAUDE=/bin/false`. That is what
`deploy/start-check.sh` does.

How it works
------------

```
phone / browser --TLS, pinned--> centrald --stream-json--> claude -p   (one per session)
laptop Claude   --MCP----------> centrald
```

`centrald/` is the server (Rust, axum, tokio, rustls). It starts one `claude`
process per session and talks to it over stream-json. `app/` is the Flutter app
for Android and the web. `bridge/` is the laptop CLI. `deploy/` has the setup
script, the systemd unit and test scripts, and `docs/THEME.md` the design rules
of the app.
