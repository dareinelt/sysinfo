# sysinfo

![Live-Infokasten vor dem Login auf tty1](docs/screenshot.png)

Automatisierte Ersteinrichtung für Ubuntu-Systeme mit Intel-CPU und einer oder mehreren
NVIDIA-Grafikkarten: Systemaktualisierung, Treiberinstallation, Firmwareaktualisierung und ein
Live-Infokasten vor dem Login auf `tty1`.

Entwickelt und getestet auf Ubuntu 26.04 LTS (Intel Core i7-6700, NVIDIA Quadro RTX 4000).

## Enthaltene Aufgaben

Ein einziges Skript (`sysinfo.sh`) erledigt alles:

1. **Systemaktualisierung**
   - `apt-get update` und `apt-get full-upgrade` (noninteractive, mit Lock-Timeout für unattended-upgrades)
   - optionaler `snap refresh` und `apt autoremove`
2. **Treiberinstallation**
   - `linux-firmware`, `fwupd`, `nvtop`, `pciutils`, `dmidecode`, `ubuntu-drivers-common`, `intel-microcode` (falls verfügbar)
   - NVIDIA: `ubuntu-drivers install` (empfohlener Treiber, z. B. `nvidia-driver-620-open`), mit Fallback auf den als „recommended“ markierten Treiber
   - **CUDA-Toolkit**: passend zum System/Treiber wird das Ubuntu-Paket `nvidia-cuda-toolkit` (CUDA 12.4 unter Ubuntu 26.04; Treiber 620 unterstützt bis CUDA 13.5) ermittelt und installiert
   - Intel: nutzt den Kernel-Treiber `i915` (Firmware über `linux-firmware`)
3. **Firmwareaktualisierung**
   - Paket-Firmware über `linux-firmware` (apt)
   - Geräte-/UEFI-Firmware über `fwupd`/LVFS: `fwupdmgr refresh`, `get-updates`, `update`
   - Fehler bei LVFS/keinen Geräten werden abgefangen und geloggt, ohne den Lauf abzubrechen
