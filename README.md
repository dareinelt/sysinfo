# sysinfo

![Live-Infokasten vor dem Login auf tty1 unter Last: CPU- und GPU-Auslastung, VRAM, Temperaturen, SSD mit SMART-Status, Netzwerktraffic und CUDA 13.5](docs/screenshot.png)

Automatisierte Ersteinrichtung für Ubuntu-Systeme mit Intel-CPU und einer oder mehreren
NVIDIA-Grafikkarten: Systemaktualisierung, Treiberinstallation, Firmwareaktualisierung und ein
Live-Infokasten vor dem Login auf `tty1`.

Entwickelt und getestet auf Ubuntu 26.04 LTS (Intel Core i7-6700, NVIDIA Quadro RTX 4000).
Unterstützte NVIDIA-Generationen: **Pascal bis Blackwell** (inkl. Tesla-/Quadro-Karten wie Tesla T10 oder Tesla P100).

## Enthaltene Aufgaben

Ein einziges Skript (`sysinfo.sh`) erledigt alles:

1. **Systemaktualisierung**
   - `apt-get update` und `apt-get full-upgrade` (noninteractive, mit Lock-Timeout für unattended-upgrades)
   - optionaler `snap refresh` und `apt autoremove`
2. **Treiberinstallation**
   - `linux-firmware`, `fwupd`, `nvtop`, `pciutils`, `dmidecode`, `smartmontools`, `curl`, `ubuntu-drivers-common`, `intel-microcode` (falls verfügbar)
   - NVIDIA: Die GPU-Generation wird erkannt und die dazu passende Treiberversion gewählt (siehe [GPU-Generation, Treiber und CUDA-Toolkit](#gpu-generation-treiber-und-cuda-toolkit)); bei Turing und neuer z. B. der empfohlene Treiber (`nvidia-driver-620-open`), bei Pascal/Volta der letzte unterstützte Branch (`nvidia-driver-580`, proprietär). Bevorzugt werden vorgebaute, von Canonical signierte Kernelmodule (`linux-modules-nvidia-…`) installiert, damit der Treiber auch mit aktivem Secure Boot ohne MOK-Enrollment lädt; nur falls für den Kernel, der nach dem Neustart läuft, keine vorgebauten Module verfügbar sind, wird auf DKMS zurückgegriffen
   - **CUDA-Toolkit**: Für jede GPU-Generation wird das **aktuellste kompatible** CUDA-Toolkit ermittelt und installiert – Kandidaten sind das Ubuntu-Paket `nvidia-cuda-toolkit` (12.4 unter Ubuntu 26.04) und die Pakete `cuda-toolkit-<M>-<m>` aus dem offiziellen NVIDIA-CUDA-Repository (über `cuda-keyring`; für Turing und neuer z. B. CUDA 13.5, das für Blackwell zwingend erforderlich ist). Geprüft wird gegen Generation, Mindest-Treiber und aktive UMD-Version; passt keine Version zu allen GPUs oder schlägt die Installation fehl, wird das Toolkit mit Begründung übersprungen und der Lauf fortgesetzt. Ein aus dem NVIDIA-Repo installiertes Toolkit wird über `/usr/local/cuda` und `/etc/profile.d/cuda.sh` systemweit bereitgestellt; ein älteres Ubuntu-Toolkit wird dabei entfernt
   - Intel: nutzt den Kernel-Treiber `i915` (Firmware über `linux-firmware`)
3. **Firmwareaktualisierung**
   - Paket-Firmware über `linux-firmware` (apt)
   - Geräte-/UEFI-Firmware über `fwupd`/LVFS: `fwupdmgr refresh`, `get-updates`, `update`
   - Fehler bei LVFS/keinen Geräten werden abgefangen und geloggt, ohne den Lauf abzubrechen
4. **Infokasten vor dem Login (tty1)**
   - Live-Dashboard oberhalb des echten `agetty`/`login`-Prompts, Aktualisierung jede Sekunde
   - Anzeige: CPU-Typ und Bezeichnung, Kernel-Version, Arbeitsspeicher (Menge, Anzahl Module, Geschwindigkeit in MT/s), NVIDIA-Grafikkarte(n) + Treiber + CUDA-Toolkit-Version + PCIe-Link (z. B. `PCIe 3.0 x16`) + VRAM, CPU- und RAM-Auslastung (bei Mehr-Sockel-Systemen zusätzlich je Sockel) samt CPU-Leistungsaufnahme in Watt, GPU- und VRAM-Auslastung inkl. GPU-Leistungsaufnahme in Watt (bei mehreren GPUs je GPU eine kombinierte Zeile), CPU-Kern- und GPU-Temperatur (bei Mehr-Sockel-Systemen je Sockel Paket- und maximale Kerntemperatur), freier SSD-Speicher inkl. SMART-Status, Netzwerk-Schnittstelle mit IPv4-Adresse, Link-Geschwindigkeit und aktueller Ein-/Ausgangsrate, Systemlaufzeit (Uptime)
   - RAM-Module werden über `dmidecode` ermittelt (Anzahl, Kapazität, DDR-Typ, konfigurierte Geschwindigkeit z. B. 2133/2666/2933/3200 MT/s); ohne `dmidecode` wird die nutzbare Gesamtmenge angezeigt
   - **SMART-Status**: Der Zustand aller Datenträger, auf denen das Root-Dateisystem liegt (auch hinter LVM, LUKS oder md-RAID), wird über `smartctl -j -H -A` (smartmontools) ermittelt und der schlechteste Wert hinter `% frei` angezeigt – `SMART OK` (grün), `SMART Warnung` (gelb, z. B. kritische Attribute > 0, NVMe-Warnbits, Abnutzung ≥ 90 % oder verfügbarer Reserve ≤ 10 %) oder `SMART Fehler` (rot, Gesamtstatus fehlgeschlagen); ohne SMART-Unterstützung mindestens eines Datenträgers `SMART n/a` (grau). Command-Timeouts (ID 188) und CRC-Fehler (ID 199) führen nur zu einer Warnung, wenn der Datenträger sie selbst als kritisch meldet
   - **Multi-GPU**: alle NVIDIA-GPUs werden erkannt und einzeln dargestellt (siehe Abschnitt [Multi-GPU](#multi-gpu))
   - **Netzwerk**: nur physische Interfaces werden berücksichtigt (Schnittstelle der Default-Route; virtuelle Interfaces wie `lo`, Bridges, Bonds, `veth`, `tun` werden ignoriert); angezeigt werden Interface-Name, IPv4-Adresse (z. B. `enp4s0 · 192.168.25.95 · 1 Gbit/s`), Link-Geschwindigkeit und aktuelle Ein-/Ausgangsrate; die Traffic-Raten werden relativ zur Link-Geschwindigkeit grün (< 60 %), gelb (60–85 %) oder rot (≥ 85 %) eingefärbt, bei 0 B/s blau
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

Im Terminal begleitet der [Installationsassistent](#installationsassistent) den gesamten Ablauf. Am Ende wird ein Neustart empfohlen/erforderlich, falls Kernel, Treiber oder Firmware aktualisiert wurden. Optional kann das Skript direkt neu starten:

```bash
sudo ./sysinfo.sh --reboot
```

### Optionen

| Option | Beschreibung |
|---|---|
| `--reboot` | System nach erfolgreichem Abschluss automatisch neu starten |
| `--skip-firmware` | Firmwareaktualisierung über `fwupd`/LVFS überspringen |
| `--dry-run` | GPU-Generation erkennen und anzeigen, welche Treiber-/CUDA-Version installiert würde – ohne Änderungen am System |
| `--no-ui` | Einfache Textausgabe statt des Assistenten |
| `-h`, `--help` | Hilfe anzeigen |

### Installationsassistent

![Installationsassistent während der Treiberinstallation: Ablauf, aktueller Vorgang, laufende Downloads und Protokoll](docs/screenshot-assistant.png)

*Aufnahme aus einer Testumgebung (Ubuntu 26.04, echte Downloads, simulierte GPU).*

Beim Aufruf in einem Terminal öffnet sich ein Vollbild-Assistent (Python 3, nur Standardbibliothek; keine zusätzlichen Pakete):

- **Startseite:** erkanntes System, geplante Schritte und die Optionen Geräte-Firmware (`F`) und automatischer Neustart (`N`). `Enter` startet sofort, sonst beginnt die Installation nach 20 Sekunden von selbst; eine beliebige Taste hält den Countdown an. Bei `--dry-run` entfällt die Startseite.
- **Ablauf:** alle Schritte und Aufgaben mit Status (wartet, läuft, fertig, Hinweis, entfällt, Fehler) und Dauer, dazu der Gesamtfortschritt. Er ist nach typischer Dauer gewichtet und damit ein Näherungswert.
- **Aktueller Vorgang:** was gerade geschieht, z. B. `Entpacken: libnvidia-gl-620`, Fortschritt in Prozent, `105 von 184 Paketen fertig` und Speicherbedarf. Angezeigt wird auch, wenn die Paketverwaltung durch einen anderen Prozess gesperrt ist (z. B. `unattended-upgrades`) oder länger keine Ausgabe kam.
- **Downloads:** Gesamtmenge, Geschwindigkeit samt Verlauf, Restzeit und Dateianzahl sowie jede laufende Datei mit Größe und Prozentwert – für apt, Snap, `fwupd` und die Abrufe aus dem NVIDIA-CUDA-Repository, soweit das jeweilige Programm die Werte meldet.
- **Protokoll:** die letzten Ausgaben; `L` öffnet das vollständige, blätterbare Protokoll.
- **Abschluss:** Ergebnis je Schritt, Zusammenfassung, Hinweise bzw. Fehler mit den letzten Ausgaben und auf Wunsch der Neustart (`N`). Mit `--reboot` startet das System nach 15 Sekunden neu, `Esc` hält das an. Eine Kurzfassung bleibt nach dem Beenden im Terminal stehen.

**Abbrechen** (`Strg+C` oder `Q`, mit Rückfrage): Downloads werden sofort angehalten. Eine laufende Paketinstallation wird erst abgeschlossen, damit keine halb installierten Pakete zurückbleiben. Danach kann das Skript jederzeit erneut gestartet werden.

**Verbindungsabbruch:** Bricht z. B. die SSH-Verbindung ab, läuft die Installation im Hintergrund weiter; der Stand lässt sich mit `sudo tail -f /var/log/sysinfo-install.log` verfolgen.

Ohne Terminal (Pipe, Cron, Ansible), bei `TERM=dumb`, ohne UTF-8 oder mit `--no-ui` erscheint die einfache Textausgabe ohne Rückfragen. Die Darstellung passt sich der Fenstergröße an (mindestens 48x14 Zeichen, mit Ablaufliste ab 76 Spalten).

### GPU-Generation, Treiber und CUDA-Toolkit

Damit keine inkompatiblen Treiber- oder CUDA-Kombinationen installiert werden, erkennt `sysinfo.sh` die Generation jeder NVIDIA-GPU und wählt Treiber und CUDA-Toolkit passend aus:

- **Erkennung:** Alle NVIDIA-GPUs werden über den PCI-Bus erfasst, auch solche, die der gerade aktive Treiber nicht unterstützt (an VMs durchgereichte Karten mit `vfio-pci` zählen nicht mit). Die Generation wird bevorzugt über `nvidia-smi --query-gpu=compute_cap` bestimmt (wenn der Treiber bereits aktiv ist, z. B. `7.5` für Turing), sonst über den Chip-Codenamen aus `lspci`/`pci.ids` (z. B. `GP100`, `TU102GL`, `GA102`) und produktspezifische Namen (u. a. Tesla T10, Tesla T4, Tesla P100, Tesla V100, A100, H100, L40). Unterstützt werden Pascal, Volta, Turing, Ampere, Ada Lovelace, Hopper und Blackwell – auch als Mischbestückung.
- **Mischbestückung:** Maßgeblich ist die älteste vorhandene Generation (z. B. RTX 4000 + P620 → Pascal begrenzt den Treiber auf Branch 580 und schließt Open-Kernel-Module aus). Ausnahme: Blackwell benötigt zwingend Open-Kernel-Module. Zusammen mit einer Karte vor Turing gibt es keinen gemeinsamen Treiber; die Treiberinstallation wird dann mit Begründung übersprungen und ein vorhandener Treiber nicht verändert.

| GPU-Generation | Compute Capability | Treiberauswahl | Aktuellstes kompatibles CUDA-Toolkit |
|---|---|---|---|
| Pascal (z. B. GTX 10xx, Quadro P620, Tesla P100), Volta (V100) | 6.0–6.2, 7.0/7.2 | höchstens Branch 580, proprietär (`nvidia-driver-580`), keine Open-Module | **CUDA 12.4** (Ubuntu-Paket `nvidia-cuda-toolkit`; Pascal/Volta werden nur bis CUDA 12.x unterstützt, das NVIDIA-Repo für Ubuntu 26.04 führt kein 12.x) |
| Turing (z. B. Quadro RTX 4000, Tesla T4/T10), Ampere (RTX 30xx, RTX A…, A100), Ada (RTX 40xx, L40), Hopper (H100/H200) | 7.5, 8.0–8.9, 9.0 | aktueller/empfohlener Branch (z. B. `nvidia-driver-620-open`) | **aktuellstes NVIDIA-Repo-Toolkit** (z. B. `cuda-toolkit-13-5` = CUDA 13.5) |
| Blackwell (RTX 50xx, B100/B200) | 10.x/12.x | aktueller/empfohlener Branch, nur Open-Kernel-Module (`-open`) | **aktuellstes NVIDIA-Repo-Toolkit** (z. B. CUDA 13.5; Blackwell erfordert CUDA ≥ 12.8) |

- **Kernelmodule & Secure Boot:** Bevorzugt werden vorgebaute, von Canonical signierte Kernelmodule installiert – das Metapaket `linux-modules-nvidia-<Branch>[-open]-<Kernel-Flavour>` (z. B. `linux-modules-nvidia-580-generic`) zusammen mit dem passenden ABI-Paket für den Kernel, der nach dem Neustart läuft (der neueste installierte; nach einem Kernel-Update im selben Lauf ist das nicht der laufende). Passt auch das ABI-Paket des noch laufenden Kernels zur Treiberversion, wird es zusätzlich installiert. Es wird gemeinsam mit `nvidia-driver-<Branch>` in einem apt-Aufruf installiert und stellt `nvidia-dkms-<Branch>` als virtuelles Paket bereit, sodass das echte DKMS-Paket gar nicht erst installiert wird (wie bei `ubuntu-drivers install`). Ist ein DKMS-Paket aus einer früheren Installation vorhanden, wird es entfernt, damit dessen Module in `updates/dkms` die signierten Module nicht verdecken. So lädt der Treiber auch bei aktivem UEFI-Secure Boot, ohne dass ein lokal erzeugter MOK im MokManager bestätigt werden muss. Gibt es für diesen Kernel keine vorgebauten Module, wird auf DKMS zurückgegriffen; bei aktivem Secure Boot weist das Skript dann auf das nötige MOK-Enrollment hin (sonst lehnt der Kernel das Modul mit `Key was rejected by service` ab).
- **CUDA-Auswahl:** Alle verfügbaren Toolkits (Ubuntu-Paket + `cuda-toolkit-<M>-<m>`-Pakete aus dem NVIDIA-Repo, das per `cuda-keyring` für die aktuelle Ubuntu-Version eingerichtet wird; Quellen einer früheren Ubuntu-Version werden in `*.disabled` umbenannt) werden absteigend nach Version geprüft. Gewählt wird die höchste Version, die alle erkannten GPUs unterstützt, deren Mindest-Treiber-Branch erreicht ist (CUDA 12.0 → 525, 12.4 → 550, 12.8 → 570, CUDA 13 → 580) und die zur aktiven UMD-Version des Treibers passt. Beispiele: Turing → 13.5, Pascal/Volta → 12.4, Turing + Pascal → 12.4, Blackwell + Pascal → kein gemeinsames Toolkit (Überspringen mit Begründung).
- **Bereitstellung:** Ein NVIDIA-Repo-Toolkit wird zusätzlich über `/etc/profile.d/cuda.sh` (PATH, `LD_LIBRARY_PATH`), `/etc/ld.so.conf.d/cuda.conf` und den Symlink `/usr/local/cuda` systemweit verfügbar gemacht; ein älteres Ubuntu-Toolkit (`nvidia-cuda-toolkit` 12.4) wird dabei entfernt. Läuft ein älteres Toolkit parallel, zeigt das Dashboard die höchste installierte Version.
- **CUDA-Repo nicht erreichbar:** Lässt sich die Paketliste des NVIDIA-Repos nicht laden, erscheint eine Warnung und nur das Ubuntu-Paket wird berücksichtigt.
- **CUDA-Prüfung:** Passt keine verfügbare Version zu allen GPUs/Treiber, wird die Installation mit Begründung übersprungen (z. B. `Kein CUDA-Toolkit ist mit allen GPUs (Pascal/Blackwell) und Treiber Branch 580 kompatibel …`).
- **`--dry-run`:** Zeigt Erkennung und Auswahl ohne Änderungen, z. B. `sudo ./sysinfo.sh --dry-run`. Für Tests lässt sich die Generation per Umgebungsvariable überschreiben: `SYSINFO_TEST_GPU_ARCH=pascal sudo ./sysinfo.sh --dry-run` oder `SYSINFO_TEST_GPU_ARCH="turing,pascal"`; Secure Boot lässt sich mit `SYSINFO_TEST_SECUREBOOT=1` bzw. `0` simulieren.

## Infokasten im Detail

Das Skript installiert:

- `/usr/local/bin/prelogin-dashboard.py` – Dashboard (Python 3, nur Standardbibliothek)
- `/etc/systemd/system/prelogin-dashboard.service` – systemd-Service
- `/etc/systemd/system/getty@tty1.service.d/prelogin.conf` – Drop-in für `getty@tty1` (u. a. `--issue-file=/dev/null`, `TTYVTDisallocate=no`, `TTYVHangup=no`)
- `/usr/local/bin/sysinfo-kernel-check` – täglicher Kernel-Check (Python 3)
- `/etc/systemd/system/sysinfo-kernel-check.service` und `/etc/systemd/system/sysinfo-kernel-check.timer` – Oneshot-Service und Timer (`OnCalendar=*-*-* 01:00:00`, `Persistent=true`)
- `/var/lib/sysinfo/kernel-check.json` – Ergebnis des letzten Kernel-Checks

Rücksicht auf bestehende Konfigurationen:

- **Desktop mit GDM:** Belegt der Display-Manager `tty1` (Konflikt mit `getty@tty1`), wird der Infokasten nicht aktiviert, da ein Start von `getty@tty1` die grafische Sitzung beenden würde. Eine Aktivierung durch eine frühere Version wird zurückgenommen.
- **Angemeldete Sitzung auf `tty1`:** `getty@tty1` wird dann nicht neu gestartet; der Infokasten erscheint nach dem Abmelden.
- **Eigener agetty-Aufruf** (z. B. Autologin per `systemctl edit getty@tty1` oder eigene Unit `getty@tty1.service`): bleibt erhalten, das Drop-in setzt dann kein eigenes `ExecStart`. Bei Autologin ist der Infokasten nicht zu sehen.

Erweiterungen anderer Installer (eigene Drop-ins, Wrapper-Skripte, angepasste Unit) bleiben bei einem Update unangetastet, siehe [Erweiterungen anderer Installer](#erweiterungen-anderer-installer).

Ablauf:

- Nach Abschluss des Bootvorgangs übernimmt das Dashboard `tty1`, zeichnet den Kasten und setzt die Anmeldeaufforderung auf die reservierte Zeile. Der echte `agetty`/`login`-Prozess bleibt aktiv und liest Benutzername/Passwort.
- Während der Benutzername- oder Passwortabfrage werden die dynamischen Werte jede Sekunde per Cursor-Save/Restore aktualisiert, ohne die Eingabe zu stören.
- Während einer angemeldeten Sitzung zeichnet das Dashboard nicht; nach dem Logout erscheint es erneut.
- Layout: Kasten (CPU, Kernel-Version z. B. `Kernel 7.0.0-56-generic`, Arbeitsspeicher-Module, GPU bzw. Grafikkarten mit `Treiber … · CUDA … · … GiB VRAM`, Auslastungen inkl. Leistungsaufnahme in Watt z. B. `CPU-Auslastung … 34,6 W` und `GPU-Auslastung … 9,8 W`, Temperaturen, SSD inkl. SMART-Status, Netzwerk, nach einer Leerzeile die Systemlaufzeit z. B. `Laufzeit 5 Tage · 7 Std. · 23 Min.`), darunter zentriert `sysinfo by Daniel-André Reinelt`, darunter eine Trennlinie und ganz unten die Anmeldeaufforderung.
- Statuszeile im Kasten: `Stand <Wochentag> <Datum> <Uhrzeit> <Zeitzone> · Aktualisierung alle 1 s`, z. B. `Stand Fr 25.12.2026 13:15:26 UTC · Aktualisierung alle 1 s` (Zeitzone des Systems, z. B. `UTC`, `CET`/`CEST`).
- **Leistungsaufnahme:** Die CPU-Paketleistung wird über Intel RAPL (`/sys/class/powercap/intel-rapl:*/energy_uj`, Differenz der Energiezähler pro Zeitintervall, je Package nur eine Schnittstelle, mehrere Dies werden addiert) ermittelt und bei Mehr-Sockel-Systemen je Sockel und gesamt angezeigt. Die GPU-Leistung kommt aus `nvidia-smi --query-gpu=power.draw`. Ist eine Quelle nicht verfügbar, steht dort `n/a`.
- **Kernel-Warnung:** Ist ein neuerer Kernel verfügbar oder bereits installiert als der laufende, erscheint neben der Kernel-Version ein oranges Warndreieck (`Kernel 7.0.0-56-generic ▲`), siehe [Täglicher Kernel-Check](#täglicher-kernel-check).

### Täglicher Kernel-Check

Ein systemd-Timer (`sysinfo-kernel-check.timer`, `OnCalendar=*-*-* 01:00:00`, `Persistent=true`) startet täglich um 01:00 Uhr (Systemzeitzone) den Oneshot-Service `sysinfo-kernel-check.service`. Das Skript `/usr/local/bin/sysinfo-kernel-check`:

- aktualisiert die APT-Paketlisten (`apt-get update -qq`),
- ermittelt die neueste Kernel-Version aus den Kandidaten der installierten Kernel-Metapakete (z. B. `linux-generic`, `linux-image-generic`, auch `…-hwe-…`-Metapakete) sowie aus den unter `/boot` installierten Kerneln (`vmlinuz-*`),
- vergleicht sie mit dem laufenden Kernel (`uname -r`) und speichert das Ergebnis in `/var/lib/sysinfo/kernel-check.json` (`newest`, `newer`, `checked_at`, …).

Ist laut Statusdatei ein neuerer Kernel vorhanden als der laufende (z. B. `7.0.0-57-generic` gegenüber `7.0.0-56-generic`), zeigt das Dashboard neben der Kernel-Version ein oranges Warndreieck an: `Kernel 7.0.0-56-generic ▲` (ANSI-Farbe 33, auf dem Framebuffer `#ffc706`). Nach einem Neustart in den neueren Kernel verschwindet das Dreieck automatisch, da das Dashboard die gespeicherte Version mit dem jeweils laufenden Kernel vergleicht. Beim Ausführen von `sysinfo.sh` wird der Check einmal sofort ausgeführt; für manuelle Läufe ohne Paketlisten-Update gibt es `/usr/local/bin/sysinfo-kernel-check --skip-update`.

### Erweiterungen anderer Installer

Weitere Installer können den Infokasten um eigene Hinweise ergänzen, ohne die Dateien von sysinfo zu verändern – zum Beispiel über ein systemd-Drop-in in `/etc/systemd/system/prelogin-dashboard.service.d/`, das `ExecStart` auf ein Wrapper-Skript umlenkt. Das Wrapper-Skript lädt `/usr/local/bin/prelogin-dashboard.py` und ergänzt die Darstellung rein additiv (so fügt SpeechAssist einen roten Warnkasten unterhalb des Infokastens hinzu).

Ein Update durch `sysinfo.sh` lässt solche Erweiterungen unangetastet:

- `/etc/systemd/system/prelogin-dashboard.service.d/` und Wrapper-Skripte werden weder verändert noch entfernt; vorhandene Drop-ins werden im Installationsprotokoll aufgeführt.
- Die Unit `/etc/systemd/system/prelogin-dashboard.service` wird nur angelegt, wenn sie fehlt. Entspricht eine bestehende Unit dem ausgelieferten Standard, bleibt sie unverändert; weicht sie ab (Anpassung eines anderen Installers), wird sie nicht überschrieben.
- Nach dem Neustart des Dienstes vermerkt das Protokoll, wenn ein anderer `ExecStart` (z. B. ein Wrapper) aktiv ist.
- Das Dashboard hält die Schnittstelle `build_content()` / `build_view()` stabil (Rückgabe `{"box": …, "full": …}` samt Cursor-Positionen für Trennlinie und Anmeldeaufforderung), damit Wrapper auch nach Updates funktionieren.

### Multi-GPU

Auf Systemen mit mehreren NVIDIA-Grafikkarten werden alle GPUs über `nvidia-smi` erfasst. Die Kopfzeile zeigt die Anzahl und das Modell sowie das gesamte VRAM; darunter erhält jede GPU einen eigenen Eintrag `GPU 0`, `GPU 1`, … mit Auslastung, VRAM, PCIe-Link und Temperatur. Die separate Zeile `GPU-Temperatur` entfällt in diesem Fall, da die Temperatur je GPU in der jeweiligen Zeile erscheint.

Der PCIe-Link wird je GPU als maximal mögliche Anbindung angezeigt (z. B. `PCIe 3.0 x16`, `PCIe 4.0 x8`), ermittelt aus `/sys/bus/pci/devices/<bus>/max_link_speed` bzw. `max_link_width`. Dabei wird nicht nur die GPU selbst, sondern der gesamte PCIe-Pfad bis zum Root-Port berücksichtigt: Maßgeblich ist der kleinste Wert aller beteiligten Geräte, sodass eine x16-fähige Karte in einem x4-Slot korrekt als `PCIe 3.0 x4` erscheint. Steht sysfs nicht zur Verfügung, wird auf `nvidia-smi` (`pcie.link.gen.max`/`pcie.link.width.max`) zurückgegriffen. Bei einer einzelnen GPU steht der Link in der Treiberzeile (`Treiber … · CUDA … · PCIe … · … GiB VRAM`).

**Gleiche Modelle:** Die Kopfzeile fasst identische Karten zusammen (z. B. `2x NVIDIA RTX A5000`), jede GPU erhält eine kompakte Zeile mit Auslastung, VRAM, PCIe-Link und Temperatur.

![Infokasten mit zwei gleichen NVIDIA-GPUs (Mock-Daten)](docs/screenshot-multi-gpu.png)

**Mischbestückung:** Bei unterschiedlichen Modellen (z. B. NVIDIA Quadro RTX 4000 und Quadro P620) zeigt die Kopfzeile `2 GPUs` und das gesamte VRAM; jede GPU erhält einen eigenen Block mit Modellname und darunter Auslastung, VRAM, PCIe-Link und Temperatur. So ist eindeutig, welche Werte zu welcher Karte gehören.

![Infokasten mit gemischten NVIDIA-GPUs: Quadro RTX 4000 und Quadro P620 (Mock-Daten)](docs/screenshot-multi-gpu-mixed.png)

Beide Beispiele wurden mit den Mock-Daten des Dashboards erzeugt (`prelogin-dashboard.py --mock --size=100x32` bzw. `--mock=mixed --size=100x34`).

### Mehr-Sockel-Systeme

Bei Systemen mit mehreren CPU-Sockeln (z. B. Dual-Socket Xeon) wird die Ausgabe nach Sockeln gruppiert:

- **Prozessor:** Kopfzeile `2x <CPU-Modell>` (bei unterschiedlichen CPUs `Sockel 0: … · Sockel 1: …`) und darunter `2 Sockel · <Kerne> Kerne / <Threads> Threads · <Codename>`.
- **CPU-Auslastung:** Der Gesamtwert wird mit `gesamt` gekennzeichnet, darunter erhält jeder Sockel eine eigene Zeile `Sockel 0`, `Sockel 1` mit Balken und Prozentwert (ermittelt aus `/proc/stat` je logischer CPU, gruppiert über `/sys/devices/system/cpu/cpu*/topology/physical_package_id`).
- **CPU-Temperatur:** Je Sockel eine Zeile `Sockel N: Paket … °C · max. Kern … °C` (aus den coretemp-hwmon-Geräten je Package). Auf Single-Socket-Systemen bleibt die bisherige Darstellung mit allen Kernwerten in einer Zeile erhalten.

Das Beispiel zeigt ein Dual-Socket-System mit 2× Intel Xeon Gold 6248, erzeugt mit den Mock-Daten des Dashboards (`prelogin-dashboard.py --mock=dual --size=100x36`):

![Infokasten auf einem Dual-Socket-System (Mock-Daten)](docs/screenshot-multi-socket.png)

### Worst-Case-Layout

Das Worst-Case-Beispiel zeigt die maximale gleichzeitige Auslastung des Kastens: zwei 32-Kern-CPUs (2× Intel Xeon Platinum 8358, 64 Kerne / 128 Threads, 512 GiB RAM) und vier NVIDIA RTX A5000 mit 96 GiB VRAM gesamt, dazu je Sockel eigene Auslastungs- und Temperaturzeilen sowie eine Zeile pro GPU. Erzeugt mit `prelogin-dashboard.py --mock=worst --size=100x40`:

![Infokasten im Worst-Case: zwei 32-Kern-CPUs und vier NVIDIA RTX A5000 (Mock-Daten)](docs/screenshot-worst-case.png)

### Unter Last: Benchmark auf 2× Tesla P100

Echte Aufnahmen des Infokastens auf `tty1` während eines LLM-Benchmarks (Qwen4-35B-A3B, UD-Q4_K_XL auf der q4e-Engine mit 2× NVIDIA Tesla P100 16 GB, Intel Xeon E5-2697 v4, 128 GiB RAM) – einmal mit auf 125 W begrenzter Leistungsaufnahme je Karte, einmal mit offenem Limit (250 W je Karte). Beide Karten laufen dabei durchgehend bei rund 100 % Auslastung:

![Infokasten auf tty1 unter Last: Qwen4-35B-A3B-Benchmark auf 2× Tesla P100, Leistungslimit 125 W je Karte](docs/screenshot-benchmark-125w.png)

*125 W je Karte: GPU 0/1 bei 100 %/97 % Auslastung, 127/121 W, 35/37 °C, CPU-Paket 42 °C.*

![Infokasten auf tty1 unter Last: Qwen4-35B-A3B-Benchmark auf 2× Tesla P100, offenes Leistungslimit 250 W je Karte](docs/screenshot-benchmark-250w.png)

*Offenes Limit (250 W je Karte): GPU 0/1 bei 100 %/100 % Auslastung, 209/195 W, 47/47 °C, CPU-Paket 44 °C.*

### Deaktivieren / Entfernen

```bash
sudo systemctl disable --now prelogin-dashboard.service sysinfo-kernel-check.timer
sudo rm -f /etc/systemd/system/prelogin-dashboard.service \
           /etc/systemd/system/getty@tty1.service.d/prelogin.conf \
           /usr/local/bin/prelogin-dashboard.py \
           /usr/local/bin/sysinfo-kernel-check \
           /etc/systemd/system/sysinfo-kernel-check.service \
           /etc/systemd/system/sysinfo-kernel-check.timer \
           /var/lib/sysinfo/kernel-check.json
sudo rmdir --ignore-fail-on-non-empty /var/lib/sysinfo /etc/systemd/system/getty@tty1.service.d
sudo systemctl daemon-reload
sudo systemctl restart getty@tty1.service
```

> Erweiterungen anderer Installer – z. B. `/etc/systemd/system/prelogin-dashboard.service.d/speechassist.conf` und `/usr/local/bin/speechassist-prelogin-dashboard.py` – gehören nicht zu sysinfo und werden hier nicht entfernt; bitte separat deinstallieren.

## Firmware-Hinweise

- `linux-firmware` wird über apt aktuell gehalten.
- Geräte-/UEFI-Firmware wird über `fwupdmgr` (LVFS) aktualisiert, sofern das Gerät LVFS unterstützt und ein ESP vorhanden ist.
- BIOS-Updates, die nicht über LVFS angeboten werden, müssen weiterhin über den Hersteller eingespielt werden.

## Logging

Alle Schritte werden nach `/var/log/sysinfo-install.log` geschrieben (mit Assistent ohne Fortschrittszeilen und Steuerzeichen). Das Skript ist idempotent und kann erneut ausgeführt werden.
