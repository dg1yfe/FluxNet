# FluxNet: Installations- und Einrichtungsanleitung

*Für Funkamateure, die eine Packet-Radio-Station in Betrieb nehmen wollen. Release Candidate 26-12-01-rc.5.*

[English version](install-guide.en.md)

Diese Anleitung führt Dich vom Download bis zur laufenden Station. Du musst kein Programmierer sein. Wo etwas noch nicht dokumentiert oder noch nicht getestet ist, steht das offen im Text.

## Inhalt

1. [Was FluxNet ist und was Du brauchst](#1-was-fluxnet-ist-und-was-du-brauchst)
2. [Download und Prüfung](#2-download-und-prüfung)
3. [Installation](#3-installation)
   - [Windows (Installer)](#31-windows-mit-dem-installer)
   - [Windows (portable ZIP)](#32-windows-portable-zip)
   - [Linux](#33-linux)
   - [macOS](#34-macos)
4. [Erste Konfiguration (`station.toml`)](#4-erste-konfiguration-stationtoml)
5. [Die Web-Konsole](#5-die-web-konsole)
6. [FluxNet benutzen](#6-fluxnet-benutzen)
7. [Optionale Funktionen](#7-optionale-funktionen)
8. [Aktualisieren und Deinstallieren](#8-aktualisieren-und-deinstallieren)
9. [Fehlersuche](#9-fehlersuche)
10. [Bekannte Einschränkungen dieses Release Candidates](#10-bekannte-einschränkungen-dieses-release-candidates)

---

## 1. Was FluxNet ist und was Du brauchst

**FluxNet** ist eine 64-Bit-Packet-Radio-Station mit Router und Node für Windows, Linux und macOS. Es spricht AX.25, das übliche Packet-Radio-Protokoll, und implementiert FlexNet-Protokolle. Ausgewählte Weiterleitungs-, Befehls- und Nachbarverbindungen wurden über AXUDP mit einem laufenden FlexNet-Node geprüft. Ältere FlexNet-Windows-Programme (zum Beispiel Paxon) laufen darauf. Terminalprogramme, die für ein TNC geschrieben sind (zum Beispiel TNT), können sich wie an ein TNC anhängen.

Ein paar Begriffe, die Dir begegnen:

- **AX.25**: das Protokoll, das Packet Radio auf dem Funkweg benutzt.
- **TNC**: der "Terminal Node Controller", die Modem-Box zwischen Rechner und Funkgerät. Ein Soundkarten-Programm wie Direwolf kann dieselbe Rolle übernehmen (ein "Soft-Modem").
- **KISS**: eine einfache Art, wie der Rechner rohe Pakete an ein TNC oder Soft-Modem übergibt, über ein serielles Kabel oder über eine TCP-Verbindung.
- **AXUDP**: AX.25-Pakete, die verpackt in UDP-Datagrammen über das Internet gehen. Damit verbindest Du Dich ohne Funkstrecke mit Partnerstationen.
- **Port**: ein Anschluss der Station nach außen, zum Beispiel "das TNC an COM3" oder "die Internet-Verbindung zu DB0ABC". Eine Station kann mehrere haben.

**Was Du brauchst**

| | Voraussetzung |
|---|---|
| Windows | Windows 10 ab Version 1511, 64-Bit (auch Windows Server 2016 oder neuer). Windows 7 und 8.x laufen nicht. |
| Linux | Eine aktuelle 64-Bit-Distribution auf x86_64 oder arm64 (zum Beispiel ein Raspberry Pi 4/5 mit 64-Bit-System). Die Downloads sind auf Ubuntu 24.04 gebaut und nutzen die C-Bibliothek und OpenSSL des Systems; eine sehr alte Distribution startet sie womöglich nicht. |
| macOS | Apple Silicon (M1 oder neuer). Für Intel-Macs gibt es kein Paket. |
| Ein Weg in die Luft oder ins Netz | Ein KISS-TNC (seriell), ein Soft-Modem wie Direwolf (KISS über TCP), ein AATiS-AS296-USB-Modem, oder einfach eine Internetverbindung für AXUDP-Links. |

Weitere Software braucht FluxNet nicht: Die Laufzeitumgebung steckt im Download.

---

## 2. Download und Prüfung

1. Öffne die Release-Seite des Projekts: <https://github.com/dg1yfe/FluxNet/releases>
2. Öffne das Release **26-12-01-rc.5** (es ist als Vorabversion markiert) und lade **eine** Datei herunter:

| Dein System | Datei |
|---|---|
| Windows, mit Installer (empfohlen) | `FluxNet-Setup-x64.exe` |
| Windows, portabel (kopieren und starten) | `fluxnet-26-12-01-rc.5-windows-x64.zip` |
| Linux, 64-Bit-PC | `fluxnet-26-12-01-rc.5-linux-x86_64.tar.gz` |
| Linux, 64-Bit-ARM (Raspberry Pi 4/5) | `fluxnet-26-12-01-rc.5-linux-arm64.tar.gz` |
| macOS, Apple Silicon | `fluxnet-26-12-01-rc.5-macos-arm64.tar.gz` |

**Optional: SHA-256-Prüfsumme prüfen.** Eine Prüfsumme ist ein Fingerabdruck der Datei. Stimmt sie mit der veröffentlichten überein, ist der Download vollständig und unverändert. Jedes Release führt die Prüfsummen aller seiner Dateien in `SHA256SUMS` (ab 26-12-01-rc.2; rc.1 hat keine). Lade sie neben Deine Datei, dann:

```sh
# Linux: prüft jede aufgeführte Datei, die Du heruntergeladen hast
sha256sum -c SHA256SUMS --ignore-missing
# macOS: berechnen und mit der Zeile der Datei in SHA256SUMS vergleichen
shasum -a 256 fluxnet-<Version>-macos-arm64.tar.gz
grep macos-arm64 SHA256SUMS
```

```powershell
# Windows (PowerShell): berechnen und mit der Zeile der Datei in SHA256SUMS vergleichen
Get-FileHash .\FluxNet-Setup-x64.exe -Algorithm SHA256
Select-String Setup SHA256SUMS
```

`Get-FileHash` zeigt den Wert in Großbuchstaben, `SHA256SUMS` in Kleinbuchstaben; das spielt keine Rolle.

> **Die Programme sind nicht signiert.** Windows SmartScreen und der macOS-Gatekeeper warnen Dich deshalb. Wie Du trotzdem weitermachst, steht in den Abschnitten unten.

---

## 3. Installation

### 3.1 Windows mit dem Installer

1. Starte `FluxNet-Setup-x64.exe` per Doppelklick. Der Installer verlangt Administratorrechte (Windows-Sicherheitsabfrage).
2. **SmartScreen-Warnung ("Unbekannter Herausgeber")?** Klicke auf **Weitere Informationen** und dann auf **Trotzdem ausführen**. Das ist zu erwarten: Der Installer ist noch nicht signiert.
3. Gehe die Installer-Seiten durch. Der Installer selbst ist auf Englisch.

> **Starte keinen Installer von 26-12-01-rc.4 oder älter mehr; lösche alte Kopien.** Sie rufen Windows-Werkzeuge nur mit dem Namen und mit Administratorrechten auf. Ein Programm dieses Namens, das neben der Setup-Datei liegt (etwa im Download-Ordner), liefe dann als Administrator. Zum Aktualisieren startest Du den neuen Installer über Deine Installation; dabei wird auch das Deinstallationsprogramm ersetzt.

| Seite | Was Du tust |
|---|---|
| **Welcome** | Weiter. |
| **Licence** | Die Lizenz von FluxNet ist die BSD-3-Clause-Lizenz. Lesen und akzeptieren. |
| **Components** | Wähle, was installiert wird; siehe Tabelle unten. |
| **Install location** | Vorgabe ist `C:\Program Files\FluxNet`. Ändere das nur, wenn Du einen Grund hast. |
| **Installing** | Warten, bis es fertig ist. |
| **Finish** | Du kannst "Open the Quick-Start (README.txt)" anhaken. |

Die Seite **Components** (fahre mit der Maus über eine Zeile, dann erscheint die Beschreibung):

| Komponente | Vorgabe | Was sie tut |
|---|---|---|
| **FluxNet (required)** | immer | Die Station selbst, der Tray-Launcher und die Dateien für FlexNet-Programme. |
| **Import my existing FlexNet config** | nur angehakt, wenn der Installer ein altes FlexNet auf dem PC findet | Liest die Kanäle Deiner alten FlexNet-Installation aus der Windows-Registry und macht daraus eine erste `station.toml`. Eine vorhandene `station.toml` wird nie überschrieben. Schlägt der Import fehl, bekommst Du die normale Startdatei und eine Meldung. Siehe Hinweis unten. |
| **Start Menu & Desktop shortcuts** | ja | Verknüpfungen für den Launcher, die Web-Konsole, "Edit station.toml" und die Deinstallation. |
| **Run as a Windows service (start at boot)** | nein (ja, wenn FluxNet schon als Dienst installiert ist) | FluxNet läuft dann ohne Fenster im Hintergrund und startet einige Minuten nach Windows. Wähle das für einen Dauerbetrieb als Node oder Digipeater. |
| **Start the tray launcher at login** | nein | Startet das Tray-Symbol beim Anmelden. Für den Schreibtisch-Betrieb. |
| **Support FlexNet apps (Paxon, flextalk, ...)** | nein (ja, wenn der Installer FlexNet erkennt) | Lässt unveränderte FlexNet-Programme FluxNet benutzen. Siehe [Abschnitt 6.2](#62-windows-flexnet-programme-wie-paxon). |

**Wo die Daten liegen** (die Liste der gehörten Stationen und was FluxNet sonst mitschreibt): Der **Dienst** legt sie in `C:\Program Files\FluxNet\data` ab. Der **Tray-Launcher** darf dort nicht schreiben und legt sie in Deinem eigenen Ordner ab, `%LOCALAPPDATA%\FluxNet\data` (so in die Adresszeile des Explorers eintippen). Dienst und Tray-Launcher haben also **getrennte Daten**; beim Wechsel wird nichts kopiert. Die Deinstallation behält beide.

**Dienst oder Tray-Launcher?** Such Dir **eine** Art aus, FluxNet zu betreiben, und starte nicht beide gegen dieselbe Station. Der *Launcher* ist für einen Rechner am Schreibtisch: kein Dienst, keine Administratorrechte, ein Symbol im Tray. Der *Dienst* ist für einen Rechner, der von allein laufen soll. IP über AX.25 funktioniert unter Windows nur mit dem Dienst (siehe [Abschnitt 7.2](#72-ip-über-ax25)). Ist der Dienst eingetragen und startet von selbst, startet der Tray-Launcher keine eigene Station, solange er läuft, und fragt in den Minuten davor nach: Eine zweite Station würde ihm die Ports wegnehmen.

**Zum Import einer alten FlexNet-Konfiguration.** Der Import macht aus den Kanälen, die er versteht (6PACK, KISS, AXUDP, AS296), Ports in der `station.toml`. Kanäle, die er nicht übersetzen kann (Soundkarte, IPX, Node), stehen als Kommentare zum Nachprüfen drin; nichts fällt stillschweigend weg. Sieh das Ergebnis als Ausgangspunkt und lies es durch.

4. **Nach der Installation** bearbeitest Du die `station.toml` (siehe [Abschnitt 4](#4-erste-konfiguration-stationtoml)). Der Startmenü-Eintrag **Edit station.toml** und der gleichnamige Eintrag im Menü des Tray-Symbols öffnen sie im Editor; vorher fragt Windows um Erlaubnis, denn die Datei liegt im Installationsordner, `C:\Program Files\FluxNet\station.toml`, wo nur ein Administrator speichern kann. Einen anderen Editor starte als Administrator.
5. **FluxNet starten:**
   - Mit Dienst: Der Installer startet ihn, danach startet er nach jedem Booten. Nach dem Booten dauert das einige Minuten (in unseren Testrechnern 4 bis 11): Der Dienst benutzt den *verzögerten* automatischen Start von Windows, weil der gewöhnliche automatische Start unter Windows 11 fehlschlägt. Scheitert er trotzdem oder endet die Station sofort wieder, versucht Windows es noch dreimal.
   - Ohne Dienst: Nimm die Verknüpfung **FluxNet** (der Tray-Launcher). Im Tray erscheint ein Flux-Kompensator-Symbol; ein Doppelklick öffnet die Web-Konsole. Rechtsklick bietet *Open Console*, *Start Station*, *Stop Station*, *Edit station.toml* und *Quit Launcher*. Achtung: *Quit Launcher* entfernt nur das Symbol, die Station läuft weiter. Zum Beenden nimm *Stop Station*.

Wenn Du die `station.toml` änderst, während FluxNet läuft, starte FluxNet neu, damit die Datei neu gelesen wird.

### 3.2 Windows, portable ZIP

Für alle, die keinen Installer wollen.

1. Entpacke `fluxnet-26-12-01-rc.5-windows-x64.zip` in einen Ordner Deiner Wahl, zum Beispiel `C:\fluxnet`.
2. Bearbeite die `station.toml` in diesem Ordner.
3. Starte per Doppelklick `flux_launcher.exe` (Tray-Launcher) oder `start.bat` in einer Eingabeaufforderung (`stop.bat` beendet). Zustandsdaten liegen im Ordner `data` daneben (lässt sich dort nicht schreiben, zum Beispiel unter `C:\Program Files`, dann in `%LOCALAPPDATA%\FluxNet\data`). Ein Dienst behält seinen eigenen Ordner `data`, getrennt von dem, was der Tray-Launcher benutzt.
4. Für einen Dauerbetrieb als Dienst ohne Installer folge der Datei `service\README.md` im Ordner (samt ihren Starteinstellungen). Sie benutzt das Windows-Werkzeug `erlsrv` und braucht eine Eingabeaufforderung als Administrator.
5. Für FlexNet-Programme ohne Installer musst Du einen Registry-Wert von Hand setzen, siehe [Abschnitt 6.2](#62-windows-flexnet-programme-wie-paxon).

### 3.3 Linux

1. Entpacke die Datei und wechsle in den Ordner:

```sh
tar xzf fluxnet-26-12-01-rc.5-linux-x86_64.tar.gz
cd fluxnet-26-12-01-rc.5-linux-x86_64
```

2. Bearbeite die `station.toml` in diesem Ordner (Dein Rufzeichen und Dein TNC; siehe [Abschnitt 4](#4-erste-konfiguration-stationtoml)).
3. Starte:

```sh
./start      # läuft im Vordergrund; mit Strg-C beenden
```

   In einem zweiten Terminal beendet `./stop` die Station. Die Web-Konsole ist dann unter <http://localhost:8080> erreichbar. Die Konfiguration liegt in `station.toml`, die Daten im Ordner `data`, beides im Paketordner.

FluxNet läuft als normaler Benutzer. **Nur einige optionale Teile brauchen einmalig Root-Rechte**, und nur, wenn Du sie benutzt:

| Du nutzt | Einmaliger Schritt |
|---|---|
| **AXIP** (`type = "axip"`, die ältere Internet-Anbindung über IP-Protokoll 93; die meisten nehmen stattdessen AXUDP) | Dem Hilfsprogramm `flux_rawfd` sein Privileg geben: `sudo setcap cap_net_raw+ep flux_rawfd` (im Paketordner). |
| **IP über AX.25** | Ein TUN-Gerät (eine virtuelle Netzwerkkarte) für Deinen Benutzer anlegen, siehe [Abschnitt 7.2](#72-ip-über-ax25). |
| **AS296-USB-Modem** | Eine udev-Regel anlegen, damit Dein Benutzer das Modem öffnen darf, siehe [Abschnitt 4.5](#45-aatis-as296-usb-modem). |
| **TNT über ein pty** (siehe [Abschnitt 6.3](#63-tnt-und-andere-terminalprogramme-host-mode)) | Nichts Zusätzliches. |

**Als Dienst laufen lassen (systemd).** Für eine Station, die beim Booten startet:

1. Lege den Paketordner als `/opt/fluxnet` ab, dort erwartet ihn die Vorlage (das Startprogramm ist dann `/opt/fluxnet/fluxnet/bin/fluxnet`, die Konfiguration `/opt/fluxnet/station.toml`). Soll er woanders liegen, ändere die Pfade `/opt/fluxnet` in `service/fluxnet.service`.
2. Lege ein Konto ohne Sonderrechte an (die Vorlage nennt es `fluxnet`). Es muss `/opt/fluxnet` lesen dürfen; seine Daten kommen nach `/var/lib/fluxnet`, das systemd anlegt.
3. Installieren und starten:

```sh
sudo mv fluxnet-<Version>-linux-x86_64 /opt/fluxnet
sudo useradd -r -s /usr/sbin/nologin fluxnet
sudo cp /opt/fluxnet/service/fluxnet.service /etc/systemd/system/
sudo systemctl enable --now fluxnet
```

Die Unit startet FluxNet nach einem Fehler neu und beendet es beim Herunterfahren sauber. Braucht Dein serielles TNC Gruppenrechte, siehe [Abschnitt 9](#9-fehlersuche).

### 3.4 macOS

1. Entpacke die Datei. **Entferne vor dem ersten Start das Quarantäne-Kennzeichen**, das macOS an heruntergeladene Dateien hängt. Der Gatekeeper blockiert heruntergeladene Programme, die nicht notarisiert sind, und FluxNet ist es nicht:

```sh
tar xzf fluxnet-26-12-01-rc.5-macos-arm64.tar.gz
xattr -dr com.apple.quarantine fluxnet-26-12-01-rc.5-macos-arm64
cd fluxnet-26-12-01-rc.5-macos-arm64
```

2. Bearbeite die `station.toml` in diesem Ordner.
3. Starte:

```sh
./start      # Vordergrund; Strg-C beendet, oder ./stop in einem anderen Terminal
```

   Die Web-Konsole ist unter <http://localhost:8080> erreichbar.

**Einmaliger Schritt als Root** (nur für IP über AX.25): Das Hilfsprogramm `flux_tun_helper` muss setuid-root gemacht werden und bekommt eine kleine Konfigurationsdatei. Siehe [Abschnitt 7.2](#72-ip-über-ax25). Das AS296-Modem braucht unter macOS keine Einrichtung. AXIP braucht `sudo chown root flux_rawfd && sudo chmod u+s flux_rawfd`.

**Als Dienst laufen lassen (launchd).**

1. Lege den Paketordner als `/opt/fluxnet` ab, dort erwartet ihn die Vorlage, und mach ihn zu Deinem: Der Dienst läuft unter Deinem Benutzer und legt dort seine Daten (`data/`) und sein Log (`fluxnet.log`, `fluxnet.err`) ab. Soll der Ordner woanders liegen, ändere die Pfade `/opt/fluxnet` in `service/de.eligs.fluxnet.plist`.
2. Installieren und laden:

```sh
sudo mv fluxnet-<Version>-macos-arm64 /opt/fluxnet
sudo chown -R "$USER" /opt/fluxnet
cp /opt/fluxnet/service/de.eligs.fluxnet.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/de.eligs.fluxnet.plist
```

   Er läuft für Deinen Benutzer, startet beim Laden und wird neu gestartet, wenn er endet.

---

## 4. Erste Konfiguration (`station.toml`)

FluxNet wird mit einer einzigen Textdatei eingerichtet, der **`station.toml`**. Öffne sie in einem normalen Texteditor. Zeilen mit `#` sind Kommentare. Alles ist optional; fehlt eine Zeile, gilt die Vorgabe.

**Wo die Datei liegt**

| System | Ort |
|---|---|
| Windows (Installer) | `C:\Program Files\FluxNet\station.toml` (oder der Ordner, den Du gewählt hast) |
| Windows (ZIP) | neben `flux_launcher.exe` |
| Linux, macOS | im entpackten Paketordner; als Dienst der Pfad, den Du in `FLUXNET_CONFIG` setzt |

FluxNet liest die Datei beim Start. Nach einer Änderung starte FluxNet neu.

Die meisten unbekannten oder falsch geschriebenen Schlüssel werden stillschweigend ignoriert. Wirkt eine Einstellung nicht, prüfe also die Schreibweise. Hat die Datei einen Syntaxfehler, meldet FluxNet "config error" mit Pfad und Grund.

### 4.1 Dein Rufzeichen

```toml
mycall = "N0CALL-1"          # Dein Rufzeichen, gern mit SSID (-1 ... -15)
```

Ersetze `N0CALL-1` durch Dein eigenes Rufzeichen. Die Vorgabe `N0CALL` ist nur ein Platzhalter. Die **SSID** ist die Zahl hinter dem Bindestrich; damit kann ein Funkamateur mehrere Stationen betreiben.

Du kannst auch einen Digipeater-Pfad für ausgehende Verbindungen eintragen (die Stationen, die Deine Pakete weitergeben sollen):

```toml
path = ["DB0REL-1"]
```

### 4.2 Ein Port: Beispiele

Für einen einzelnen Port genügt ein `[transport]`-Abschnitt. Nimm das Beispiel, das zu Dir passt (nur eines).

**a) KISS-TNC an einer seriellen Schnittstelle**

```toml
mycall = "N0CALL-1"

[transport]
type   = "serial"
serial = "/dev/ttyUSB0"      # Windows: "COM3"; macOS: "/dev/tty.usbserial-XXXX"
speed  = 9600                # Baudrate der seriellen Leitung (Vorgabe 9600)
```

Typische Gerätenamen: `/dev/ttyUSB0` oder `/dev/ttyACM0` (Linux), `/dev/tty.usbserial-XXXX` (macOS), `COM3` (Windows). Benutzt Dein TNC eine Link-Prüfsumme, ergänze `crc = "rmnc"` oder `crc = "smack"`; für ein normales KISS-TNC lass es weg (`"none"`).

> KISS ist noch nicht an echter TNC-Hardware bestätigt (siehe [Abschnitt 10](#10-bekannte-einschränkungen-dieses-release-candidates)).

**b) KISS über TCP, zum Beispiel Direwolf**

Starte zuerst Direwolf; sein KISS-Port ist standardmäßig 8001 (die Zeile `KISSPORT` in seiner Konfiguration).

```toml
mycall = "N0CALL-1"

[transport]
type = "tcp"
host = "127.0.0.1"           # der Rechner, auf dem Direwolf läuft
port = 8001
```

Das nimmt FluxNet auch, wenn Du gar keinen `type` angibst. Startet Direwolf neu, verbindet sich FluxNet von selbst wieder.

**c) AXUDP zu einem Partner im Internet**

```toml
mycall = "N0CALL-1"

[transport]
type  = "axudp"
port  = 10093                           # auf diesem UDP-Port hört FluxNet
peers = ["partner.example.net:10093"]   # mit wem Du sprichst: "Host:Port"
```

`peers` listet die Partnerstationen. FluxNet sendet nur an sie und nimmt nur Pakete von ihnen an (geprüft an Absenderadresse und Port). Lässt Du bei einem Partner den Port weg, gilt 93. `port` ist Dein eigener Empfangsport: 93 ist der Standard-AXUDP-Port, aber unter Linux und macOS brauchen Ports unter 1024 besondere Rechte, deshalb benutzen die Beispiele 10093. Dein Partner muss an den von Dir gewählten Port senden, und Firewall oder Router müssen UDP auf diesen Port durchlassen.

Ändert sich die Adresse Deines Partners (DynDNS), trage in `peers` den Namen ein. FluxNet schlägt ihn alle 5 Minuten neu nach (`peer_refresh = 300`, in Sekunden) und benutzt die neue Adresse ohne Neustart. Lässt sich der Name beim Start nicht auflösen, startet der Port trotzdem, und FluxNet versucht es alle 30 Sekunden erneut.

**d) AATiS-AS296-USB-Modem**

Das AS296 ist ein Selbstbau-USB-Modem von AATiS (9k6- und 4k8-FSK, 1k2-AFSK). Es wird als `[[port]]`-Eintrag eingerichtet (siehe Hinweis zu `[[port]]` unten):

```toml
mycall = "N0CALL-1"

[[port]]
type    = "as296"
mode    = 0            # 0 = 9k6 in beide Richtungen (Vorgabe); weitere Modi in der Tabelle
txd9600 = 12           # Sendevorlauf in Einheiten von 10 ms (das sind die Vorgaben)
txd4800 = 16
txd1200 = 25
```

| `mode` | Bedeutung |
|---|---|
| 0 | senden 9600 / empfangen 9600 (Vorgabe) |
| 1 | senden 9600 / empfangen 1200 |
| 2 | senden 1200 / empfangen 9600 |
| 3 | senden 1200 / empfangen 1200 |
| 4 | senden 4800 / empfangen 4800 (CPU 1.0b und neuer) |
| 5, 6 | nur POCSAG-Empfang (normal / invertiert), kein Senden |

Unter Windows braucht das Modem keinen Treiber und keinen Treibertausch. Linux und macOS: siehe [Abschnitt 4.5](#45-aatis-as296-usb-modem). Ein Praxisbericht bestätigt Empfang, Senden und Digipeating mit dem AS296 bei 9600 bit/s. Die AS607-Variante (`pid = 0x0607`) ist weiterhin ungetestet.

**e) 6PACK-TNC**

```toml
mycall = "N0CALL-1"

[transport]
type   = "6pack"
serial = "/dev/ttyUSB0"
speed  = 9600                # Baudrate der seriellen Leitung
baud   = 1200                # Bitrate auf dem Funkkanal
# txd  = 25                  # Sendevorlauf in 10 ms; weglassen ergibt 25
```

Ein Tester hat 6PACK mit einem TNC2C bei 9600 bit/s unter Linux bestätigt: Empfang, Senden, Digipeaten und den Wiederanlauf nach Aus- und Einschalten des TNC oder Ziehen des USB-Kabels. Ein Connect über Funk ist noch nicht bestätigt.

**Sendevorlauf (TX-Delay).** Das ist die Pause zwischen dem Tasten des Senders und den Daten. Ohne `txd` nimmt ein 6PACK-Port bei jeder Bitrate 250 ms (`txd = 25`). Grundlage ist eine Rückmeldung von einem Funkgerät bei 9600 bit/s, bei dem 100 ms zu kurz waren und 250 ms funktionierten; wo die Grenze liegt, ist nicht bekannt. Setze `txd`, wenn Dein Funkgerät mehr oder weniger braucht. Bei KISS stellst Du den Sendevorlauf im TNC oder Soft-Modem selbst ein.

### 4.3 Mehrere Ports

Um mehrere Frequenzen oder Links gleichzeitig zu betreiben, lass `[transport]` weg und schreibe pro Port einen `[[port]]`-Block (doppelte eckige Klammern). Die Ports werden in der Reihenfolge, in der Du sie schreibst, mit 0, 1, 2 ... nummeriert.

```toml
mycall = "N0CALL-1"

[[port]]                     # Port 0: 2 m, Soft-Modem
type = "tcp"
host = "127.0.0.1"
port = 8001
digipeat = true              # fremde Frames auf diesem Port weitergeben

[[port]]                     # Port 1: 70 cm, TNC
type   = "serial"
serial = "/dev/ttyUSB0"
speed  = 9600

[[port]]                     # Port 2: Internet-Link
type  = "axudp"
port  = 10093
peers = ["partner.example.net:10093"]
```

Es gibt keine feste Obergrenze für die Zahl der Ports. In einem `[[port]]`-Block gelten dieselben Schlüssel wie in `[transport]` (`type`, `host`, `port`, `serial`, `speed`, `crc`, `peers`, `channel`, `txd`, `baud`). Ein Port mit unbekanntem `type` oder `crc` wird ausgelassen, mit einer Warnung im Log.

**Ein TNC mit zwei Funkgeräten: ein Port pro Funkgerät.** Gib jedem Funkgerät einen eigenen `[[port]]` mit demselben `serial` (oder demselben `host` und `port`) und eigenem `channel`:

```toml
[[port]]                     # erstes Funkgerät am TNC
type    = "serial"
serial  = "/dev/ttyUSB0"
channel = 0

[[port]]                     # zweites Funkgerät am selben TNC
type    = "serial"
serial  = "/dev/ttyUSB0"
channel = 1
```

FluxNet öffnet das Gerät nur einmal. Ein Port ohne `channel` benutzt nur das erste Funkgerät (0). Beide Einträge brauchen denselben `type`, `speed` und `crc`; mit `crc = "rmnc"` geht nur Kanal 0. Das gilt für KISS und 6PACK und ist nicht an einem echten TNC mit zwei Funkgeräten erprobt. Einzelheiten: englisches Handbuch, Abschnitt 5.2.1.

### 4.4 Zeiten (normalerweise nicht anfassen)

Die Vorgaben passen für die meisten Strecken. Auf einem langsamen oder vollen Kanal kannst Du sie erhöhen:

```toml
[timing]
t1     = 3000      # Millisekunden Wartezeit auf eine Bestätigung, bevor nachgefragt wird (Vorgabe 3000)
t1_max = 30000     # Obergrenze dieser Wartezeit (Vorgabe 30000)
t3     = 180000    # Leerlauf-Prüfung auf einer ruhigen Verbindung, ms (Vorgabe 180000 = 3 Minuten)
n2     = 4         # wie viele Versuche, bis ein Link als tot gilt (Vorgabe 4)
```

Mit diesen Vorgaben bekommt eine stumme Station mindestens 45 Sekunden Zeit, ein Nachbar-Node 80 Sekunden, egal wie schnell die Strecke ist.

### 4.5 AATiS-AS296-USB-Modem

- **Linux:** Das Modem erscheint als Gerät `/dev/hidraw*`, das standardmäßig nur root öffnen darf. Lege als root die Datei `/etc/udev/rules.d/60-aatis-as296.rules` mit diesen zwei Zeilen an:

```
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="7355", ATTRS{idProduct}=="0296", MODE="0660", GROUP="plugdev", TAG+="uaccess"
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="7355", ATTRS{idProduct}=="0607", MODE="0660", GROUP="plugdev", TAG+="uaccess"
```

  Danach `sudo udevadm control --reload-rules && sudo udevadm trigger` ausführen und das Modem aus- und wieder einstecken. Bist Du am Desktop angemeldet, reicht das. Für ein Dienstkonto nimm es in die Gruppe `plugdev` auf (der Gruppenname unterscheidet sich je nach Distribution).
- **macOS:** nichts einzurichten.
- **Windows:** Betreibe das originale FlexNet mit seinem AS296-Treiber nicht gleichzeitig mit einem FluxNet-AS296-Port. Beide würden das Modem benutzen und sich gegenseitig den Verkehr verfälschen. Beende FlexNet zuerst. Mit `refuse_on_flexnet = true` im Port öffnet FluxNet das Modem gar nicht erst, solange ein originaler FlexNet-Kernel läuft.

---

## 5. Die Web-Konsole

Sobald FluxNet läuft, öffne **<http://localhost:8080>** in einem Browser auf demselben Rechner. (Unter Windows: Doppelklick auf das Tray-Symbol oder der Startmenü-Eintrag "FluxNet Console".)

Die Konsole ist standardmäßig nur von diesem Rechner aus erreichbar. Für eine andere Portnummer setze vor dem Start von FluxNet die Umgebungsvariable `FLUX_WEB_PORT`.

Was Du siehst:

- **Channels**: eine Tabelle Deiner Ports mit Name, Transport, Modus, Status und Gegenstelle (Status "down" heißt: Die Verbindung oder serielle Leitung zum TNC ist nicht offen). Bei einem AS296-Modem auch den Zustand des Modems.
- **Links / QSOs**: die AX.25-Verbindungen, die stehen, gerade aufgebaut oder abgebaut werden, auch die zu Nachbar-Nodes, mit der Uhrzeit seit wann (UTC).
- **Monitor**: die Frames, die FluxNet hört und sendet, mit einem Link **full trace** auf eine Seite (`/trace`) mit allen. Die Zeiten sind UTC.
- **Node**: das Rufzeichen Deines Nodes und die Zahl der Nachbarn und Routen, falls Du einen betreibst.
- **IP-Seite** (`/ip`): das IP-Gateway, seine Routen und Zähler, falls Du IP über AX.25 nutzt. Dort kannst Du Routen im laufenden Betrieb hinzufügen, ändern und löschen.

---

## 6. FluxNet benutzen

### 6.1 Das eingebaute Terminal

Das Handbuch dieses Release beschreibt ein Konsolen-Terminal zum Chatten und für Baken, das aber aus dem Quellcode-Verzeichnis mit Entwicklerwerkzeugen gestartet wird; die herunterladbaren Pakete dokumentieren es nicht. Diese Anleitung behandelt es deshalb nicht. Um andere Stationen zu connecten, nimm ein Terminalprogramm über den Host-Mode ([Abschnitt 6.3](#63-tnt-und-andere-terminalprogramme-host-mode)) oder ein FlexNet-Programm ([Abschnitt 6.2](#62-windows-flexnet-programme-wie-paxon)), oder betreibe einen Node ([Abschnitt 7.1](#71-digipeater-und-node)), auf den andere connecten können.

### 6.2 Windows-FlexNet-Programme wie Paxon

FluxNet kann den FlexNet-Kernel ersetzen, sodass unveränderte 32-Bit-FlexNet-Programme (Paxon, flextalk, ...) damit arbeiten. Ohne das meldet so ein Programm "Kernel nicht geladen".

**Mit dem Installer:** hake auf der Components-Seite **Support FlexNet apps (Paxon, flextalk, ...)** an. Der Installer macht dann Folgendes:

- Er ergänzt einen Abschnitt `[flexapi]` in der `station.toml` (ein vorhandener `[flexapi]`-Abschnitt bleibt unberührt).
- Er setzt den Registry-Wert `HKLM\Software\FlexNet\Home` auf den FluxNet-Ordner, damit FlexNet-Programme die `flxapi32.dll` von FluxNet laden. Der alte Wert wird gesichert und beim Deinstallieren zurückgesetzt.

FluxNet liefert keine originalen FlexNet-Programme mit. Paxon und die anderen bleiben, wo sie sind, und Du startest sie wie bisher.

**Dienst oder Desktop? Das "Profil" in einfachen Worten.** Der Abschnitt `[flexapi]` hat eine Zeile `profile`, die festlegt, wo FlexNet-Programme FluxNet finden:

| `profile` | Nimm es, wenn | Bedeutung |
|---|---|---|
| `"nt"` | FluxNet als **Windows-Dienst** läuft | Für alle Windows-Sitzungen sichtbar. Das ist die normale Einstellung, und der Dienst braucht sie. |
| `"legacy"` | FluxNet über den **Tray-Launcher** auf Deinem Desktop läuft | Nur für Programme in Deiner eigenen Sitzung sichtbar. Das gilt auch, wenn Du die Zeile weglässt. |

Der Installer wählt für Dich: Dienst angehakt ergibt `nt`, sonst `legacy`.

> **Stolperfalle beim Zurückwechseln vom Dienst zum Tray-Launcher.** Wenn Du den Dienst bei einem späteren Update abwählst, wird das Profil **nicht** zurückgestellt. Einer Tray-Station ohne Administratorrechte verweigert Windows `nt` ("Zugriff verweigert"). Die Station startet und läuft dann mit Ports und Knoten, aber **ohne** die Unterstützung für FlexNet-Programme: Paxon meldet "Kernel nicht geladen", und der Tray-Launcher zeigt eine Warnung. Nimm den Dienst, starte FluxNet als Administrator oder ändere das Profil. Wenn Du den Dienst nicht mehr nutzt, ändere die `station.toml` selbst:
>
> ```toml
> [flexapi]
> executable = 'C:\Program Files\FluxNet\flux_flexapi.exe'
> profile = "legacy"
> ```
>
> Zurück zum Dienst: `profile = "nt"` wieder eintragen, oder im Installer "Run as a Windows service" anhaken.

**Das originale FlexNet darf nicht gleichzeitig laufen.** Mit dem Profil `nt` übernimmt FluxNet die Rolle des FlexNet-Kernels; ein noch installierter Kernel-Dienst des originalen FlexNet muss daher beendet und deaktiviert sein.

**Programme mit eigener `flxapi32.dll`.** Paxon lädt die DLL, die im oben genannten Registry-Wert steht. Manche Programme (flextalk ist eines) laden zuerst die `FLXAPI32.dll` aus ihrem eigenen Ordner und sprechen deshalb weiter mit dem alten Kernel. Meldet so ein Programm "Kernel nicht geladen", obwohl sonst alles stimmt, schließe es, benenne seine alte `FLXAPI32.dll` in `FLXAPI32.dll.orig` um und kopiere die `flxapi32.dll` von FluxNet (aus `C:\Program Files\FluxNet`) in den Ordner des Programms. Zum Zurückstellen löschst Du die Kopie und benennst die `.orig`-Datei zurück. Wiederhole das Kopieren nach einem FluxNet-Update.

**Alte FlexNet-Einstellungen im "VirtualStore".** Wurde Dein altes FlexNet ohne Administratorrechte eingerichtet, kann Windows die Einstellungen im privaten "VirtualStore" Deines Benutzers abgelegt haben. Dort gewinnt ein übriggebliebener `Home`-Wert gegen den echten, sodass FlexNet-Programme ohne Administratorrechte die alte DLL laden. Der Installer behebt das für den Benutzer, der ihn ausführt. Jeder andere Benutzer führt einmal in einer normalen (nicht erhöhten) Eingabeaufforderung aus:

```bat
reg delete "HKCU\Software\Classes\VirtualStore\MACHINE\SOFTWARE\WOW6432Node\FlexNet" /v Home /f
```

**Ohne Installer (ZIP)** trägst Du die obigen Zeilen selbst in die `station.toml` ein (`executable` auf den vollen Pfad der `flux_flexapi.exe` in Deinem Ordner setzen) und setzt den Registry-Wert in einer Eingabeaufforderung als Administrator. Notiere zuerst den alten Wert:

```bat
reg query "HKLM\SOFTWARE\FlexNet" /v Home /reg:32
reg add "HKLM\SOFTWARE\FlexNet" /v Home /t REG_SZ /d "C:\fluxnet" /f /reg:32
```

(`C:\fluxnet` steht für den Ordner, in dem die `flxapi32.dll` liegt. `/reg:32` ist nötig, weil 32-Bit-Programme die 32-Bit-Ansicht der Registry lesen.)

**Stille Installation** mit dem FlexNet-Teil: `FluxNet-Setup-x64.exe /S /FLEXAPPS`. (`/NOFLEXAPPS` schaltet den FlexNet-Teil auch dann ab, wenn FlexNet erkannt wird.)

### 6.3 TNT und andere Terminalprogramme (Host-Mode)

Terminalprogramme, die für ein TNC mit dem "WA8DED-Host-Mode" geschrieben sind (zum Beispiel **TNT**), können FluxNet wie ein TNC benutzen. Dazu ergänzt Du in der `station.toml` einen `[[hostmode]]`-Block:

```toml
[[hostmode]]
port     = 0                  # welchen FluxNet-Port er bedient (die Nummer des Ports)
tcp      = 8100               # hört auf 127.0.0.1, TCP-Port 8100
pty      = "~/.fluxnet/tnc0"  # nur Linux/macOS: ein virtuelles serielles Gerät unter diesem Pfad
channels = 10                 # Zahl der Host-Kanäle; muss zu TNTs tnc_channels passen
mycall   = "N0CALL-2"         # Rufzeichen für das Programm; Vorgabe: Dein mycall
```

Du brauchst `tcp`, `pty` oder beides. Einzelheiten:

- **Kanäle:** Die Kanäle 1 bis `channels` sind Packet-Verbindungen; Kanal 0 trägt Baken (Unproto), den Monitor und Statustexte. `channels` darf 1 bis 254 sein, Vorgabe 10, und muss dieselbe Zahl sein wie in Deinem Programm (bei TNT: `tnc_channels`, Vorgabe 10).
- **Ein Programm, das nicht mehr liest:** Werden Daten nicht mehr abgeholt, bittet FluxNet die Gegenstation zu warten und macht später weiter. Nichts geht verloren.
- **Ein Programm zur Zeit.** Eine zweite Verbindung wird sofort geschlossen. Jede neue Verbindung beginnt eine frische Sitzung, wie ein TNC nach dem Einschalten; trennt das Programm, werden seine Links abgebaut.
- **Eigene SSID:** Betreibst Du zusätzlich einen Node oder die FlexNet-Programm-Schnittstelle, gib dem Host-Mode eine eigene SSID (wie `N0CALL-2` oben); sonst konkurrieren sie um dieselben Connects.
- **TCP oder pty?** TCP funktioniert auf allen Systemen. Ein pty (eine Pseudo-Schnittstelle) gibt es nur unter Linux und macOS; Windows hat keines, nimm dort TCP.

**TNT-Einstellungen** (getestet mit TNT 1.9.2), in der Konfiguration von TNT:

| Verbindung | TNT-Zeilen |
|---|---|
| über TCP | `soft_tnc 2` und `device 127.0.0.1:8100` |
| über das pty (Linux/macOS) | `soft_tnc 0` und `device /home/du/.fluxnet/tnc0` (der Pfad des `pty`-Links) |

In beiden Fällen setze `tnc_channels` auf denselben Wert wie `channels`.

Programme, die unter Windows einen echten COM-Port brauchen, oder DOS-Programme ließen sich über ein virtuelles serielles Paar oder DOSBox anbinden, das ist aber ungetestet. Die meisten TNC-Parameter des Host-Mode (`T`, `P`, `W` ...) werden angenommen, haben aber keine Wirkung; `F` (Frame-Wartezeit, Einheit 10 ms) und `N` (Wiederholungen) ändern dagegen die Zeiten der Links.

---

## 7. Optionale Funktionen

### 7.1 Digipeater und Node

**Digipeater.** Ein *Digipeater* gibt fremde Frames weiter und vergrößert so deren Reichweite. Für eine Station mit einem Port:

```toml
mycall   = "DB0XYZ-1"
digipeat = true
```

Bei mehreren Ports schreibst Du `digipeat = true` in die `[[port]]`-Blöcke, die weitergeben sollen.

Ein Frame wechselt nur dann den Port, wenn **auf beiden Ports `digipeat = true`** steht.
Das gilt auch für Verbindungen über das Node-Rufzeichen. Ohne Port-SSIDs muss die nächste Station auf dem
anderen Port direkt erreichbar sein (dort gehört oder feste Route ohne `via`). Auf dem
Empfangsport darf sie noch nicht direkt gehört worden sein. Andernfalls gibt der
eingeschaltete Digipeater den Frame nur auf dem Empfangsport weiter. Mit Port-SSIDs gelten die unten beschriebenen Node-Routingregeln.

Wenn Du AXUDP und Funk für die Weitergabe freischaltest, können AXUDP-Frames auf Funk
gesendet werden. Auch bei ausgeschaltetem Digipeater kann ein am Node angemeldeter
Benutzer mit `CONNECT` eine weitere Verbindung aufbauen.

**Node.** Ein *Node* lässt andere Stationen auf Deine Station connecten und von dort weiterleiten. Ergänze einen Abschnitt `[node]`:

```toml
[node]
call     = "DB0XYZ"          # Basis-Rufzeichen (Vorgabe: der Rufzeichen-Teil von mycall)
ssid_lo  = 0                 # er antwortet auf SSIDs von ssid_lo ...
ssid_hi  = 15                # ... bis ssid_hi (Vorgabe 0 bis 15)
neighbors = ["DB0REL-1"]     # Nachbar-Nodes, mit denen Routen getauscht werden
```

Der Node hört auf allen Ports. Mit `CONNECT` baut er eine neue Verbindung zum Ziel auf. Er verwendet das Rufzeichen des Benutzers und einen Weg über den Node. Er sucht in festen Routen, gelernten Routen und direkt gehörten Stationen. Mit `C <Rufzeichen> via <Digipeater>` kannst Du weitere Digipeater angeben. Bei mehreren Ports trägst Du `neighbors` in den `[[port]]`-Block des Nachbarn ein.

Für das Routing mit Port-SSIDs trägst Du in mindestens einem `[[port]]` eine `node_ssid` ein, zum Beispiel `node_ssid = 0` für Port 0 und `node_ssid = 1` für Port 1. Die Werte müssen im SSID-Bereich des Nodes liegen. Frames über das Node-Rufzeichen werden anhand der Routen, numerischer Portangaben, gehörter Stationen und der SSID weitergeleitet. Ein durchgehender Connect besteht aus zwei unabhängigen AX.25-Verbindungen. Auf beiden Ports muss `digipeat = true` stehen. Ohne Port-SSIDs gelten die oben beschriebenen Weiterleitungsregeln.

Die Benutzer haben die Befehle `CONNECT`, `FIND`, `NODES`, `USERS`, `MHEARD`, `INFO`, `HELP` und `BYE` mit Kurzformen. Mit Port-SSIDs öffnet ein alleinstehendes `C` einen Konversationskanal. Ein laufender FlexNet-Node von 2002 hat über AXUDP eine Route von FluxNet gelernt, eine Verbindung darüber weitergeleitet und die Rücknahme der Route verarbeitet. `FIND` kann bei konfigurierten Suchpfaden zurückkehrende DM-Antworten anzeigen. Ohne Port-SSIDs werden entfernte FIND-Antworten nicht angezeigt. Einzelheiten stehen im englischen Benutzerhandbuch (Abschnitt 7). Tests des Nodes über Funk und mit weiteren Gegenstellen stehen noch aus.

Ohne `[node]` hast Du eine einfache Station.

**(X)Net-Nachbarn** trägst Du wie andere in `neighbors` ein; sie brauchen `node_ssid`. Das ist **nicht mit einem echten (X)Net bestätigt**, und FluxNet beantwortet keine Pfadabfragen: (X)Net-Benutzer sehen also keinen Pfad zu Deinem Node oder darüber hinaus.

**Gemischte Nachbarn.** Hat von zwei benachbarten FluxNet-Nodes einer eine `node_ssid` und der andere nicht, bleibt ihr Link stehen, aber es werden keine Routen ausgetauscht. Nimm sie auf beiden oder auf keinem.

**Feste Routen.** Hat FluxNet eine Station noch nicht gehört, oder soll sie auf einem bestimmten Weg erreicht werden, trage eine Route ein. `port` ist die Nummer des `[[port]]`-Blocks (der erste ist 0). Ohne SSID gilt `dest` für alle SSIDs.

```toml
[[route]]
dest = "DL1XYZ"
port = 2
# via = ["DB0ABC"]           # Digipeater, falls nötig
```

### 7.2 IP über AX.25

Das überträgt normalen TCP/IP-Verkehr (IPv4) über Packet Radio; Dein Rechner sieht eine gewöhnliche Netzwerkkarte. **Du brauchst es nur,** wenn Du Internet-artigen Verkehr (zum Beispiel mit Amateurfunk-Netzadressen aus 44.x.x.x) über Deine Funk-Ports führen willst. Wenn Du nur chattest, connectest und digipeatest, überspringe es.

Das Weiterleiten fremden IP-Verkehrs ist standardmäßig **aus**.

**Grundkonfiguration**

```toml
[ip]
address = "44.130.63.47"       # Adresse Deines Rechners in diesem Netz (Beispiel!)
call    = "N0CALL-10"          # Rufzeichen für den IP-Verkehr; gib ihm eine eigene SSID
port    = 0                    # Standard-Funkport
# mtu = 576                    # Vorgabe 576; muss zur Einstellung der Netzwerkkarte passen

[[ip.route]]
dest  = "44.130.20.78"         # eine Adresse, ein Präfix wie "44.130.20.0/24" oder "default"
via   = "DB0BM-8"              # die Station, über die das Ziel erreichbar ist
mode  = "ui"                   # "ui" = einzelne Datagramme, "vc" = TCP über eine aufgebaute Verbindung
```

Füge bei Bedarf weitere `[[ip.route]]`-Blöcke hinzu (optional `digis = ["DB0TTM"]` für einen Pfad). Eine hier geschriebene Route ist fest: Automatisch gelernte Routen ersetzen sie nie. Routen lassen sich auch auf der IP-Seite der Web-Konsole im laufenden Betrieb ändern.

**Einmalige Einrichtung je System**

- **Linux** (einmalig als root; nimm das Konto, unter dem FluxNet läuft, hier `fluxnet`):

```sh
ip tuntap add dev fluxnet0 mode tun user fluxnet
ip addr add 44.130.63.47/32 dev fluxnet0
ip link set fluxnet0 mtu 576 up
ip route add 44.130.0.0/16 dev fluxnet0
sysctl -w net.ipv6.conf.fluxnet0.disable_ipv6=1
```

  Das Gerät heißt standardmäßig `fluxnet0` (`tun = "fluxnet0"` in `[ip]`). Route nur die Adressbereiche dorthin, die Du wirklich über Funk erreichst. **Route niemals das ganze 44.0.0.0/8** dorthin: Der Block 44.192.0.0/10 ist heute normaler Internet-Adressraum. Damit das Gerät einen Neustart übersteht, nutze die Netzwerkkonfiguration Deiner Distribution.

- **macOS** (einmalig als root; im Paketordner ausführen):

```sh
sudo chown root:staff flux_tun_helper && sudo chmod 4750 flux_tun_helper
sudo mkdir -p /etc/fluxnet
sudo tee /etc/fluxnet/tun.conf >/dev/null <<'CONF'
address = 44.130.63.47
mtu     = 576
route   = 44.130.0.0/16
CONF
```

  Ersetze `staff` durch die Gruppe Deines Benutzers. Es gilt dieselbe Regel: nie das ganze 44.0.0.0/8 routen. Unter macOS wird der Schlüssel `tun` nicht benutzt.

- **Windows:** IP über AX.25 funktioniert nur, wenn FluxNet als **Dienst** läuft (er muss einen Netzwerkadapter anlegen). Die Treiber-Bibliothek `wintun.dll` bringt der Installer mit. Ergänze in `[ip]`:

```toml
[ip]
address     = "44.130.63.47"
tun         = "FluxNet"                # Name des Adapters
host_routes = ["44.130.0.0/16"]        # was über Funk geht
```

Weitere Einstellungen (verbundener Modus, Weiterleitung, Header-Kompression, "FlexNet-identisches" Verhalten) gibt es; sie stehen im Handbuch (`docs/user-manual.md`, Abschnitt 5.7). Bei `flexnet_identical` steht dort eine Warnung: Lies sie, bevor Du es benutzt.

### 7.3 DAMA und Port-Modus-Buchstaben

**DAMA** ist ein Abfrageverfahren: Eine Station (der *Master*) fragt ihre verbundenen Stationen der Reihe nach, wann sie senden dürfen, damit sie sich nicht stören. Für die *Slave*-Seite brauchst Du normalerweise nichts zu tun. **Ein Port, der von einem DAMA-Master abgefragt wird, wird von selbst zum Slave** und sendet dann nur, wenn er abgefragt wird.

Port-Modus-Buchstaben schreibst Du pro Port als `port_mode`:

```toml
[[port]]
type      = "serial"
serial    = "/dev/ttyUSB0"
port_mode = "su"
```

Die Buchstaben, die in FluxNet etwas bewirken:

| Buchstabe | Wirkung |
|---|---|
| `m` | Dieser Port ist **DAMA-Master**: Er fragt seine verbundenen Stationen der Reihe nach ab. |
| `u` | **DAMA-Master ablehnen**: Eine Station, die uns als Master abfragt, bekommt "DAMA master not allowed" und wird getrennt. |
| `s` | **Gemeinsamer Sender**: Ports mit `s` kommen reihum dran, nur einer sendet zur Zeit (für Ports mit Kanalzugriff: KISS seriell, 6PACK, AS296). |
| `d` | Vollduplex (kein Carrier-Sense). `duplex = true` bewirkt dasselbe. |
| `c` | KISS mit RMNC-Prüfsumme. `crc = "rmnc"` bewirkt dasselbe. |
| `x` | **Senden aus**: Nichts geht in die Luft, Empfang läuft weiter. |
| `-` | **Port aus.** |
| `a` | Bei einem Node mit Port-SSIDs automatisch Nachbar-Nodes ankündigen und erkennen. Dabei können Frames gesendet und Verbindungen aufgebaut werden. |
| `y` | Bei einem Node mit Port-SSIDs direkte Eingangsframes auf einem Port ohne eigene Port-SSID zulassen. |

Andere Buchstaben (`p`, `t`, `r`, `z`) werden gespeichert und angezeigt, bewirken aber nichts; FluxNet warnt davor. Unbekannte Buchstaben werden mit einer Warnung ignoriert. DAMA ist über die Internet-Strecke (AXUDP) und in der Simulation geprüft, nicht auf einem Funkkanal (siehe [Abschnitt 10](#10-bekannte-einschränkungen-dieses-release-candidates)).

---

## 8. Aktualisieren und Deinstallieren

### Umstieg von rc.4: bitte prüfen

- **6PACK-Sendevorlauf:** Ohne `txd` sind es jetzt bei jeder Bitrate 250 ms. Ein selbst gesetztes (oder vom FlexNet-Import geschriebenes) `txd` gilt weiter; unter 25 dekodieren andere Dich womöglich nicht.
- **Windows-Dienst:** Aktualisiere mit angehaktem "Run as a Windows service". Er startet dann einige Minuten nach dem Booten. Ein von Hand eingetragener Dienst (ZIP) braucht Schritt 4 aus `service\README.md`.
- **Windows-Tray-Station unter `C:\Program Files`:** Ihre Daten liegen jetzt in `%LOCALAPPDATA%\FluxNet\data`.
- **`last-error.txt`:** Sieh nach, ob die Station eine Warnung geschrieben hat (siehe [Abschnitt 9](#9-fehlersuche)).
- **Linux-Dienst:** Kopiere die neue `service/fluxnet.service` wieder (siehe unten).
- **FlexNet-Programme:** Station und `flux_flexapi` aus demselben Release, siehe unten.

### Umstieg von rc.2 oder rc.3: bitte auch prüfen

- `channel` an einem KISS-Port gilt jetzt. Ein Port ohne ihn hört nur das erste Funkgerät (0).
- Zwei `[[port]]` an einem Gerät oder einer TCP-Verbindung brauchen verschiedene Kanäle, sonst wird der zweite ausgelassen.
- `baud` unter `[transport]` gilt jetzt (6PACK).
- Ein 6PACK-Port ohne `txd` hat jetzt einen längeren Sendevorlauf und wartet länger vor dem Senden. Hast Du `txd = 0` aus einem alten Beispiel übernommen, entferne die Zeile.
- Ein Port mit unbekanntem `type` oder `crc` wird ausgelassen, mit einer Warnung im Log. `crc` in Großbuchstaben (`"SMACK"`) wirkt jetzt.
- Rufzeichen werden jetzt geprüft. Ein vertipptes `mycall`, `[node] call` oder `[ip] call` verhindert den Start; die Meldung nennt den Schlüssel. Ein falsches Rufzeichen in einem Routen-, Nachbar-, `path`- oder Host-Mode-Eintrag lässt diesen Eintrag aus, mit einer Warnung im Log.
- **macOS und Linux:** Nimm die neuen Hilfsprogramme (`flux_rawfd`, `flux_tun_helper`) und wiederhole ihren Root-Schritt, auch für Kopien an anderer Stelle. Ein altes Hilfsprogramm unter macOS kann einen AXIP-Port taub lassen.
- **FlexNet-Programme:** Station und `flux_flexapi` müssen aus demselben Release stammen. Der Installer sorgt dafür. Beim ZIP prüfe `executable` unter `[flexapi]` und den Registry-Wert `Home`: beide müssen auf den neuen Ordner zeigen.

### Windows

- **Update:** Starte den neuen `FluxNet-Setup-x64.exe` über die alte Installation. Der Installer beendet zuerst das laufende FluxNet (und den Dienst), ersetzt die Programmdateien und **behält Deine `station.toml` und den Ordner `data`**. Ein vorhandener Dienst wird mit der neuen Version neu eingetragen. Ein vorhandener `[flexapi]`-Abschnitt bleibt; ist der Dienst angehakt, wird sein Profil auf `nt` gesetzt.
- **Deinstallieren:** über **Apps > Installierte Apps** (bzw. Programme und Features) oder den Startmenü-Eintrag "Uninstall FluxNet". Die Deinstallation beendet FluxNet und entfernt den Dienst. Sie **behält** `station.toml` und `data`; lösche den Installationsordner von Hand, wenn Du beides nicht mehr brauchst. Der Wert `HKLM\Software\FlexNet\Home` wird auf den früheren Stand zurückgesetzt.
- **ZIP:** FluxNet beenden, das neue ZIP in einen neuen Ordner entpacken und `station.toml` (und `data`) hinüberkopieren. Zum Deinstallieren beenden und den Ordner löschen (und einen selbst eingetragenen Dienst entfernen).

### Linux und macOS

- **Update:** Beende FluxNet (`./stop` oder den Dienst stoppen). Entpacke das neue Paket in einen neuen Ordner und kopiere `station.toml` und den Ordner `data` aus dem alten hinein. Läuft er als Dienst aus `/opt/fluxnet`, verschiebe den alten Ordner und lege den neuen an seine Stelle (der Linux-Dienst behält seine Daten in `/var/lib/fluxnet`, die bleiben). Der neue Ordner enthält neue Hilfsprogramme, also wiederhole die einmaligen Root-Schritte, die Du benutzt (zum Beispiel `setcap` für AXIP, den setuid-Schritt unter macOS). Läuft die Station unter Linux als Dienst, kopiere auch die neue `service/fluxnet.service` wieder nach `/etc/systemd/system/` (oder ergänze bei Deiner `KillMode=mixed`, dann `sudo systemctl daemon-reload`): Ohne diese Zeile beendet systemd die Hilfsprogramme gleichzeitig mit der Station.
- **Deinstallieren:** Dienst stoppen und entfernen (Linux: `sudo systemctl disable --now fluxnet`, dann `/etc/systemd/system/fluxnet.service` löschen; macOS: `launchctl unload ~/Library/LaunchAgents/de.eligs.fluxnet.plist`, dann die Datei löschen). Danach den Paketordner löschen, außerdem alles, was Du als root angelegt hast (das TUN-Gerät, `/etc/fluxnet/tun.conf`, die udev-Regel).

---

## 9. Fehlersuche

**Die Station startet nicht.** Der Grund steht in `last-error.txt` neben der `station.toml`; darf FluxNet dort nicht schreiben (Tray-Launcher, FluxNet unter `C:\Program Files`), in `%LOCALAPPDATA%\FluxNet\last-error.txt`. Der Tray-Launcher unter Windows zeigt den Text in einem Meldungsfenster, der Windows-Dienst schreibt ihn außerdem in das Anwendungs-Ereignisprotokoll (Quelle `FluxNet`). Meist steckt ein Fehler in der `station.toml`: Prüfe die Anführungszeichen um Text (`"..."`), Listen in der Form `["DB0REL-1"]`, Abschnittsköpfe wie `[transport]` und Deine Rufzeichen. Der nächste erfolgreiche Start entfernt die Datei.

**Die Station läuft, aber mit einer Warnung.** Manche Teile von FluxNet sind Zusätze: die Unterstützung für FlexNet-Programme (`[flexapi]`), IP über AX.25 (`[ip]`), der Host-Modus (`[[hostmode]]`), die Web-Konsole und das Hilfsprogramm eines AS296-Modems (dieser Port ist solange "down"). Fällt einer davon aus, beim Start oder später, laufen die Ports und der Knoten weiter. FluxNet versucht es erneut, zuerst nach 5 Sekunden und am Ende höchstens alle 5 Minuten, und sagt einmal, was fehlt, warum und was Du tun kannst: im Log und in `last-error.txt` (dieselben Orte wie oben), mit der Überschrift "FluxNet is running, with a warning." Der Tray-Launcher unter Windows zeigt den Text als Warnung an, der Dienst schreibt eine Warnung ins Anwendungs-Ereignisprotokoll. Läuft der ausgefallene Teil wieder 10 Minuten am Stück, entfernt FluxNet seine Warnung aus `last-error.txt` und vermerkt das einmal im Log; eine Datei ohne Warnung wird gelöscht. Anders bei einem `[flexapi]`-`executable`, das es nicht gibt: Danach wird erst beim nächsten Start wieder gesucht.

**Eine Einstellung scheint wirkungslos.** Die meisten falsch geschriebenen Schlüssel werden ohne Meldung ignoriert. Vergleiche mit den Beispielen hier. Denke auch daran, FluxNet nach dem Bearbeiten neu zu starten.

**Ein Port fehlt, oder ein zweites Funkgerät wird nicht gehört.** Lies das Log. Ein unbrauchbarer Port wird mit einer Warnung ausgelassen. `ignoring frames on channel 1, which no port uses` heißt: Dieses Funkgerät hat keinen eigenen `[[port]]` (siehe [Abschnitt 4.3](#43-mehrere-ports)).

**"Connection refused" bei KISS über TCP.** Direwolf (oder Dein Soft-Modem) läuft nicht oder hört nicht auf diesem Port. Prüfe die Zeile `KISSPORT` in der Direwolf-Konfiguration (Vorgabe 8001) und dass `host` und `port` in `[transport]` dazu passen. FluxNet verbindet sich von selbst neu, sobald das Soft-Modem wieder da ist.

**Kein TNC gefunden / die serielle Schnittstelle lässt sich nicht öffnen.** Prüfe den genauen Gerätenamen (`/dev/ttyUSB0`, `/dev/ttyACM0`, `/dev/tty.usbserial-XXXX`, `COM3`), ob das Kabel steckt, ob kein anderes Programm die Schnittstelle benutzt und ob `speed` zu Deinem TNC passt. Ein fehlender oder abgezogener Anschluss hält die Station nicht an: der Port bleibt "down", FluxNet versucht es alle 5 Sekunden neu und schreibt nur bei einem Zustandswechsel ins Log. Ein langer Name wie `/dev/serial/by-id/usb-...` wird bei jedem Versuch bis zum echten Gerät aufgelöst (der serielle Treiber kann keine Namen über 63 Zeichen öffnen); ist der Name danach noch zu lang, nimm einen kürzeren Symlink.

**6PACK: das TNC empfängt, aber es wird nichts gesendet, oder das Log meldet "dropped undecodable frame(s)" mit einer Prüfsumme, die genau um 8 abweicht (0xF7).** Dem TNC wurde vermutlich noch keine Adresse zugewiesen. FluxNet sendet das Auto-Config-Byte `0xE8` einmal pro Sekunde und erwartet `0xE9` (ein TNC) zurück. Warnt das Log "no answer to the address assignment", prüfe Kabel, Stromversorgung des TNC und ob es 6PACK-Firmware hat. Ein Tester hat an einem TNC2C bestätigt, dass die Zuweisung funktioniert.

**Linux: "Permission denied" an der seriellen Schnittstelle.** Normale Benutzer dürfen serielle Schnittstellen meist nicht öffnen. Auf vielen Distributionen musst Du in der Gruppe `dialout` sein: `sudo usermod -aG dialout <Dein Benutzer>`, danach ab- und wieder anmelden (bei einem Dienst das Dienstkonto in die Gruppe aufnehmen). Der Gruppenname kann je nach Distribution abweichen.

**Linux: AXIP kommt nicht hoch.** Das Hilfsprogramm `flux_rawfd` braucht sein Privileg (`sudo setcap cap_net_raw+ep flux_rawfd`). Unter Windows gibt es AXIP nicht; nimm dort AXUDP.

**Ein Port ist schon belegt.** Etwas anderes benutzt bereits den TCP-Port der Web-Konsole (8080), Deinen AXUDP-`port` oder den TCP-Port eines `[[hostmode]]`-Eintrags. Wähle einen freien Port. Ein belegter AXUDP-Port verhindert den Start; ein belegter Port der Web-Konsole oder des Host-Modus gibt nur eine Warnung (siehe "Die Station läuft, aber mit einer Warnung" oben). Für die Web-Konsole nimm `FLUX_WEB_PORT`. Prüfe auch, dass nicht zwei FluxNet-Instanzen laufen (zum Beispiel Tray-Launcher und Dienst zusammen).

**AXUDP: Es kommt nichts an.** Prüfe, ob der Partner Deine Adresse und Deinen Port hat, ob Firewall oder Router UDP auf Deinen `port` durchlassen und ob Adresse und Port des Partners in Deiner `peers`-Liste stehen. Pakete von Adressen, die nicht in `peers` stehen, werden verworfen.

**Windows: SmartScreen warnt vor dem Installer.** Der Installer ist nicht signiert. Klicke auf **Weitere Informationen** und dann auf **Trotzdem ausführen**.

**Windows: Firewall.** Die Web-Konsole und FluxNets interne Verbindungen bleiben auf diesem Rechner. Ein AXUDP-Port lauscht im Netz, deshalb fragt Windows beim ersten Start einer Tray-Station, ob **Erlang** (die Laufzeit, die FluxNet benutzt) zugelassen werden soll: Lass es zu, wenn Partner Dich erreichen sollen. Beim Dienst kommt keine Frage; erlaube dort selbst eingehendes UDP auf Deinen `port`, falls Windows es sperrt. Die Deinstallation entfernt die Regeln für FluxNets Programme.

**Windows: Paxon meldet "Kernel nicht geladen".** Sieh nach, ob in `last-error.txt` eine Warnung steht (siehe "Die Station läuft, aber mit einer Warnung" oben). Prüfe, ob "Support FlexNet apps" installiert wurde, ob das Profil dazu passt, wie FluxNet läuft (Dienst: `nt`, Tray: `legacy`, siehe [Abschnitt 6.2](#62-windows-flexnet-programme-wie-paxon)), ob FluxNet wirklich läuft und ob der originale FlexNet-Kernel beendet ist.

**macOS: "kann nicht geöffnet werden, da der Entwickler nicht verifiziert werden kann" oder das Programm wird beendet.** Der Gatekeeper blockiert den Download. Führe einmal `xattr -dr com.apple.quarantine <Paketordner>` auf dem entpackten Ordner aus.

**macOS / Linux: IP über AX.25 startet nicht.** Prüfe, ob die einmaligen Root-Schritte aus [Abschnitt 7.2](#72-ip-über-ax25) erledigt sind und ob das TUN-Gerät bzw. das Hilfsprogramm dem richtigen Benutzer gehört.

**Wo sind die Logs?**

- Mit `./start` oder `start.bat` gestartet: im Terminalfenster.
- Linux-Dienst: `journalctl -u fluxnet` (das übliche systemd-Log).
- macOS-launchd mit der Vorlage: `/opt/fluxnet/fluxnet.log` und `/opt/fluxnet/fluxnet.err`.
- Windows-Dienst und Tray-Launcher: Ein laufendes Log gibt es nicht. Warum ein Start gescheitert ist oder worauf eine laufende Station verzichten muss, steht in `last-error.txt` (siehe "Die Station startet nicht" oben); die Meldung "distribution name conflict?" im System-Ereignisprotokoll sagt nur, dass der Dienst sofort wieder endete. Stürzt die Station als Dienst ab, wird eine Absturzdatei (`erl_crash.dump`) in den Ordner `data` geschrieben.
- Die Web-Konsole zeigt den laufenden Verkehr auf den Seiten Monitor und `/trace`.

---

## 10. Bekannte Einschränkungen dieses Release Candidates

Dies ist ein Release Candidate. Bitte melde uns, was funktioniert und was nicht.

- **Wenig mit Funk-Hardware getestet.** 6PACK ist an einem TNC2C bestätigt (Empfang, Senden, Digipeating), das AS296-Modem durch einen Bericht (Empfang, Senden, Digipeating bei 9600 bit/s). Kein KISS-TNC ist bestätigt, und kein Connect über Funk.
- **(X)Net-Nachbarn** sind nicht mit einem echten (X)Net bestätigt; Pfadabfragen zwischen Nodes werden nicht beantwortet.
- **Die Windows-Korrekturen dieses Release** wurden in virtuellen Maschinen mit Testbauten erprobt, noch nicht mit dem veröffentlichten Installer und nicht auf einem echten PC.
- **Mehrere Funkgeräte an einem TNC** sind nicht an einem echten TNC erprobt.
- **Zwei Nodes rufen sich über das Internet an:** Überholt dabei ein Paket seine eigene Wiederholung, kann der Link etwa 3 Minuten unten bleiben.
- **Node-Benutzer:** Scheitert ein weiterführender `CONNECT` oder trennt die Gegenstation, können Zeilen, die noch im TNC des Benutzers warten, danach ankommen und als Node-Befehle gelesen werden.
- **Links zwischen Nodes** wurden über lokales AXUDP mit FlexNet verglichen, nicht über Funk.
- **DAMA** ist über die Internet-Strecke (AXUDP) und in der Simulation geprüft, nicht auf einem Funkkanal.
- **Die Programme sind nicht signiert.** Windows SmartScreen zeigt "Unbekannter Herausgeber", und der macOS-Gatekeeper blockiert den Download, bis Du das Quarantäne-Kennzeichen entfernst (siehe Abschnitte 3.1 und 3.4).
- **Ältere Linux-Distributionen** starten die Pakete womöglich nicht (gebaut auf Ubuntu 24.04).
- **Kein Paket für Intel-Macs**, und noch kein `.deb`- oder `.pkg`-Paket.
- **AXIP (rohes IP) gibt es nur unter Linux und macOS**, nicht unter Windows.
- **IPv6 wird nicht** über AX.25 übertragen.
- Mit Port-SSIDs stimmen gemessene CONNECT-, FIND- und ausgewählte CONVERS-Ausgaben überein. Begrüßung und weitere Befehle unterscheiden sich. Komprimierte Routing-Verbindungen, exakte Wiederholzeiten und administrative Befehle sind noch unvollständig.

Alle bekannten Probleme stehen in [known-issues.md](known-issues.md) (auf Englisch). Mehr Einzelheiten stehen in `docs/user-manual.md` (das ausführliche Handbuch, auf Englisch) und `docs/compatibility.md` (was mit FlexNet kompatibel ist und auf welcher Stufe).

73 und viel Spaß mit Packet!
