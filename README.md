# claude-central

Ein zentraler Rechner im eigenen Netz, auf dem immer Claude Code bereitsteht,
bedienbar vom Handy ueber eine eigene App. Mehrere Sessions parallel,
Freigaben per Fingertipp, Modus-Wechsel (auto usw.), Live-Verbrauch wie bei
`/usage`. Rein intern (VPN), alles unter eigener Kontrolle.

Es sind echte Claude-Code-Sessions mit dem Abo-Login, **nicht** die API.


## Teile

| Ordner | Was |
| --- | --- |
| `centrald/` | Server-Dienst (Rust): startet und verwaltet die `claude`-Prozesse, HTTP + WebSocket |
| `bridge/` | `central`: CLI + MCP-Server fuer den Laptop, damit der dortige Claude dem zentralen Arbeit geben kann |
| `app/` | Handy-App (Flutter), laeuft auch als Web-App direkt vom Dienst |
| `deploy/` | systemd-Unit, Setup-, Deploy- und Test-Skripte (`setup.sh` = Einrichtung am Server) (`start-check.sh` = Release-Gate in CI, `smoke.sh` = Hand-Test gegen einen laufenden Dienst mit echtem claude, `fr` = file-reptile-CLI (`FR_URL` = Adresse des Fileservers), `central-report` = Bericht ohne Turn) |

```
Handy-App --VPN--> centrald --stream-json--> claude -p (pro Session ein Prozess)
Laptop-Claude --MCP--> centrald
```

## Server

Voraussetzung: Debian/Ubuntu, root. Repo auf den Server klonen und:

```sh
sudo bash deploy/setup.sh
```

Das Skript fragt alles einmal ab und merkt es sich ausserhalb des Repos:

- Adresse (`CENTRAL_BIND`, Default `0.0.0.0:7878`)
- Claude-Login: Token aus `claude setup-token` oder am Ende einmal `/login`
- Update-Repo (`owner/repo` mit den Releases) + optional read-only GitHub-Token fuer ein privates Repo
- optional file-reptile: URL + Schluessel

Legt User `central` an, installiert Rust + Claude Code, baut `centrald`, startet den Dienst und gibt am Ende
den Kopplungs-Code fuers Handy aus. Nochmal ausfuehren aendert einzelne Werte (Enter behaelt den alten).
Gespeichert in `/etc/claude-central.env` und `<data>/update.json` (beide nur root lesbar).

Der Dienst laeuft als **root** mit `HOME=/home/central`, damit Claude die Kiste verwalten kann (Absicht).
Von einem anderen Rechner aus geht auch `bash deploy/deploy.sh root@<server>`.

Der Dienst lauscht auf Port 7878 mit TLS (selbstsigniertes Zertifikat, wird
beim ersten Start erzeugt). Einstellungen ueber Umgebungsvariablen in
`/etc/claude-central.env` (schreibt `setup.sh`):

| Variable | Default | |
| --- | --- | --- |
| `CENTRAL_BIND` | `127.0.0.1:7878` | Adresse |
| `CENTRAL_DATA` | `~/.local/share/claude-central` | Sessions, Geraete, Zertifikat |
| `CENTRAL_TLS` | an | `0` = ohne TLS (nur lokal zum Entwickeln) |
| `CENTRAL_FR_URL` | leer | file-reptile-Server, leer = aus |
| `CENTRAL_UPDATE_REPO` | leer | Update-Repo, falls `update.json` keins hat |
| `CENTRAL_IDLE_SECS` | `1800` | danach wird ein ruhender `claude`-Prozess beendet, er kommt per `--resume` wieder |
| `CENTRAL_WEB` | `<data>/web` | Ordner mit dem Web-Build der App |
| `CENTRAL_HANG_SECS` | `3600` | ein Turn ohne eine Zeile von claude so lange gilt als haengend |
| `CENTRAL_CLAUDE` | `claude` | Pfad zum claude-Binary (Tests: `/bin/false` oder ein Fake) |
| `CENTRAL_APPS` | `/etc/claude-central/apps` | Adapter der angebundenen Apps (nur root-eigene werden ausgefuehrt) |
| `CENTRAL_PAGES` | `/etc/claude-central/pages` | eigene Seiten (nur root-eigene werden ausgeliefert) |

