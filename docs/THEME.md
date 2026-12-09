# Theme (App)

Gilt fuer alle Seiten ausser dem Verlauf. Farben stehen in `class C` (main.dart),
Bausteine in pages.dart: `_label`, `_card`, `_row`, `_kv`, `_dot`.
Vorbilder: Home Assistant (Entities, Repairs), Uptime Kuma, Gatus,
Healthchecks, Proxmox-Summary, Tailscale-Machines.

## Grundsaetze

- Probleme zuerst, Gesundes ist ruhig. Farbe nur dort, wo etwas zu tun ist.
- Eine Zeile sagt eine Sache. Kein `·`, keine Gedankenstriche, keine Hinweistexte.
- Werte kurz, relativ ("2m ago"), rechtsbuendig und gedaempft.
- Kein Glow, keine Verlaeufe, keine Emojis, keine grossen Kennzahlen oben.

## Abstaende

| Token | px | wofuer |
|---|---|---|
| xs | 4 | Abstand Marke zu Marke, Label-Einzug |
| s | 8 | Punkt zu Text, Zeilen-Padding vertikal (einzeilig) |
| m | 12 | Zeilen-Padding vertikal (mehrzeilig), Icon zu Text |
| l | 14 | Zeilen-Padding horizontal |
| gap | 10 | Karte direkt unter zusammengehoeriger Karte (Aktion + Ausgabe) |
| xl | 16 | Seitenrand |
| section | 26 | vor einem Abschnitts-Label |

## Schrift (immer Mono, `ts()`)

| Rolle | Groesse | Gewicht | Farbe |
|---|---|---|---|
| Seitentitel (AppBar) | 15 | 700 | text |
| Name einer Sache (Host, Geraet, App) | 13.5 | 600 | text |
| Zeilentext, Wert | 13.5 | 400 | text / muted |
| Wert rechts, Zeit, Ping | 12.5 | 400 | muted |
| Zweite Zeile (Adresse, Grund) | 12 | 400 | muted, bei Problem warn/danger |
| App-Marke | 11.5 | 500 | muted, danger wenn down |
| Pill ("this device") | 11 | 400 | muted |
| Abschnitts-Label | 11.5 | 700, GROSS, Abstand .8 | muted |

## Zeilen

- `_kv` Schluessel/Wert: min 46.
- Aktion oder Zeile mit Icon: min 48-52, Padding 8.
- Mehrzeilige Zeile (Host, App ohne Host, Geraet): min 60, Padding 12
  (`_row(pad: 12)`).
- Trenner 1 px `border` zwischen Zeilen derselben Karte, keine verschachtelten
  Karten.

## Karten und Labels

- Karte: `panel`, Radius 12, 1 px `border`, kein Schatten. Eine Karte = eine
  Gruppe gleicher Dinge (alle Hosts, alle Aktionen).
- Label ueber der Karte nur, wenn die Seite mehr als eine Gruppe hat. Rechts im
  Label hoechstens eine Zahl.

## Zustand

| Zustand | Form | Farbe |
|---|---|---|
| Host erreichbar | runder Punkt 8 | ok |
| Host kein Zugang | runder Punkt | warn |
| Host down | runder Punkt | muted (offline ist kein Fehler) |
| App up / down / unbekannt | Fenster-Symbol 14 (`web_asset`) | ok / danger / muted |
| App down neben dem Host | Marke mit Rahmen in danger | danger |

- Host und App haben verschiedene Formen, damit zwei Farben in einer Zeile
  nicht verwechselt werden.
- Rot nur bei echtem Fehler: App down, `level: error` vom Adapter, fehlgeschlagene
  Aktion. Gelb fuer "warn" (kein Zugang, Update da, Zertifikat bald ab).

## Fehler und Hinweise

- In Listen: eine farbige zweite Zeile mit dem Grund, bei mehreren Apps mit dem
  App-Namen gedaempft davor.
- Auf Detailseiten: direkt unter der Zustandszeile, mit Icon
  (`error_outline` / `warning_amber`), vor allen normalen Werten.

## Verlauf und Messwerte

- Uptime als Balkenreihe (`_upBar`), ein Balken pro Zeitfenster, grau = keine
  Daten. Zahl darueber, Balken antippbar fuer das Fenster.
- Auslastung als kleiner Balken 44x5 neben der Zahl statt "49% used", Farbe erst
  ab 85 % (warn) / 95 % oder `level: error` (danger).
- Kurve (Antwortzeit) erst ab 6 Messpunkten, vorher nur die Zahl.

## Interaktion

- Ganze Zeile tippbar, wenn sie genau ein Ziel hat; sonst die Marken.
- Entfernen immer mit Bestaetigung. In Listen, wo das X neben Zustand und
  Marken draengt (Hosts), nur im Edit-Modus (Stift in der AppBar).
- Host mit mehreren Apps: Zeile antippen zeigt die Apps mit Adresse, Version
  und 24h-Uptime, die Marke fuehrt direkt hin.
- Kontextmenue: Rechtsklick am PC = Menue im App-Stil am Zeiger (`appMenu`),
  langes Druecken am Handy = Sheet. Hosts: Review/Delete app, ohne App Create app.
- Theme-Wechsel: Kreis waechst aus der Mitte des angetippten Knopfs (420 ms,
  auch bei reduzierter Bewegung).
