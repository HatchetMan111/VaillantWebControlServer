# 🌡️ Webcontrol-Proxmox

**One-Click-VM-Installer für [Webcontrol](https://github.com/stadid/webcontrol)** – die selbst-gehostete Alternative zu Vaillant myVAILLANT / MultiMATIC / SensoAPP auf Basis von `ebusd`. Statt einen eigenen Mini-PC nur für die Heizungssteuerung laufen zu lassen, wird die offizielle Webcontrol-VM-Appliance (`.ova`) per USB-Passthrough für den eBUS-Adapter auf Proxmox gehostet.

> ⚠️ **Das ist eine Fremd-Appliance, kein Open-Source-Umbau:** Der Webcontrol-Kern (Perl-Controllerlogik) ist proprietär/geschützt, verteilt als fertiges VM-Image. Dieser Installer importiert genau dieses Image unverändert (mit Prüfsummen gegen die gepinnte Version), konfiguriert es aber Proxmox-gerecht (UEFI, SATA/E1000 wie in der Hersteller-OVF, USB-Passthrough, feste MAC).

## Voraussetzungen (physische Hardware – Pflicht!)

Ohne diese drei Punkte läuft nichts, der Installer kann sie nicht ersetzen:

1. **Vaillant-Heizung mit kabelgebundenem Regler VRC 700 oder VRC 720** (andere Regler werden von Webcontrol nicht unterstützt; ohne Regler kein Betrieb)
2. **eBUS-Adapter** am Proxmox-Host
   - Empfohlen: USB-Adapter mit CP2102-Chip (VID:PID `10c4:ea60`, z. B. der Adapter vom ebusd-Projekt / Floris Romeijn) – wird automatisch erkannt und per USB-Passthrough in die VM gehängt
   - Auch erkannt: CH340 (`1a86:7523`), FTDI (`0403:6001`/`0403:6010`)
   - Oder: LAN-Adapter per TCP (`--usb none`, Adresse danach in der Webcontrol-UI unter *Settings → EBUSD Configuration* eintragen, z. B. `-d 192.168.1.50:9999` im *plain protocol*)
3. **x86-64-Proxmox-Host** (das VM-Image ist x86-64-only) mit einem Storage für ~65 GiB **virtuelle** Diskgröße – **Thin-Pool empfohlen** (`local-lvm`): Die OVA belegt thin nur den tatsächlichen Inhalt (~3 GB), auf `dir`-Storage würde `qm importdisk` eine volle 65-GB-Datei schreiben.

Die VM selbst braucht nur 2 vCPU / 4 GB RAM (Minimum 2 GB), `onboot=1`, Bridge-Netz mit DHCP. Die Web-UI lauscht auf **Port 80 (HTTP, ohne TLS – nur im LAN/VPN nutzen!)**.

## Installation

Auf dem Proxmox-Host als root (Einzeiler):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/VaillantWebControlServer/main/install/webcontrol.sh)"
```

> **Repo:** [HatchetMan111/VaillantWebControlServer](https://github.com/HatchetMan111/VaillantWebControlServer) – der Einzeiler oben lädt `install/webcontrol.sh` von dort.

### Was der Installer tut

1. **Preflight:** root, `qm` vorhanden, x86-64, Storage existiert (sonst Liste der vorhandenen Storages), Thin-Storage-Warnung bei 65-GB-Image
2. **eBUS-USB-Adapter erkennen** (`lsusb`: CP2102/CH340/FTDI) oder `--usb VID:PID` / `--usb none`
3. **Image beschaffen:** Release-ZIP von GitHub laden (~666 MB; danach Cache unter `/root/webcontrol-proxmox/cache/`, Re-Runs laden nicht erneut), **ZIP-SHA256 gegen die gepinnte Version** (`v2026.11.14_VM_image`) prüfen, ZIP-Integrität (`unzip -t`), OVA entpacken, **mitgelieferte Herstellersumme** (`Webcontrol.sha256`) gegen die OVA prüfen, VMDK extrahieren. Alternativ `--local-ova <pfad>` (`.zip`/`.ova`/`.vmdk`, kein Download) oder `--latest`
4. **VM anlegen:** `--bios ovmf` + efidisk (Pflicht – mit SeaBIOS-Default bootet dieses Image nicht), Disk als **SATA** und Netz als **E1000** (exakt wie in der Hersteller-OVF; kein VirtIO-Boot-Risiko), feste MAC (`52:54:00:…`), `onboot=1`
5. **Disk:** `qm importdisk` → `sata0`, Boot-Reihenfolge `sata0`
6. **USB-Passthrough:** `--usb0 host=<VID:PID>` vor dem ersten Start
7. **Start + Verifikation:** VM-Status „running“ pollen, IP finden (Guest-Agent falls vorhanden, sonst ARP-Tabelle der Bridge per fester MAC), Web-UI auf Port 80 mit HTTP 200 bestätigen
8. **Summary** mit URL, Benutzer und den exakten Ersteinrichtungs-Schritten (s. u.)

Der Installationszustand (VM-ID, Release-Tag, MAC, USB-ID) wird host-seitig in `/root/webcontrol-proxmox/state.conf` gespeichert – `--status`/`--update`/`--uninstall` lesen ihn.

### Optionen

| Option | Default | Bedeutung |
|---|---|---|
| `--id ID` | nächste freie ab 200 | VM-ID (CTs und VMs) |
| `--hostname NAME` | `vaillantEBUS` | VM-Name |
| `--storage NAME` | `local-lvm` | Storage für Disk + efidisk |
| `--cores N` / `--memory MB` | `2` / `4096` | VM-Ressourcen (min. 2048 MB) |
| `--bridge BR` | `vmbr0` | Netzwerk-Bridge |
| `--mac MAC` | generiert | Feste VM-MAC |
| `--usb WERT` | `auto` | `auto` (CP2102/CH340/FTDI erkennen) \| `none` (LAN-Adapter) \| `VID:PID` |
| `--release TAG` | `v2026.11.14_VM_image` | Gepinnte VM-Version |
| `--latest` | – | Neuesten `_VM_image`-Tag von GitHub auflösen |
| `--local-ova PFAD` | – | Lokales `.zip`/`.ova`/`.vmdk` statt Download |
| `--no-start` | – | VM nur anlegen, nicht starten |
| `--force` | – | Vorhandene VM gleichen Namens löschen + neu anlegen (**Datenverlust!**) |
| `--yes` / `-y` | – | Rückfragen überspringen |
| `--update` | – | Nur Versions-Check (s. Update-Abschnitt) |
| `--attach-usb` | – | eBUS-USB-Adapter nachträglich anhängen (erkennt ihn, setzt `usb0`, startet VM neu – **ohne Datenverlust**; `--usb VID:PID` für feste Vorgabe) |
| `--uninstall` | – | VM stoppen + löschen (inkl. aller Webcontrol-Daten!) |
| `--status` | – | Status, Config (UEFI/USB/MAC), IP, Web-UI-Check |
| `--debug` | – | Voller `bash -x`-Trace |

## Nach der Installation (Ersteinrichtung in Webcontrol)

Der Installer druckt die URL direkt in der Summary – dort geht es weiter:

1. **`http://<VM-IP>/` öffnen** (Port 80) → Benutzername **`webcontrol`** + eigenes Passwort festlegen. Der angezeigte **Recovery-Code** wird zum Zurücksetzen gebraucht – sicher aufbewahren! (Root-Zugang der Appliance laut Hersteller-README: `root` / `whatisinside`, SSH ist standardmäßig aus und wird über *Settings → Developer Tools* aktiviert.)
2. **Equipment Search** ausführen (*Settings → Adapting Controls…*) → gefundene Zonen/Heizkreise bestätigen
3. **eBUS-Gerät prüfen:** Default ist `-d /dev/ttyUSB0` (USB-Passthrough). LAN-Adapter: dort `-d <adapter-ip>:9999` eintragen (*plain protocol*, Ethernet bevorzugt – das „enhanced protocol“ ist mit der eingebauten alten `ebusd 23.3` instabil, Hersteller-Wiki)
4. **Lizenz:** Die Basic-Version (1 Zone, 1 Heizkreis) ist kostenlos und ohne Zeitlimit. Für mehr Zonen/Kreise oder Kaskade gibt es die Full-Lizenz (einmalig ≤ 39 $, pro Regler-Seriennummer, Updates inklusive) unter *Settings → Licensing* in Webcontrol.