Fuer die Bruecke am Laptop: `CENTRAL_BRIDGE_CONFIG` (Default `~/.config/claude-central/bridge.json`).

Testinstanz neben dem echten Dienst: eigene `HOME`, `CENTRAL_DATA`, `CENTRAL_APPS`, `CENTRAL_PAGES` in `/tmp`,
`CENTRAL_TLS=0`, `CENTRAL_BIND=127.0.0.1:<port>`, `CENTRAL_CLAUDE=/bin/false` (so wie `deploy/start-check.sh`),
sonst laufen die echten Adapter und die echte ssh-Config wird angefasst.

## Release und Update

1. Version in `Cargo.toml` (Workspace) und `app/pubspec.yaml` hochsetzen, committen, pushen.
2. Tag `vX.Y.Z` pushen. Der Workflow `.github/workflows/release.yml` laeuft auf GitHub-Runnern,
   bricht ab, wenn der Tag nicht zur Version in `Cargo.toml` passt, prueft den Build mit `deploy/start-check.sh`
   und legt Bundle (`centrald` + Web) und signierte APK ins Release.
   Fuer die APK im Repo die Secrets `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD` und `ANDROID_KEY_PASSWORD`
   setzen (Key-Alias `central`), ohne sie wird die APK uebersprungen.
3. Server und APK holen das Release selbst (Settings > Updates, read-only GitHub-Token). Der Server prueft alle
   30 min, wartet solange eine Session arbeitet, prueft die sha256, tauscht Binary + Web und startet neu; startet
   die neue Version nicht sauber, geht er beim naechsten Start auf die alte zurueck. Sofort: Settings > Updates > Check.

Von Hand geht weiter `bash deploy/deploy.sh root@<server>` (baut auf dem Server aus dem Arbeitsstand).

## Geraet koppeln

Am einfachsten in der App: Settings > Devices gibt einen Code fuer das naechste Geraet. Am Server geht es als
root mit dem `HOME` des Dienstes (sonst landet der Code in einem anderen Datenordner):

```sh
sudo env HOME=/home/central /home/central/bin/centrald pair            # Handy: darf alles
sudo env HOME=/home/central /home/central/bin/centrald pair bridge     # Laptop: eingeschraenkt, siehe Sicherheit
```

Das gibt einen 6-stelligen Code aus (10 min gueltig, einmalig). In der App
Adresse (`<server>:7878`) und Code eingeben. Die App merkt sich dabei das
Zertifikat des Servers und verbindet sich danach nur noch mit genau diesem.

## App

```sh
cd app
flutter build apk --release      # build/app/outputs/flutter-apk/app-release.apk
flutter build web --release      # build/web nach <data>/web kopieren -> https://<server>:7878
```

- Menue links oben: Sessions, neue Session, Usage, Hosts, Settings
- Modus unten links: antippen schaltet weiter, lang druecken zeigt alle
- Modell + Kontext unten rechts: antippen wechselt das Modell
- Zeile eines Tools antippen klappt Eingabe und Ausgabe auf
- Session lang druecken: umbenennen, loeschen

## Bilder im Prompt

Ein eingefuegtes Bild steht sofort als `[Image #n]` im Prompt und wird im Hintergrund
an central geschickt (`POST /api/images`, liegt 30 Tage in `uploads/_img/`). Ist es
dort, wird aus dem Platzhalter `[Image: <name>]`. Das ist normaler Text: kopieren,
ausschneiden, in eine andere Session einfuegen oder neu laden nimmt das Bild mit, weil
central den Namen beim Senden aufloest und fuer claude zu `[Image #1]`, `[Image #2]` ...
macht. Wird vorher gesendet oder fehlt die Verbindung, geht das Bild wie frueher aus dem
Tab mit. Pro Nachricht bis zu 100 Bilder (das Limit des Modells).

## Seiten

