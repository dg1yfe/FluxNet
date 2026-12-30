<p align="center"><img src="docs/logo.svg" alt="FluxNet-Logo" width="140"></p>

# FluxNet

**Packet Radio auf heutigen Rechnern: Station, Digi und Node für AX.25, im Geist von FlexNet.**

[English](README.md) · **Deutsch**

**[Download](https://github.com/dg1yfe/FluxNet/releases)** ·
**[Installationsanleitung](docs/install-guide.de.md)** ·
**[Fehler melden](https://github.com/dg1yfe/FluxNet/issues)**

FluxNet ist eine neu geschriebene Packet-Radio-Software für Windows, Linux und macOS (64 Bit).
Sie bringt vieles von dem, was Du von PC/FlexNet und FlexNet/32 kennst, auf aktuelle Rechner.
Das Ziel: mit FlexNet-Stationen zusammenarbeiten und FlexNet ersetzen können. Noch ist nicht alles
da. Code von FlexNet steckt nicht drin.

> **Stand: Release Candidate 26-12-01-rc.4, zum Testen.**
> FluxNet läuft, ist aber kaum auf Funk erprobt. Noch ist **kein KISS- oder 6PACK-TNC an echter
> Hardware bestätigt**. Probier es erst auf einer ruhigen Frequenz aus und schau ins Log.

## Was Du damit machen kannst

- **Digipeaten**, auf einem Port oder von Port zu Port.
- **Einen Node betreiben:** Andere connecten Deine Station und gehen von dort weiter.
  `CONNECT`, `NODES`, `USERS`, `MHEARD`, `FIND` und `INFO` sind da. Mit Port-SSIDs gibt es auch
  Convers-Kanäle.
- **Mehrere Ports gleichzeitig fahren**, zum Beispiel 2 m, 70 cm und ein Link übers Internet.
- **Mit TNT arbeiten:** Für TNT sieht FluxNet aus wie ein TNC im Host-Mode. So connectest Du und
  schickst Baken.
- **FlexNet-Programme unter Windows weiterbenutzen**, zum Beispiel Paxon (von Ulf Haueisen,
  DG1FAZ). Paxon ist ein eigenständiges Programm, nicht Teil von FluxNet und nicht enthalten.
- **DAMA** als Master und als Slave.
- **TCP/IP über AX.25** (IPv4).
- **Im Browser zuschauen:** Die Web-Konsole zeigt Ports, Monitor, Trace und IP-Routen.
- **Alte FlexNet-Einstellungen übernehmen:** Der Windows-Installer macht daraus einen ersten
  Vorschlag für Deine Konfiguration. Bitte prüfen.

Ein eigenes Terminal zum Connecten ist in den Download-Paketen noch nicht dabei. Dafür nimmst Du
TNT oder ein FlexNet-Programm.

![Trace in der FluxNet-Web-Konsole unter Windows: Frames mit Uhrzeit, Port, Richtung, Rufzeichen, Typ und Text](docs/images/console-trace.png)

*Der Trace im Browser: Connect, Text, Disconnect und die Routing-Frames zwischen zwei Nodes.
(Testaufbau mit erfundenen Rufzeichen.)*

## Womit es läuft

| Rechner | Was geht |
|---|---|
| Windows | Windows 10 (ab Version 1511) oder neuer, 64 Bit. Installer oder ZIP. |
| Linux | 64-Bit-PC oder 64-Bit-ARM, zum Beispiel Raspberry Pi 4/5 mit 64-Bit-System. Ältere Distributionen starten die Pakete womöglich nicht. |
| macOS | Apple Silicon (M1 oder neuer). |

Nicht dabei: Windows 7 und 8, Intel-Macs, 32-Bit-Systeme.

| Weg in die Luft oder ins Netz | Hinweis |
|---|---|
| **TNC mit KISS** (seriell) | auch mit RMNC- oder SMACK-Prüfsumme; an echter Hardware noch nicht bestätigt |
| **TNC mit 6PACK** | an echter Hardware noch nicht bestätigt |
| **Soundmodem** über KISS/TCP | mit Direwolf getestet, ohne Funk |
| **AATiS AS296** (USB-Modem) | ein Bericht vom Funk liegt vor |
| **AXUDP** (Internet) | so spricht auch FlexNet/32 übers Netz |
| **AXIP** (Internet) | nur Linux und macOS |

Andere Modems, zum Beispiel BayCom, werden nicht unterstützt.

## So sieht es aus

![Übersichtsseite der Web-Konsole mit zwei Ports und den letzten Frames im Monitor](docs/images/console-dashboard.png)

*Die Übersicht mit Ports und Monitor. Die Verbindungsliste bleibt in rc.4 noch leer, „Transport“
und „Peer“ zeigen nur beim AS296 etwas an.*

![IP-Seite der Web-Konsole mit zwei Routen und dem Formular zum Ändern](docs/images/console-ip-routes.png)

*IP-Routen, im laufenden Betrieb änderbar. (Testaufbau ohne Netzwerkadapter, daher „TUN none“.)*

## In drei Schritten loslegen

**1. Herunterladen.** Öffne die [Release-Seite](https://github.com/dg1yfe/FluxNet/releases), nimm
das neueste Release (GitHub markiert es als „Pre-release“) und lade die Datei für Dein System.
Unter Windows am einfachsten `FluxNet-Setup-x64.exe`. Die Programme sind nicht signiert, Windows und
macOS warnen Dich deshalb. Wie es trotzdem weitergeht, steht in der
[Anleitung](docs/install-guide.de.md#3-installation).

![Startseite des FluxNet-Installers unter Windows](docs/images/windows-installer.png)

*Der Windows-Installer (auf Englisch).*

**2. Rufzeichen und TNC eintragen**, in der Datei `station.toml`. Ein Beispiel für ein KISS-TNC:

```toml
mycall = "N0CALL-1"          # Dein Rufzeichen

[transport]
type   = "serial"
serial = "COM3"              # Linux z. B. /dev/ttyUSB0
speed  = 9600
```

Beispiele für Direwolf, 6PACK, AS296 und AXUDP findest Du in der
[Anleitung](docs/install-guide.de.md#4-erste-konfiguration-stationtoml).

**3. Starten** und im Browser auf demselben Rechner <http://localhost:8080> öffnen. Linux und macOS:
`./start`. Windows: am besten mit dem Tray-Launcher, also der Verknüpfung „FluxNet“. Den
Windows-Dienst empfehlen wir im Moment nicht: Im Test ist er nach einem Neustart nicht von selbst
angelaufen.

![Rechtsklick-Menü des FluxNet-Tray-Launchers: Open Console, Start Station, Stop Station, Quit Launcher](docs/images/windows-tray-menu.png)

*Das Menü des Tray-Launchers unter Windows.*

<!-- BILD: Paxon am FluxNet (wartet auf Entscheidung) -->

## Was getestet ist und was nicht

**Ausprobiert:**

- **Funk:** ein Bericht mit dem AS296 bei 9600 bit/s (Empfang, Senden, Digipeaten). Neues aus rc.4
  war noch nicht auf Funk.
- **Direwolf 1.8.1:** Connects über KISS/TCP, mit einer Audio-Schleife statt Funkgerät.
- **FlexNet-Node (FlexNet/32):** Weiterleiten, Connects, `FIND`, Convers und Routenaustausch, nur
  über AXUDP im Labor. Nach den letzten Korrekturen wurde nicht erneut verglichen.
- **TNT 1.9.2:** Host-Mode über TCP und über eine virtuelle serielle Schnittstelle.
- **TNC3-Firmware im Emulator:** KISS, 6PACK und Host-Mode, vor den letzten Link-Korrekturen.
- **DAMA:** über AXUDP und in der Simulation.
- **Paxon 2.00 (Beta)** mit rc.4 unter Windows 11 (ARM): Connect zum Node einer zweiten Station und
  Node-Befehle. Andere FlexNet-Programme sind nicht geprüft.

**Noch nicht ausprobiert:**

- KISS- und 6PACK-TNCs an echter Hardware
- mehrere Funkgeräte an einem TNC
- der Node und DAMA auf Funk
- die AS607-Variante des AS296

**Gut zu wissen:**

- Schaltest Du Digipeaten auf einem Internet-Port und auf einem Funkport ein, können Partner aus dem
  Internet Deinen Sender tasten.
- Am Node fehlen noch Befehle, etwa zur Verwaltung. Komprimierte Routing-Links zu FlexNet-Nodes
  gehen nicht.

Die ganze Liste: [bekannte Probleme](docs/known-issues.md) (englisch) und
[Kompatibilität mit FlexNet](docs/compatibility.md) (englisch).

## Fehler melden

Melde Dich als [Issue auf GitHub](https://github.com/dg1yfe/FluxNet/issues) (dafür brauchst Du ein
GitHub-Konto). Auch „läuft bei mir mit diesem TNC“ hilft. Bitte schreib dazu:

- **Version:** steht in der Datei `VERSION` im Programmordner
- **Rechner und Betriebssystem**
- **TNC oder Modem**, mit Firmware, und wie es angeschlossen ist
- **Deine `station.toml`** (nimm vorher raus, was nicht öffentlich sein soll, etwa Adressen Deiner
  Partner)
- **Das Log.** Wo Du es findest, steht in der
  [Anleitung, Abschnitt Fehlersuche](docs/install-guide.de.md#9-fehlersuche).
- **Was Du gemacht hast, was passiert ist** und was Du erwartet hättest

## Für Entwickler

FluxNet ist in Elixir/OTP geschrieben, mit Rust für die hardwarenahen Teile. Mit beiden Werkzeugen
installiert: `mix deps.get && mix test`.

- [Bauen und Benutzen aus dem Quellcode](docs/user-manual.md#2-installing-and-building) (englisch)
- [Pakete bauen](dist/README.md) (englisch)
- [Architektur](docs/architecture.md) (englisch) und [Modulübersicht](docs/stack.md) (englisch)
- [Entscheidungen](docs/decisions.md) (englisch)
- [Arbeitsregeln für Beiträge](AGENTS.md) (englisch)

## Lizenz und Dank

FluxNet steht unter der [BSD-3-Clause-Lizenz](LICENSE) (englisch). Die Lizenzen mitgelieferter
Bausteine stehen in den [Third-Party Notices](THIRD-PARTY-NOTICES.md) (englisch).

FluxNet ist eine unabhängige Clean-Room-Neuentwicklung von FlexNet (PC/FlexNet unter DOS,
FlexNet/32 unter Windows). **FlexNet stammt von Gunter Jost (DK7WJ) und dem FlexNet-Team.** Ihnen
gilt unser Dank. FluxNet teilt keinen Code mit FlexNet.

Die anderen genannten Programme sind eigenständig, nicht Teil von FluxNet und nicht enthalten:

- **TNT** von Mark Wahl (DL4YBG), weiterentwickelt von Matthias Hensler und anderen
- **Direwolf** von WB2OSZ
- **Paxon**, Copyright © 1996-2003 by Ulf Haueisen, DG1FAZ