## Update

**Das eigentliche Software-Update läuft IN Webcontrol** (dort bleiben alle Einstellungen erhalten):

1. `… --update` ausführen – zeigt nur, welche VM-Version installiert ist und welche die neueste ist, inkl. der exakten Schritte
2. Neues **CU-ZIP** (`Webcontrol_CU_*.zip`, ~6,5 MB – *nicht* das 666-MB-VM-Image) vom Ziel-Release laden
3. In Webcontrol: *Settings → Software-Update* → CU-ZIP hochladen → Reboot abwarten

`--force` legt dagegen eine **frische VM** an und löscht die alte (Einstellungen weg) – nur für Test-Neuaufbau gedacht.

## Deinstallieren / Status

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/VaillantWebControlServer/main/install/webcontrol.sh)" --status
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/VaillantWebControlServer/main/install/webcontrol.sh)" --uninstall --yes
```

`--uninstall` stoppt und löscht die VM inkl. aller Daten (mit Rückfrage, `--yes` überspringt sie) und entfernt die State-Datei.

## Zusammenspiel mit Home Assistant

**Beides geht, aber nur mit genau *einem* `ebusd`:** Der eBUS-Adapter kann von nur einer Instanz als Master bedient werden. Webcontrol bringt seine eigene `ebusd 23.3` mit und erwartet den Adapter selbst – eine zweite `ebusd` für HA am selben Adapter funktioniert nicht. Wer HA parallel will, muss *eine* zentrale `ebusd` betreiben (z. B. per MQTT aus der Webcontrol-VM heraus oder als separater Dienst) und vermeiden, dass beide Systeme dieselben Parameter schreiben (HA-Automationen vs. Webcontrol-Zeitprogramme → Ping-Pong am Regler). Der dokumentierte, wartbare Weg ist: **Webcontrol zum Einstellen** (Mensch, UI) *oder* **HA + ebusd zum Automatisieren** – nicht beides schreibend. Ein bestehender `HeizungsWächter` (Zigbee) läuft von Webcontrol völlig unabhängig weiter.

## Grenzen & Risiken (ehrlich)

- **Proprietärer Kern:** Die Controller-Logik ist geschützt; Shell-/ebusd-Konfigurationsdateien und ausgewählte Skripte sind einsehbar, der Kern nicht. Kein offizielles GitHub-Repo = kein Fork von Kern-Code möglich. Das Image enthält Root-Zugangsdaten (`root`/`whatisinside`, vom Hersteller so dokumentiert, zur eigenen Prüfung) – VM nur ins vertraute LAN stellen.
- **UI nur auf Russisch:** Webcontrol hat (Stand 2026.11.14) keine eingebaute Mehrsprachigkeit und keinen Sprachschalter – auch kein Englisch (englische Lokalisierung ist laut Entwickler-Wiki in Arbeit, künftige Updates sind für Lizenzkunden kostenlos). Praktische Lösung: **Browser-Übersetzung** (Chrome/Edge: Rechtsklick → „Übersetzen“, Russisch→Deutsch automatisch; Firefox: eingebaute Übersetzungen). Nach Navigation/Aktionen wird ggf. neu übersetzt.
- **Nur HTTP:** Keine TLS-Verschlüsselung der Web-UI. Nur hinter LAN/VPN betreiben.
- **Nur VRC 700/720, nur x86-64,** keine Kühlungs-/Lüftungs-UI (bislang), keine HA-Integration von Haus aus.
- **Alte `ebusd 23.3`** im Image (LAN-Adapter nur im plain protocol stabil, s. o.).
- **USB:** Adapter fest am PVE-Host lassen und nicht mit anderen USB-Geräten verwechseln – beim Umstecken kann sich der `ttyUSB*`-Name in der VM verschieben (dann EBUSD-Device in der UI korrigieren).
- **65-GB-Disk:** Image virtuell 65 GiB groß → Storage-Planung beachten (thin!).

## Tests

```bash
test/run-harness.sh        # alle Cases
test/run-harness.sh fresh_install status_running   # einzelne Cases
```

Mock-Harness (kein Proxmox nötig, `unshare -rm` + Fakebins für `qm/pct/pvesm/curl/unzip/tar/lsusb/ip`): **34 Cases / 127 Assertions**, u. a. Frischinstallation mit USB-Autoerkennung, ZIP-SHA-Mismatch-Abbruch, LAN-Modus ohne USB, explizites `--usb`, lokales Image ohne Download, Image-Cache-Wiederverwendung, `--cpu`-Regression (Live-Bug), Disk-Referenz per `qm config` statt Ausgabe-Parsing (Live-Bug 2), Import-Abbruch mit Fehltext, IP-Fund erst nach Broadcast-Ping/Sweep (Live-Fund), saubere IP-Timeout-Diagnose statt verkrümmter Ausgabe, `--attach-usb` (Adapter nachrüsten inkl. Abbruch ohne Adapter), VM-Name `vaillantEBUS` inkl. Legacy-Fallback auf `webcontrol`, ID-Kollisionen, `--force`, Status laufend/gestoppt/fehlt, Deinstall-Schutz ohne Bestätigung, Update-Check gleich/neuer, IP-Timeout, tote Web-UI, fehlender Storage, Einzeiler-`$0`-Fallback + `--`-Trenner, Fehlerkette mit Exit-Code, Nicht-root-Abbruch. Zusätzlich ShellCheck sauber und das echte Release-Archiv (`v2026.11.14_VM_image`, 666 MB) lokal inspiziert (ZIP-Inhalt, OVA-Member, OVF-Hardware SATA/E1000, SHA256 der ZIP und der OVA verifiziert).

**Live-Stand (ProxSmartHome, VM 204):** OVA-Import + OVMF-Boot + SATA/E1000 laufen, IP-Fund aktiv per Sweep (`http://10.120.1.78/`), Web-UI HTTP 200, Ersteinrichtungs-Screen (Passwort setzen) erreicht. **Offen:** Passwort + Recovery-Code speichern, Equipment Search, **USB-Adapter physisch anschließen** (wurde am Host nicht erkannt) und per `--attach-usb` anhängen, dann Equipment-Suche am echten VRC 700/720, Reboot-Test (`onboot`), DHCP-Reservierung für die VM-IP, danach Full-Lizenz-/HA-Entscheidung.