Eigene Web-Apps koennen als Menue-Eintrag neben Network erscheinen: Ordner
`/etc/claude-central/pages/<id>/` mit `page.json` (`name`, `icon`, `dir`). centrald
liefert `dir` unter `/pages/<id>/<ticket>/` aus, das Ticket gibt es nur fuer
gekoppelte Geraete (`POST /api/pages/<id>/open`). Die App bettet die Seite ein:
im Browser als iframe mit `sandbox="allow-scripts"`, am Handy als WebView, die nur das
gepinnte Zertifikat und nur Adressen unter dem Ticket-Ordner zulaesst. Dazu schickt centrald
`Content-Security-Policy: sandbox allow-scripts` mit: auch direkt geoeffnet (neuer Tab, WebView)
hat die Seite einen Wegwerf-Origin, kommt nicht an den Token der Web-App und hat kein
`localStorage`. Was sie sich merken will, gehoert in `_store`.

Mit `"feed": true` in `page.json` darf die Seite neben ihren Dateien `_state` lesen (gleiches Ticket):
Sessions mit Zustand, Art des letzten Tools (shell/edit/read/web/agent/think), offene Erlaubnis/Frage,
Subagents, Apps mit up/down, 5h- und Wochen-Usage. Keine Befehle, Dateinamen oder Texte.

Mit `"store": true` darf sie unter `_store` ein eigenes JSON bis 512 KB ablegen und lesen (`data/pages/<id>.json`),
gemeinsam fuer alle Geraete: so sieht sie nach einem Neuladen oder auf einem anderen Bildschirm gleich aus.

Eine Seite darf den ganzen Bildschirm nehmen (ihr eigener Vollbild-Knopf, `allow="fullscreen"` am Rahmen).
Schickt sie `postMessage({fullscreen: bool, crt: bool})`, merkt sich die App das pro Seite und haengt es beim
naechsten Oeffnen als `#fs&crt` an die Adresse, weil die Seite im Sandkasten keinen eigenen Speicher hat (nur Web).

## Laptop

```sh
cargo build --release -p central
central pair <server>:7878 <code> --fp <fingerprint>   # beides aus `centrald pair bridge`
claude mcp add -s user central -- /pfad/zu/central mcp
```

Danach kann der Claude am Laptop dem zentralen eine Session mit Auftrag
starten, Nachrichten schicken und mitlesen. Laptop zu, am Handy weiter.
Modus geht nur `default` oder `plan`, jede Aenderung bestaetigt das Handy.

Direkt im Terminal geht es auch:

```sh
central sessions
central new --name fix --cwd projects/foo "mach x"
central send fix "und jetzt y"
central read fix
```

## Sicherheit

- kein Zugriff ohne gekoppeltes Geraet, Token pro Geraet (nur im `Authorization`-Header, `?token=` nur fuer
  den Browser-WebSocket `/api/ws`), einzeln widerrufbar
- TLS, Clients pinnen das Zertifikat
- der Dienst und alle Sessions laufen als **root** (`HOME=/home/central`). Wer ein Handy-Token hat, hat damit
  root auf der Kiste. Deshalb nur im Heimnetz/VPN, nie nach aussen offen
- Adapter und Seiten nur aus root-eigenen, nicht fremd beschreibbaren Ordnern

| | phone (Handy, PC-App) | bridge (Laptop) |
| --- | --- | --- |
| Sessions sehen, starten, schreiben, stoppen | ja | ja |
| Modus `default` / `plan` | ja | ja |
| Modus `acceptEdits` / `auto` | ja | nein (Start faellt auf `default`, Umschalten 403) |
| Freigaben, Fragen, Login-Freigaben (`/api/approvals`) beantworten | ja | nein |
| Sessions loeschen, Undo, Diff, Dateien ansehen | ja | nein |
| Hosts, Apps-Aktionen, Ruhezeiten, Updates, Pairing-Codes | ja | nein |
| Ordner-Auswahl (`/api/dirs`) | ganze Kiste | nur unter dem Home |
| Berichte anlegen, Bilder hochladen, Verlauf lesen | ja | ja |

## Libraries

Rust: axum, axum-server, tokio, tower, tower-http, rustls, rcgen, sha2, serde,
serde_json, uuid, ureq, tar + flate2 (Update-Bundle, Log-Archiv), libc. Flutter: http, web_socket_channel, shared_preferences,
crypto, webview_flutter (+ webview_flutter_android, Seiten am Handy), file_selector, package_info_plus,
path_provider, open_filex, web. Schrift: Roboto Mono (Apache 2.0).

## Design-Regeln

Monochrom, dunkel + hell, UI-Texte Englisch, keine grauen Hilfstexte. Look
angelehnt an Claude Code im Terminal.