4. **Infokasten vor dem Login (tty1)**
   - Live-Dashboard oberhalb des echten `agetty`/`login`-Prompts, Aktualisierung jede Sekunde
   - Anzeige: CPU-Typ und Bezeichnung, Arbeitsspeicher (Menge, Anzahl Module, Geschwindigkeit in MT/s), NVIDIA-Grafikkarte(n) + Treiber + CUDA-Toolkit-Version + PCIe-Link (z. B. `PCIe 3.0 x16`) + VRAM, CPU- und RAM-Auslastung (bei Mehr-Sockel-Systemen zusätzlich je Sockel), GPU- und VRAM-Auslastung (bei mehreren GPUs je GPU eine kombinierte Zeile), CPU-Kern- und GPU-Temperatur (bei Mehr-Sockel-Systemen je Sockel Paket- und maximale Kerntemperatur), freier SSD-Speicher, Netzwerk-Schnittstelle mit Link-Geschwindigkeit und aktueller Ein-/Ausgangsrate
   - RAM-Module werden über `dmidecode` ermittelt (Anzahl, Kapazität, DDR-Typ, konfigurierte Geschwindigkeit z. B. 2133/2666/2933/3200 MT/s); ohne `dmidecode` wird die nutzbare Gesamtmenge angezeigt
   - **Multi-GPU**: alle NVIDIA-GPUs werden erkannt und einzeln dargestellt (siehe Abschnitt [Multi-GPU](#multi-gpu))
   - **Netzwerk**: nur physische Interfaces werden berücksichtigt (Schnittstelle der Default-Route; virtuelle Interfaces wie `lo`, Bridges, Bonds, `veth`, `tun` werden ignoriert); die Traffic-Raten werden relativ zur Link-Geschwindigkeit grün (< 60 %), gelb (60–85 %) oder rot (≥ 85 %) eingefärbt, bei 0 B/s blau
   - Anmeldeaufforderung unten in einer abgetrennten Zeile; während einer angemeldeten Sitzung pausiert das Dashboard und erscheint nach dem Logout wieder
   - Credit-Zeile zentriert unter dem Kasten: `sysinfo by Daniel-André Reinelt`

## Voraussetzungen

- Ubuntu (getestet mit 26.04 LTS), x86_64
- Intel-CPU und NVIDIA-GPU (andere Systeme werden nicht abgebrochen, NVIDIA-Schritte werden übersprungen)
- root-Rechte (`sudo`)
- Internetzugang für apt und ggf. LVFS

## Nutzung

```bash
gh repo clone dareinelt/sysinfo
cd sysinfo
sudo ./sysinfo.sh
```

Am Ende wird ein Neustart empfohlen/erforderlich, falls Kernel, Treiber oder Firmware aktualisiert wurden. Optional kann das Skript direkt neu starten:

```bash
sudo ./sysinfo.sh --reboot
```

### Optionen

| Option | Beschreibung |
|---|---|
| `--reboot` | System nach erfolgreichem Abschluss automatisch neu starten |
| `--skip-firmware` | Firmwareaktualisierung über `fwupd`/LVFS überspringen |
| `-h`, `--help` | Hilfe anzeigen |

## Infokasten im Detail

Das Skript installiert:

- `/usr/local/bin/prelogin-dashboard.py` – Dashboard (Python 3, nur Standardbibliothek)
- `/etc/systemd/system/prelogin-dashboard.service` – systemd-Service
- `/etc/systemd/system/getty@tty1.service.d/prelogin.conf` – Drop-in für `getty@tty1` (u. a. `--issue-file=/dev/null`, `TTYVTDisallocate=no`, `TTYVHangup=no`)

Ablauf:

- Nach Abschluss des Bootvorgangs übernimmt das Dashboard `tty1`, zeichnet den Kasten und setzt die Anmeldeaufforderung auf die reservierte Zeile. Der echte `agetty`/`login`-Prozess bleibt aktiv und liest Benutzername/Passwort.
- Während der Benutzername- oder Passwortabfrage werden die dynamischen Werte jede Sekunde per Cursor-Save/Restore aktualisiert, ohne die Eingabe zu stören.
- Während einer angemeldeten Sitzung zeichnet das Dashboard nicht; nach dem Logout erscheint es erneut.
- Layout: Kasten (CPU, Arbeitsspeicher-Module, GPU bzw. Grafikkarten mit `Treiber … · CUDA … · … GiB VRAM`, Auslastungen, Temperaturen, SSD, Netzwerk), darunter zentriert `sysinfo by Daniel-André Reinelt`, darunter eine Trennlinie und ganz unten die Anmeldeaufforderung.
- Statuszeile im Kasten: `Stand <Wochentag> <Datum> <Uhrzeit> <Zeitzone> · Aktualisierung alle 1 s`, z. B. `Stand Fr 25.12.2026 13:15:26 UTC · Aktualisierung alle 1 s` (Zeitzone des Systems, z. B. `UTC`, `CET`/`CEST`).

### Multi-GPU

Auf Systemen mit mehreren NVIDIA-Grafikkarten werden alle GPUs über `nvidia-smi` erfasst. Die Kopfzeile zeigt die Anzahl und das Modell sowie das gesamte VRAM; darunter erhält jede GPU einen eigenen Eintrag `GPU 0`, `GPU 1`, … mit Auslastung, VRAM, PCIe-Link und Temperatur. Die separate Zeile `GPU-Temperatur` entfällt in diesem Fall, da die Temperatur je GPU in der jeweiligen Zeile erscheint.

Der PCIe-Link wird je GPU als maximal mögliche Anbindung angezeigt (z. B. `PCIe 3.0 x16`, `PCIe 4.0 x8`), ermittelt aus `nvidia-smi` (`pcie.link.gen.max`/`pcie.link.width.max`) mit Fallback auf `/sys/bus/pci/devices/<bus>/max_link_speed` bzw. `max_link_width`. Bei einer einzelnen GPU steht der Link in der Treiberzeile (`Treiber … · CUDA … · PCIe … · … GiB VRAM`).

**Gleiche Modelle:** Die Kopfzeile fasst identische Karten zusammen (z. B. `2x NVIDIA RTX A5000`), jede GPU erhält eine kompakte Zeile mit Auslastung, VRAM, PCIe-Link und Temperatur.

![Infokasten mit zwei gleichen NVIDIA-GPUs (Mock-Daten)](docs/screenshot-multi-gpu.png)

**Mischbestückung:** Bei unterschiedlichen Modellen (z. B. NVIDIA Quadro RTX 4000 und Quadro P620) zeigt die Kopfzeile `2 GPUs` und das gesamte VRAM; jede GPU erhält einen eigenen Block mit Modellname und darunter Auslastung, VRAM, PCIe-Link und Temperatur. So ist eindeutig, welche Werte zu welcher Karte gehören.

![Infokasten mit gemischten NVIDIA-GPUs: Quadro RTX 4000 und Quadro P620 (Mock-Daten)](docs/screenshot-multi-gpu-mixed.png)

Beide Beispiele wurden mit den Mock-Daten des Dashboards erzeugt (`prelogin-dashboard.py --mock --size=100x30` bzw. `--mock=mixed --size=100x30`).

### Mehr-Sockel-Systeme

Bei Systemen mit mehreren CPU-Sockeln (z. B. Dual-Socket Xeon) wird die Ausgabe nach Sockeln gruppiert:

- **Prozessor:** Kopfzeile `2x <CPU-Modell>` (bei unterschiedlichen CPUs `Sockel 0: … · Sockel 1: …`) und darunter `2 Sockel · <Kerne> Kerne / <Threads> Threads · <Codename>`.
- **CPU-Auslastung:** Der Gesamtwert wird mit `gesamt` gekennzeichnet, darunter erhält jeder Sockel eine eigene Zeile `Sockel 0`, `Sockel 1` mit Balken und Prozentwert (ermittelt aus `/proc/stat` je logischer CPU, gruppiert über `/sys/devices/system/cpu/cpu*/topology/physical_package_id`).
- **CPU-Temperatur:** Je Sockel eine Zeile `Sockel N: Paket … °C · max. Kern … °C` (aus den coretemp-hwmon-Geräten je Package). Auf Single-Socket-Systemen bleibt die bisherige Darstellung mit allen Kernwerten in einer Zeile erhalten.

Das Beispiel zeigt ein Dual-Socket-System mit 2× Intel Xeon Gold 6248, erzeugt mit den Mock-Daten des Dashboards (`prelogin-dashboard.py --mock=dual --size=100x32`):

![Infokasten auf einem Dual-Socket-System (Mock-Daten)](docs/screenshot-multi-socket.png)

### Deaktivieren / Entfernen

```bash
sudo systemctl disable --now prelogin-dashboard.service
sudo rm -f /etc/systemd/system/prelogin-dashboard.service \
           /etc/systemd/system/getty@tty1.service.d/prelogin.conf \
           /usr/local/bin/prelogin-dashboard.py
sudo rmdir --ignore-fail-on-non-empty /etc/systemd/system/getty@tty1.service.d
sudo systemctl daemon-reload
sudo systemctl restart getty@tty1.service
```

## Firmware-Hinweise

- `linux-firmware` wird über apt aktuell gehalten.
- Geräte-/UEFI-Firmware wird über `fwupdmgr` (LVFS) aktualisiert, sofern das Gerät LVFS unterstützt und ein ESP vorhanden ist.
- BIOS-Updates, die nicht über LVFS angeboten werden, müssen weiterhin über den Hersteller eingespielt werden.

## Logging

Alle Schritte werden nach `/var/log/sysinfo-install.log` geschrieben. Das Skript ist idempotent und kann erneut ausgeführt werden.
