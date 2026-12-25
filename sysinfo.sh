#!/usr/bin/env bash
# sysinfo.sh - Automatisiert Systemaktualisierung, Treiber- und Firmwareinstallation
# sowie die Installation des Live-Infokastens vor dem Login auf Ubuntu-Systemen
# (Intel/NVIDIA).
#
# Nutzung: sudo ./sysinfo.sh [--reboot] [--skip-firmware]
set -Eeuo pipefail

readonly SCRIPT_NAME="$(basename "$0")"
readonly LOG_FILE="/var/log/sysinfo-install.log"
readonly DASHBOARD_BIN="/usr/local/bin/prelogin-dashboard.py"
readonly DASHBOARD_UNIT="/etc/systemd/system/prelogin-dashboard.service"
readonly GETTY_DROPIN_DIR="/etc/systemd/system/getty@tty1.service.d"
readonly GETTY_DROPIN="${GETTY_DROPIN_DIR}/prelogin.conf"

OPT_REBOOT=0
OPT_SKIP_FIRMWARE=0
REBOOT_RECOMMENDED=0
NVIDIA_PRESENT=0

usage() {
  cat <<EOF
$SCRIPT_NAME - System-Update, Treiber, Firmware und Pre-Login-Dashboard (Intel/NVIDIA)

Aufruf:
  sudo ./$SCRIPT_NAME [Optionen]

Optionen:
  --reboot         System nach erfolgreichem Abschluss automatisch neu starten
  --skip-firmware  Firmwareaktualisierung ueber fwupd/LVFS ueberspringen
  -h, --help       Diese Hilfe anzeigen

Das Skript fuehrt folgende Schritte aus:
  1. Systemaktualisierung (apt full-upgrade, Snap-Refresh)
  2. Treiberinstallation (ubuntu-drivers, NVIDIA/Intel, nvtop)
  3. Firmwareaktualisierung (linux-firmware, intel-microcode, fwupd/LVFS)
  4. Installation des Live-Infokastens auf tty1 vor dem Login

Logdatei: $LOG_FILE
EOF
}

for arg in "$@"; do
  case "$arg" in
    --reboot) OPT_REBOOT=1 ;;
    --skip-firmware) OPT_SKIP_FIRMWARE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unbekannte Option: $arg" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "Fehler: Dieses Skript muss als root ausgefuehrt werden (sudo ./$SCRIPT_NAME)." >&2
  exit 1
fi

if [[ ! -r /etc/os-release ]]; then
  echo "Fehler: /etc/os-release nicht gefunden - nur Ubuntu/Debian-Systeme werden unterstuetzt." >&2
  exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release
if [[ "${ID:-}" != "ubuntu" && "${ID_LIKE:-}" != *debian* && "${ID_LIKE:-}" != *ubuntu* ]]; then
  echo "Warnung: ${PRETTY_NAME:-Unbekanntes System} ist kein Ubuntu-System - Ablauf wird trotzdem versucht." >&2
fi

# Logging: Konsole + Logdatei
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

# Farben (nur bei Terminalausgabe)
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_CYAN=$'\033[96m'
  C_GREEN=$'\033[92m'; C_YELLOW=$'\033[93m'; C_RED=$'\033[91m'
else
  C_RESET=""; C_BOLD=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

STEP=0
step()  { STEP=$((STEP + 1)); printf '\n%s[%d/4] %s%s\n%s\n' "$C_BOLD$C_CYAN" "$STEP" "$*" "$C_RESET" "────────────────────────────────────────────────────────────"; }
info()  { printf '%s[INFO]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()   { printf '%s[FEHLER]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
on_error() {
  local rc=$?
  printf '\n%s[FEHLER]%s Abbruch in Zeile %s (Exit-Code %s). Siehe %s\n' \
    "$C_RED" "$C_RESET" "${BASH_LINENO[0]:-?}" "$rc" "$LOG_FILE" >&2
  exit "$rc"
}
trap on_error ERR

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o DPkg::Lock::Timeout=600)

apt_update()  { apt-get -o DPkg::Lock::Timeout=600 update; }
apt_install() { apt-get "${APT_OPTS[@]}" install "$@"; }
apt_upgrade() { apt-get "${APT_OPTS[@]}" full-upgrade; }

best_effort() {
  local desc="$1"; shift
  if "$@"; then
    return 0
  fi
  local rc=$?
  warn "${desc} fehlgeschlagen (Exit-Code ${rc}) - wird uebersprungen."
  return 0
}

detect_nvidia() {
  local vendor_file class_file vendor cls
  for vendor_file in /sys/bus/pci/devices/*/vendor; do
    [[ -r "$vendor_file" ]] || continue
    vendor="$(cat "$vendor_file" 2>/dev/null || true)"
    if [[ "$vendor" == "0x10de" ]]; then
      class_file="${vendor_file%vendor}class"
      cls="$(cat "$class_file" 2>/dev/null || true)"
      case "$cls" in
        0x03*) return 0 ;;
      esac
    fi
  done
  return 1
}

printf '%s========================================================================%s\n' "$C_CYAN" "$C_RESET"
printf '%s  sysinfo - Systemeinrichtung fuer Intel/NVIDIA unter Ubuntu%s\n' "$C_BOLD" "$C_RESET"
printf '%s========================================================================%s\n' "$C_CYAN" "$C_RESET"
info "System: ${PRETTY_NAME:-unbekannt}, Kernel $(uname -r), Architektur $(uname -m)"
info "Logdatei: ${LOG_FILE}"

if detect_nvidia; then
  NVIDIA_PRESENT=1
  GPU_DESC="NVIDIA GPU (PCI 10de)"
  if command -v lspci >/dev/null 2>&1; then
    GPU_LINE="$(lspci 2>/dev/null | grep -iE 'vga|3d' | grep -i nvidia | head -n1 || true)"
    if [[ -n "$GPU_LINE" ]]; then
      GPU_DESC="${GPU_LINE#*: }"
      GPU_DESC="${GPU_DESC#*: }"
    fi
  fi
  info "NVIDIA-Grafikkarte erkannt: ${GPU_DESC}"
else
  info "Keine NVIDIA-Grafikkarte erkannt - NVIDIA-spezifische Schritte werden uebersprungen."
fi
if grep -qi 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
  info "Intel-CPU erkannt: $(awk -F: '/^model name/{gsub(/^[ \t]+/,"",$2); print $2; exit}' /proc/cpuinfo)"
fi

# ---------------------------------------------------------------------------
# 1. Systemaktualisierung
# ---------------------------------------------------------------------------
step "Systemaktualisierung"
info "Paketlisten werden aktualisiert ..."
apt_update
info "Vollstaendiges System-Upgrade wird ausgefuehrt (full-upgrade) ..."
apt_upgrade
ok "Systempakete sind aktuell."
if command -v snap >/dev/null 2>&1; then
  info "Snap-Pakete werden aktualisiert (best effort) ..."
  best_effort "Snap-Refresh" timeout 300 snap refresh
fi
best_effort "Autoremove" apt-get -y -o DPkg::Lock::Timeout=600 autoremove
ok "Systemaktualisierung abgeschlossen."

# ---------------------------------------------------------------------------
# 2. Treiberinstallation
# ---------------------------------------------------------------------------
step "Treiberinstallation"
info "Basiswerkzeuge und Firmware-Pakete werden installiert ..."
PKGS=(linux-firmware fwupd nvtop pciutils dmidecode)
if apt-cache show ubuntu-drivers-common >/dev/null 2>&1; then
  PKGS+=(ubuntu-drivers-common)
fi
if grep -qi 'GenuineIntel' /proc/cpuinfo 2>/dev/null && apt-cache show intel-microcode >/dev/null 2>&1; then
  PKGS+=(intel-microcode)
fi
apt_install "${PKGS[@]}"
ok "Pakete installiert: ${PKGS[*]}"

if [[ $NVIDIA_PRESENT -eq 1 ]]; then
  if ! command -v ubuntu-drivers >/dev/null 2>&1; then
    die "ubuntu-drivers nicht gefunden - Treiberinstallation nicht moeglich."
  fi
  info "Empfohlene Treiber werden ermittelt (ubuntu-drivers devices) ..."
  ubuntu-drivers devices || true
  info "Empfohlene Treiber werden installiert (ubuntu-drivers install) ..."
  if ! ubuntu-drivers install; then
    warn "ubuntu-drivers install ist fehlgeschlagen - versuche empfohlenen Treiber manuell zu installieren."
    DRV="$(ubuntu-drivers devices 2>/dev/null | awk '/recommended/ {print $3; exit}')"
    [[ -n "${DRV:-}" ]] || die "Kein empfohlener NVIDIA-Treiber gefunden."
    apt_install "$DRV"
  fi
  ok "NVIDIA-Treiberinstallation abgeschlossen."

  # Passendes CUDA-Toolkit ermitteln und installieren
  DRIVER_CUDA_MAX=""
  if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
    DRIVER_CUDA_MAX="$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA UMD Version:[[:space:]]*\([0-9.]*\).*/\1/p' | head -n1 || true)"
  fi
  CUDA_CAND="$(LC_ALL=C apt-cache policy nvidia-cuda-toolkit 2>/dev/null | awk '/Candidate:/ {print $2; exit}' || true)"
  if [[ -n "${CUDA_CAND:-}" && "$CUDA_CAND" != "(none)" ]]; then
    CUDA_VER="$(printf '%s' "$CUDA_CAND" | grep -oE '^[0-9]+\.[0-9]+' || true)"
    if [[ -n "$DRIVER_CUDA_MAX" && -n "$CUDA_VER" ]]; then
      info "Zum System passendes CUDA-Toolkit: ${CUDA_VER} (Ubuntu-Paket ${CUDA_CAND}; Treiber unterstuetzt bis CUDA ${DRIVER_CUDA_MAX})."
    else
      info "Zum System passendes CUDA-Toolkit: ${CUDA_VER:-$CUDA_CAND} (Ubuntu-Paket nvidia-cuda-toolkit)."
    fi
    info "CUDA-Toolkit wird installiert (nvidia-cuda-toolkit) ..."
    apt_install nvidia-cuda-toolkit
    CUDA_INSTALLED="$( (nvcc --version 2>/dev/null || /usr/local/cuda/bin/nvcc --version 2>/dev/null) | sed -n 's/.*release \([0-9.]*\).*/\1/p' | head -n1 || true)"
    ok "CUDA-Toolkit installiert: ${CUDA_INSTALLED:-${CUDA_VER:-unbekannt}}"
  else
    warn "Kein passendes CUDA-Toolkit (nvidia-cuda-toolkit) in den Paketquellen gefunden - CUDA-Installation uebersprungen."
  fi

  if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
    ok "NVIDIA-Treiber ist aktiv: $(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader | head -n1)"
  else
    warn "NVIDIA-Treiber ist nach der Installation noch nicht geladen - Neustart erforderlich."
    REBOOT_RECOMMENDED=1
  fi
else
  info "Intel-Grafik nutzt den Kernel-Treiber i915 (Firmware in linux-firmware) - keine proprietaere Installation notwendig."
fi
info "GPU-Monitor: $(nvtop --version 2>/dev/null | head -n1 || echo 'nvtop installiert')"
ok "Treiberinstallation abgeschlossen."

# ---------------------------------------------------------------------------
# 3. Firmwareaktualisierung
# ---------------------------------------------------------------------------
step "Firmwareaktualisierung"
info "Firmware-Paketstand: linux-firmware $(dpkg-query -W -f='${Version}' linux-firmware 2>/dev/null || echo unbekannt)"
if [[ $OPT_SKIP_FIRMWARE -eq 1 ]]; then
  info "Firmwareaktualisierung ueber fwupd/LVFS wurde per --skip-firmware uebersprungen."
else
  if command -v fwupdmgr >/dev/null 2>&1; then
    info "LVFS-Metadaten werden aktualisiert (fwupdmgr refresh) ..."
    if ! timeout 180 fwupdmgr refresh --force --assume-yes; then
      warn "fwupdmgr refresh nicht erfolgreich (z. B. kein LVFS-Zugriff) - vorhandene Metadaten werden verwendet."
    fi
    info "Verfuegbare Geraete-Firmware-Updates werden ermittelt ..."
    timeout 180 fwupdmgr get-updates --assume-yes || true
    info "Geraete-Firmware-Updates werden installiert (fwupdmgr update) ..."
    if timeout 900 fwupdmgr update --assume-yes --no-reboot-check; then
      ok "Firmwareaktualisierung ueber fwupd abgeschlossen."
    else
      warn "fwupdmgr update nicht erfolgreich oder keine aktualisierbaren Geraete vorhanden - wird uebersprungen."
    fi
    if timeout 60 fwupdmgr check-reboot-needed >/dev/null 2>&1; then
      REBOOT_RECOMMENDED=1
    fi
  else
    warn "fwupdmgr nicht gefunden - Geraete-Firmwareaktualisierung uebersprungen."
  fi
fi
ok "Firmwareaktualisierung abgeschlossen."

# ---------------------------------------------------------------------------
# 4. Infokasten vor dem Login
# ---------------------------------------------------------------------------
step "Infokasten vor dem Login installieren"
install -d -m 0755 "$(dirname "$DASHBOARD_BIN")"
info "Dashboard-Skript wird installiert: ${DASHBOARD_BIN}"
cat > "$DASHBOARD_BIN" <<'PRELOGIN_DASHBOARD_EOF'
#!/usr/bin/env python3
"""Live pre-login system dashboard on tty1, shown above the standard getty login prompt.

Runs as a systemd service. Once the boot transaction has finished, it takes
over the virtual console and draws a self-refreshing status card directly to
/dev/tty1. The actual login prompt and authentication are handled by the
standard Ubuntu agetty + /bin/login stack:

* after boot settles, the screen is cleared, the dashboard is painted and the
  login prompt is recreated on the reserved row (agetty keeps reading input),
* while agetty waits for the username (or login waits for the password), the
  dashboard refreshes its box every second using save/restore cursor so typing
  is never disturbed,
* while a logged-in session is active on tty1 the dashboard stays completely
  out of the way and repaints itself after logout.
"""

import datetime
import glob
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time

REFRESH = 1.0
LABEL_W = 16
CREDIT = "sysinfo by Daniel-André Reinelt"
TTY_PATH = "/dev/tty1"
DEFAULT_SIZE = (24, 80)

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")

C_RESET = "\x1b[0m"
C_BORDER = "\x1b[96m"
C_TITLE = "\x1b[1;96m"
C_LABEL = "\x1b[1;97m"
C_VALUE = ""
C_DIM = "\x1b[90m"
C_GOOD = "\x1b[92m"
C_WARN = "\x1b[93m"
C_BAD = "\x1b[91m"
C_BLUE = "\x1b[94m"

CODENAMES = {
    25: "Westmere", 26: "Nehalem", 30: "Nehalem", 37: "Westmere", 44: "Westmere",
    45: "Sandy Bridge", 46: "Nehalem", 47: "Westmere", 58: "Ivy Bridge",
    60: "Haswell", 62: "Ivy Bridge", 63: "Haswell-E", 69: "Haswell",
    70: "Haswell", 71: "Broadwell", 79: "Broadwell-E", 85: "Skylake-SP",
    94: "Skylake-S", 106: "Ice Lake", 140: "Tiger Lake", 141: "Tiger Lake",
    142: "Kaby Lake-R", 158: "Kaby Lake-S", 165: "Comet Lake",
    166: "Comet Lake", 186: "Raptor Lake", 183: "Raptor Lake",
    154: "Alder Lake", 151: "Alder Lake", 191: "Raptor Lake",
}


# --------------------------------------------------------------------------
# small formatting helpers
# --------------------------------------------------------------------------

def de(value, digits=1):
    return f"{value:.{digits}f}".replace(".", ",")


def vlen(s):
    return len(ANSI_RE.sub("", s))


def pad_ansi(s, width):
    n = width - vlen(s)
    return s + " " * n if n > 0 else s


def plain_tokens(text, color=C_VALUE):
    return [(w, color) for w in text.split(" ") if w]


def wrap_tokens(tokens, width):
    lines = []
    cur = []
    cur_len = 0
    for word, color in tokens:
        wl = vlen(word)
        if not cur:
            cur = [(word, color)]
            cur_len = wl
        elif cur_len + 1 + wl <= width:
            cur.append((word, color))
            cur_len += 1 + wl
        else:
            lines.append(cur)
            cur = [(word, color)]
            cur_len = wl
    if cur:
        lines.append(cur)
    return lines or [[]]


def add_row(out, label, tokens, text_width):
    if isinstance(tokens, str):
        tokens = plain_tokens(tokens)
    val_width = max(10, text_width - LABEL_W)
    lines = wrap_tokens(tokens, val_width)
    for i, ln in enumerate(lines):
        if i == 0 and label:
            prefix = pad_ansi(C_LABEL + label + C_RESET, LABEL_W)
        else:
            prefix = " " * LABEL_W
        body = " ".join(c + w + C_RESET for w, c in ln)
        out.append(prefix + body)


def level_color(pct):
    if pct >= 85.0:
        return C_BAD
    if pct >= 60.0:
        return C_WARN
    return C_GOOD


def temp_color(temp):
    if temp >= 85.0:
        return C_BAD
    if temp >= 70.0:
        return C_WARN
    return C_GOOD


def make_bar(pct, bar_width):
    pct = 0.0 if pct is None else max(0.0, min(100.0, pct))
    filled = int(round(bar_width * pct / 100.0))
    color = level_color(pct)
    return (C_DIM + "[" + C_RESET + color + "█" * filled + C_RESET +
            C_DIM + "░" * (bar_width - filled) + "]" + C_RESET)


def add_bar_row(out, label, pct, value_text, text_width, bar_width):
    bar = make_bar(pct, bar_width)
    out.append(pad_ansi(C_LABEL + label + C_RESET, LABEL_W) + bar + " " +
               C_VALUE + value_text + C_RESET)


# --------------------------------------------------------------------------
# data collection
# --------------------------------------------------------------------------

def read_cpu_stat():
    """Return aggregate (total, idle) and per-CPU {cpu_id: (total, idle)} times."""
    agg = None
    per_cpu = {}
    with open("/proc/stat", "r", encoding="ascii") as f:
        for line in f:
            if not line.startswith("cpu"):
                break
            parts = line.split()
            if len(parts) < 5:
                continue
            try:
                vals = [int(x) for x in parts[1:]]
            except ValueError:
                continue
            idle = vals[3] + (vals[4] if len(vals) > 4 else 0)
            if parts[0] == "cpu":
                agg = (sum(vals), idle)
            else:
                try:
                    per_cpu[int(parts[0][3:])] = (sum(vals), idle)
                except ValueError:
                    continue
    return (agg if agg else (0, 0)), per_cpu


def read_cpu_packages():
    """Map CPU socket (physical package id) -> list of logical CPU numbers."""
    packages = {}
    base = "/sys/devices/system/cpu"
    try:
        entries = os.listdir(base)
    except OSError:
        return {}
    for name in entries:
        m = re.match(r"cpu(\d+)$", name)
        if not m:
            continue
        cpu_id = int(m.group(1))
        try:
            with open(f"{base}/cpu{cpu_id}/topology/physical_package_id",
                      "r", encoding="ascii") as f:
                pkg = int(f.read().strip())
        except (OSError, ValueError):
            continue
        if pkg < 0:
            continue
        packages.setdefault(pkg, []).append(cpu_id)
    return packages


def cpu_static_info():
    with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as f:
        text = f.read()
    model_m = re.search(r"^model name\s*:\s*(.+)$", text, re.M)
    model = model_m.group(1).strip() if model_m else "Unbekannt"
    fam_m = re.search(r"^cpu family\s*:\s*(\d+)", text, re.M)
    mod_m = re.search(r"^model\s*:\s*(\d+)", text, re.M)
    threads = len(re.findall(r"^processor\s*:", text, re.M)) or (os.cpu_count() or 1)
    sockets = {}
    for block in text.split("\n\n"):
        if "processor" not in block:
            continue
        mp = re.search(r"physical id\s*:\s*(\d+)", block)
        mc = re.search(r"core id\s*:\s*(\d+)", block)
        mname = re.search(r"^model name\s*:\s*(.+)$", block, re.M)
        pkg = mp.group(1) if mp else "0"
        ent = sockets.setdefault(pkg, {"cores": set(), "threads": 0, "model": model})
        ent["threads"] += 1
        if mname:
            ent["model"] = mname.group(1).strip()
        if mc:
            ent["cores"].add(mc.group(1))
    if not sockets:
        sockets["0"] = {"cores": set(), "threads": threads, "model": model}
    socket_list = []
    for pkg in sorted(sockets, key=lambda x: int(x) if x.isdigit() else 0):
        ent = sockets[pkg]
        socket_list.append({
            "id": int(pkg) if pkg.isdigit() else pkg,
            "model": ent["model"],
            "cores": len(ent["cores"]) if ent["cores"] else ent["threads"],
            "threads": ent["threads"],
        })
    cores = sum(s["cores"] for s in socket_list)
    codename = None
    if mod_m and fam_m:
        fam, mid = int(fam_m.group(1)), int(mod_m.group(1))
        if fam == 6:
            codename = CODENAMES.get(mid)
        if codename is None:
            codename = f"Familie {fam}, Modell {mid}"
    if not codename:
        codename = os.uname().machine
    return {
        "model": model,
        "cores": cores,
        "threads": threads,
        "codename": codename,
        "sockets": socket_list,
    }


def read_mem():
    vals = {}
    with open("/proc/meminfo", "r", encoding="ascii") as f:
        for _ in range(8):
            line = f.readline()
            if not line:
                break
            k, v = line.split(":", 1)
            vals[k] = int(v.split()[0])
    total = vals.get("MemTotal", 0) / 1024.0 / 1024.0
    avail = vals.get("MemAvailable", vals.get("MemFree", 0)) / 1024.0 / 1024.0
    used = max(0.0, total - avail)
    pct = (used / total * 100.0) if total else 0.0
    return {"ram_total": total, "ram_used": used, "ram_pct": pct}


PCIE_GEN_BY_RATE = {
    "2.5": 1, "5.0": 2, "8.0": 3, "16.0": 4, "32.0": 5, "64.0": 6,
}


def pcie_link_text(gen, width):
    try:
        gen = int(str(gen).strip())
        width = int(str(width).strip())
    except (TypeError, ValueError):
        return None
    if gen <= 0 or width <= 0:
        return None
    return f"PCIe {gen}.0 x{width}"


def read_pcie_link_from_sysfs(bus_id):
    """Maximum PCIe link from sysfs, used when nvidia-smi does not report it."""
    if not bus_id:
        return None
    dev_name = bus_id.strip()
    if re.match(r"^[0-9A-Fa-f]{8}:", dev_name):
        dev_name = dev_name[4:]
    path = f"/sys/bus/pci/devices/{dev_name}"
    try:
        with open(f"{path}/max_link_speed", "r", encoding="ascii") as f:
            speed = f.read().strip()
        with open(f"{path}/max_link_width", "r", encoding="ascii") as f:
            width = int(f.read().strip())
    except (OSError, ValueError):
        return None
    match = re.match(r"([0-9.]+)\s*GT/s", speed)
    gen = PCIE_GEN_BY_RATE.get(match.group(1)) if match else None
    if gen and width > 0:
        return f"PCIe {gen}.0 x{width}"
    return None


def read_gpus():
    """Query all NVIDIA GPUs (one entry per line of nvidia-smi output)."""
    env = dict(os.environ)
    env["LC_ALL"] = "C"

    def query(fields):
        try:
            res = subprocess.run(
                ["nvidia-smi", f"--query-gpu={fields}", "--format=csv,noheader,nounits"],
                capture_output=True, text=True, timeout=3, env=env)
        except Exception:
            return []
        if res.returncode != 0:
            return []
        return [ln.strip() for ln in res.stdout.splitlines() if ln.strip()]

    base = "name,utilization.gpu,memory.used,memory.total,temperature.gpu,driver_version"
    lines = query(base + ",pci.bus_id,pcie.link.gen.max,pcie.link.width.max")
    if not lines or any(len(ln.split(",")) < 9 for ln in lines):
        lines = query(base)

    def num(s):
        try:
            return float(s)
        except ValueError:
            return None

    gpus = []
    for line in lines:
        parts = [p.strip() for p in line.split(",")]
        if len(parts) < 6:
            continue
        name = parts[0]
        if not name.upper().startswith("NVIDIA"):
            name = "NVIDIA " + name
        pcie = None
        bus_id = ""
        if len(parts) >= 9:
            bus_id = parts[6]
            pcie = pcie_link_text(parts[7], parts[8])
        if not pcie:
            pcie = read_pcie_link_from_sysfs(bus_id)
        gpus.append({
            "name": name,
            "util": num(parts[1]),
            "mem_used": num(parts[2]),
            "mem_total": num(parts[3]),
            "temp": num(parts[4]),
            "driver": parts[5],
            "pcie": pcie,
        })
    return gpus


def is_physical_interface(iface):
    """A physical NIC is backed by a hardware device (no bridges, bonds, veth, tun, ...)."""
    if not iface or iface == "lo":
        return False
    return os.path.exists(f"/sys/class/net/{iface}/device")


def default_network_interface():
    """Physical NIC carrying the default route (fallback: first physical NIC that is up)."""
    try:
        with open("/proc/net/route", "r", encoding="ascii") as f:
            lines = f.read().splitlines()[1:]
    except OSError:
        lines = []
    for line in lines:
        parts = line.split()
        if len(parts) < 8:
            continue
        iface, dest, flags = parts[0], parts[1], parts[3]
        try:
            up = int(flags, 16) & 0x1
        except ValueError:
            continue
        if dest == "00000000" and up and is_physical_interface(iface):
            return iface
    try:
        candidates = sorted(os.listdir("/sys/class/net"))
    except OSError:
        return None
    fallback = None
    for iface in candidates:
        if not is_physical_interface(iface):
            continue
        try:
            with open(f"/sys/class/net/{iface}/operstate", "r", encoding="ascii") as f:
                if f.read().strip() == "up":
                    return iface
        except OSError:
            pass
        if fallback is None:
            fallback = iface
    return fallback


def read_link_speed(iface):
    """Link speed of the interface in Mbit/s from sysfs, or None if unknown/down."""
    try:
        with open(f"/sys/class/net/{iface}/speed", "r", encoding="ascii") as f:
            val = int(f.read().strip())
        if val > 0:
            return val
    except (OSError, ValueError):
        pass
    return None


def fmt_link_speed(mbps):
    if mbps is None:
        return "n/a"
    if mbps >= 1000:
        gbps = de(mbps / 1000.0, 1)
        if gbps.endswith(",0"):
            gbps = gbps[:-2]
        return f"{gbps} Gbit/s"
    return f"{mbps:.0f} Mbit/s"


def read_net_counters(iface):
    try:
        with open(f"/sys/class/net/{iface}/statistics/rx_bytes", "r", encoding="ascii") as f:
            rx = int(f.read().strip())
        with open(f"/sys/class/net/{iface}/statistics/tx_bytes", "r", encoding="ascii") as f:
            tx = int(f.read().strip())
        return rx, tx
    except (OSError, ValueError):
        return None


def fmt_rate(bytes_per_sec):
    if bytes_per_sec >= 1024.0 * 1024.0:
        return f"{de(bytes_per_sec / (1024.0 * 1024.0))} MiB/s"
    if bytes_per_sec >= 1024.0:
        return f"{de(bytes_per_sec / 1024.0)} KiB/s"
    return f"{bytes_per_sec:.0f} B/s"


def net_traffic_color(bytes_per_sec, capacity_bps):
    """Blue when idle (0 B/s), otherwise green/yellow/red relative to the link speed."""
    if round(bytes_per_sec) <= 0:
        return C_BLUE
    if capacity_bps:
        return level_color(min(100.0, bytes_per_sec / capacity_bps * 100.0))
    return C_VALUE


def read_hwmon_temp_entries(hw):
    entries = {}
    for label_path in glob.glob(os.path.join(hw, "temp*_label")):
        m = re.search(r"temp(\d+)_label$", label_path)
        if not m:
            continue
        idx = m.group(1)
        try:
            with open(label_path, "r", encoding="ascii") as f:
                label = f.read().strip()
            with open(os.path.join(hw, f"temp{idx}_input"), "r", encoding="ascii") as f:
                val = int(f.read().strip()) / 1000.0
        except (OSError, ValueError):
            continue
        entries[label] = val
    return entries


def read_cpu_temps():
    """Temperature groups per CPU socket.

    Returns a list of {"pkg": (label, value) or None, "cores": [(label, value), ...]}.
    Multi-socket systems expose one coretemp hwmon device per physical package.
    """
    groups = []
    for hw in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        try:
            with open(os.path.join(hw, "name"), "r", encoding="ascii") as f:
                if f.read().strip() != "coretemp":
                    continue
        except OSError:
            continue
        entries = read_hwmon_temp_entries(hw)
        if not entries:
            continue

        def sort_key(name):
            low = name.lower()
            cm = re.search(r"(\d+)", name)
            num = int(cm.group(1)) if cm else 99
            if "package" in low:
                return (0, num)
            if "core" in low:
                return (1, num)
            return (2, num)

        pkg = None
        cores = []
        for name in sorted(entries, key=sort_key):
            val = entries[name]
            low = name.lower()
            if "package" in low or "physical id" in low:
                if pkg is None:
                    pkg = (name, val)
                continue
            cores.append((name, val))
        groups.append({"pkg": pkg, "cores": cores})

    if not groups:
        for tz in sorted(glob.glob("/sys/class/thermal/thermal_zone*")):
            try:
                with open(os.path.join(tz, "type"), "r", encoding="ascii") as f:
                    ztype = f.read().strip()
                with open(os.path.join(tz, "temp"), "r", encoding="ascii") as f:
                    val = int(f.read().strip()) / 1000.0
            except (OSError, ValueError):
                continue
            if ztype in ("x86_pkg_temp", "acpitz"):
                groups.append({"pkg": (ztype, val), "cores": []})

    def pkg_sort_key(grp):
        pkg = grp.get("pkg")
        if pkg:
            m = re.search(r"(\d+)", pkg[0])
            if m:
                return int(m.group(1))
        return 999

    groups.sort(key=pkg_sort_key)
    return groups


def read_disk(path="/"):
    st = os.statvfs(path)
    total = st.f_blocks * st.f_frsize
    free = st.f_bavail * st.f_frsize
    return {"total": total, "free": free}


def detect_cuda_toolkit():
    """Return the installed CUDA toolkit version (e.g. "12.4") or None."""
    candidates = []
    nvcc = shutil.which("nvcc")
    if nvcc:
        candidates.append(nvcc)
    candidates.append("/usr/local/cuda/bin/nvcc")
    for path in candidates:
        try:
            res = subprocess.run([path, "--version"], capture_output=True, text=True, timeout=3)
        except Exception:
            continue
        match = re.search(r"release\s+(\d+\.\d+)", (res.stdout or "") + " " + (res.stderr or ""))
        if match:
            return match.group(1)
    try:
        res = subprocess.run(
            ["dpkg-query", "-W", "-f=${Version}", "nvidia-cuda-toolkit"],
            capture_output=True, text=True, timeout=3)
        match = re.match(r"(\d+\.\d+)", (res.stdout or "").strip())
        if res.returncode == 0 and match:
            return match.group(1)
    except Exception:
        pass
    for version_file in ("/usr/local/cuda/version.json", "/usr/local/cuda/version.txt"):
        try:
            with open(version_file, "r", encoding="utf-8", errors="replace") as f:
                text = f.read()
            match = re.search(r'"version"\s*:\s*"(\d+\.\d+)|CUDA Version\s+(\d+\.\d+)', text)
            if match:
                return match.group(1) or match.group(2)
        except OSError:
            continue
    return None


def read_ram_modules():
    """Read installed memory modules (count, size, speed, type) via dmidecode."""
    dmidecode = None
    for cand in ("/usr/sbin/dmidecode", "/sbin/dmidecode", shutil.which("dmidecode")):
        if cand and os.path.exists(cand):
            dmidecode = cand
            break
    if not dmidecode:
        return None
    try:
        res = subprocess.run([dmidecode, "-t", "memory"], capture_output=True, text=True, timeout=4)
    except Exception:
        return None
    if res.returncode != 0:
        return None

    devices = []
    current = None
    for raw in res.stdout.splitlines():
        line = raw.strip()
        if line.startswith("Memory Device"):
            if current is not None:
                devices.append(current)
            current = {}
            continue
        if current is None or not line or ":" not in line:
            continue
        key, val = line.split(":", 1)
        current[key.strip()] = val.strip()
    if current is not None:
        devices.append(current)

    modules = []
    for dev in devices:
        size_m = re.match(r"(\d+)\s*(MB|GB|TB)\b", dev.get("Size", ""))
        if not size_m:
            continue
        size_val = int(size_m.group(1))
        unit = size_m.group(2)
        if unit == "MB":
            size_mb = size_val
        elif unit == "GB":
            size_mb = size_val * 1024
        else:
            size_mb = size_val * 1024 * 1024
        if size_mb <= 0:
            continue
        speed = 0
        for key in ("Configured Memory Speed", "Speed"):
            sm = re.match(r"(\d+)\s*(MT/s|MHz)?", dev.get(key, ""))
            if sm and int(sm.group(1)) > 0:
                speed = int(sm.group(1))
                break
        mem_type = dev.get("Type", "")
        if mem_type == "Unknown":
            mem_type = ""
        modules.append({"size_mb": size_mb, "speed": speed, "type": mem_type})

    if not modules:
        return None
    return {
        "count": len(modules),
        "total_mb": sum(m["size_mb"] for m in modules),
        "speeds": sorted({m["speed"] for m in modules if m["speed"] > 0}),
        "types": sorted({m["type"] for m in modules if m["type"]}),
    }


def ram_info_tokens(st):
    info = st.get("ram_modules")
    if not info:
        total_gib = st.get("mem_total_gib") or 0.0
        return plain_tokens(f"{de(total_gib)} GiB", C_VALUE)
    total_gb = info["total_mb"] / 1024.0
    if abs(total_gb - round(total_gb)) < 0.01:
        cap = f"{int(round(total_gb))} GiB"
    else:
        cap = f"{de(total_gb)} GiB"
    count = info["count"]
    word = "Modul" if count == 1 else "Module"
    kinds = info.get("types") or []
    kind_txt = f" ({kinds[0]})" if len(kinds) == 1 else ""
    tokens = [(cap, C_VALUE), ("·", C_DIM), (f"{count} {word}{kind_txt}", C_VALUE)]
    if info["speeds"]:
        speed_txt = "/".join(str(s) for s in info["speeds"])
        tokens += [("·", C_DIM), (f"{speed_txt} MT/s", C_VALUE)]
    return tokens


class Collector:
    def __init__(self):
        self.prev_cpu, self.prev_per_cpu = read_cpu_stat()
        self.cpu_packages = read_cpu_packages()
        self.static = cpu_static_info()
        self.static["hostname"] = socket.gethostname()
        self.static["prompt"] = f"{self.static['hostname']} login: "
        self.static["cuda"] = detect_cuda_toolkit()
        self.static["ram_modules"] = read_ram_modules()
        self.static["mem_total_gib"] = read_mem()["ram_total"]
        self.net_iface = default_network_interface()
        self.prev_net = None
        self.prev_net_time = None

    def read_network(self):
        if not self.net_iface:
            return None
        counters = read_net_counters(self.net_iface)
        if not counters:
            return None
        now = time.monotonic()
        rx, tx = counters
        rx_rate = 0.0
        tx_rate = 0.0
        if self.prev_net is not None and self.prev_net_time is not None:
            elapsed = now - self.prev_net_time
            if elapsed > 0:
                rx_rate = max(0.0, (rx - self.prev_net[0]) / elapsed)
                tx_rate = max(0.0, (tx - self.prev_net[1]) / elapsed)
        self.prev_net = counters
        self.prev_net_time = now
        return {
            "iface": self.net_iface,
            "speed_mbps": read_link_speed(self.net_iface),
            "rx_rate": rx_rate,
            "tx_rate": tx_rate,
        }

    def sample(self):
        (total, idle), per_cpu = read_cpu_stat()
        dt = total - self.prev_cpu[0]
        di = idle - self.prev_cpu[1]
        self.prev_cpu = (total, idle)
        if dt > 0:
            cpu_pct = max(0.0, min(100.0, (dt - di) / dt * 100.0))
        else:
            cpu_pct = 0.0

        cpu_sockets = []
        if len(self.cpu_packages) > 1:
            for pkg in sorted(self.cpu_packages):
                cur_t = cur_i = prev_t = prev_i = 0
                for cpu_id in self.cpu_packages[pkg]:
                    if cpu_id in per_cpu:
                        cur_t += per_cpu[cpu_id][0]
                        cur_i += per_cpu[cpu_id][1]
                    if cpu_id in self.prev_per_cpu:
                        prev_t += self.prev_per_cpu[cpu_id][0]
                        prev_i += self.prev_per_cpu[cpu_id][1]
                sdt = cur_t - prev_t
                sdi = cur_i - prev_i
                if sdt > 0:
                    pct = max(0.0, min(100.0, (sdt - sdi) / sdt * 100.0))
                else:
                    pct = 0.0
                cpu_sockets.append({"id": pkg, "pct": pct})
        self.prev_per_cpu = per_cpu

        now = datetime.datetime.now()
        weekday = ("Mo", "Di", "Mi", "Do", "Fr", "Sa", "So")[now.weekday()]
        tz = now.astimezone().tzname() or ""
        if not tz:
            try:
                with open("/etc/timezone", "r", encoding="utf-8") as f:
                    tz = f.read().strip()
            except OSError:
                tz = "UTC"
        stamp = f"{weekday} {now.strftime('%d.%m.%Y %H:%M:%S')}"
        if tz:
            stamp += f" {tz}"
        m = {"cpu_pct": cpu_pct, "time": stamp, "cpu_sockets": cpu_sockets}
        m.update(read_mem())
        m["gpus"] = read_gpus()
        m["cpu_temps"] = read_cpu_temps()
        m["disk"] = read_disk("/")
        m["net"] = self.read_network()
        return m


# --------------------------------------------------------------------------
# rendering
# --------------------------------------------------------------------------

def gpu_multi_tokens(gpu, text_width):
    """Compact per-GPU line for multi-GPU systems: utilization, VRAM, PCIe link, temperature."""
    val_width = max(10, text_width - LABEL_W)
    util = gpu.get("util")
    mem_used = gpu.get("mem_used")
    mem_total = gpu.get("mem_total")
    temp = gpu.get("temp")
    pcie_txt = gpu.get("pcie")

    util_txt = f"{de(util)} %" if util is not None else "n/a"
    if mem_used is not None and mem_total:
        vram_txt = f"{de(mem_used / 1024.0, 1)} / {de(mem_total / 1024.0, 1)} GiB"
        vram_pct = mem_used / mem_total * 100.0
    else:
        vram_txt = "n/a"
        vram_pct = None
    temp_txt = f"{temp:.0f} °C" if temp is not None else "n/a"

    fixed = 13 + len(util_txt) + len(vram_txt) + len(temp_txt)
    if pcie_txt:
        fixed += len(pcie_txt) + 3
    # each bar is rendered as "[" + cells + "]", so four extra columns are needed
    bars_avail = max(8, val_width - fixed - 4)
    bar_u = min(22, max(4, bars_avail - 6))
    bar_v = min(8, max(3, bars_avail - bar_u))
    if bar_u + bar_v > bars_avail:
        bar_v = max(3, bars_avail - bar_u)
    if bar_u + bar_v > bars_avail:
        bar_u = max(4, bars_avail - bar_v)

    tokens = [
        (make_bar(util, bar_u), ""),
        (util_txt, C_VALUE),
        ("·", C_DIM),
        ("VRAM", C_VALUE),
        (make_bar(vram_pct, bar_v), ""),
        (vram_txt, C_VALUE),
        ("·", C_DIM),
    ]
    if pcie_txt:
        tokens += [(pcie_txt, C_VALUE), ("·", C_DIM)]
    tokens.append((temp_txt, temp_color(temp) if temp is not None else C_DIM))
    return tokens


def cpu_temp_group_tokens(grp):
    tokens = []
    pkg = grp.get("pkg")
    if pkg:
        name, val = pkg
        if "package" in name.lower():
            tokens += [("Paket", C_VALUE), (f"{val:.0f} °C", temp_color(val))]
        else:
            tokens += [(name + ":", C_VALUE), (f"{val:.0f} °C", temp_color(val))]
    for name, val in (grp.get("cores") or []):
        label = name
        m_core = re.search(r"(\d+)", name)
        if "core" in name.lower() and m_core:
            label = f"Kern {m_core.group(1)}"
        if tokens:
            tokens.append(("·", C_DIM))
        tokens += [(label + ":", C_VALUE), (f"{val:.0f} °C", temp_color(val))]
    return tokens


def cpu_socket_temp_tokens(idx, grp):
    """Compact per-socket temperature summary for multi-socket systems."""
    tokens = [(f"Sockel {idx}:", C_VALUE)]
    pkg = grp.get("pkg")
    if pkg:
        tokens += [("Paket", C_VALUE), (f"{pkg[1]:.0f} °C", temp_color(pkg[1]))]
    cores = grp.get("cores") or []
    if cores:
        max_val = max(v for _, v in cores)
        if len(tokens) > 1:
            tokens.append(("·", C_DIM))
        tokens += [("max. Kern", C_VALUE), (f"{max_val:.0f} °C", temp_color(max_val))]
    return tokens


def build_content(m, st, text_width, compact=False):
    out = []

    def blank():
        if not compact:
            out.append("")

    sockets = st.get("sockets") or []
    multi_socket = len(sockets) > 1
    if multi_socket:
        models = [s["model"] for s in sockets]
        if len(set(models)) == 1:
            proc_txt = f"{len(sockets)}x {models[0]}"
        else:
            proc_txt = " · ".join(f"Sockel {i}: {m}" for i, m in enumerate(models))
        add_row(out, "Prozessor", plain_tokens(proc_txt, C_VALUE), text_width)
        info = (f"{len(sockets)} Sockel · {st['cores']} Kerne / "
                f"{st['threads']} Threads · {st['codename']}")
    else:
        add_row(out, "Prozessor", plain_tokens(st["model"], C_VALUE), text_width)
        info = f"{st['cores']} Kerne / {st['threads']} Threads · {st['codename']}"
    add_row(out, "", plain_tokens(info, C_DIM), text_width)
    blank()

    add_row(out, "Arbeitsspeicher", ram_info_tokens(st), text_width)
    blank()

    gpus = m.get("gpus") or []
    multi = len(gpus) > 1
    if gpus:
        extra = f"Treiber {gpus[0]['driver']}"
        if st.get("cuda"):
            extra += f" · CUDA {st['cuda']}"
        if multi:
            names = [g["name"] for g in gpus]
            if len(set(names)) == 1:
                name_txt = f"{len(gpus)}x {names[0]}"
            else:
                # mixed models: each GPU gets its own labelled block below
                name_txt = f"{len(gpus)} GPUs"
            add_row(out, "Grafikkarten", plain_tokens(name_txt, C_VALUE), text_width)
            total_mem = sum(g["mem_total"] for g in gpus if g.get("mem_total"))
            if total_mem:
                extra += f" · {de(total_mem / 1024.0, 1)} GiB VRAM gesamt"
        else:
            gpu = gpus[0]
            add_row(out, "Grafikkarte", plain_tokens(gpu["name"], C_VALUE), text_width)
            if gpu.get("pcie"):
                extra += f" · {gpu['pcie']}"
            if gpu["mem_total"]:
                extra += f" · {de(gpu['mem_total'] / 1024.0, 1)} GiB VRAM"
        add_row(out, "", plain_tokens(extra, C_DIM), text_width)
    else:
        add_row(out, "Grafikkarte", plain_tokens("nicht verfügbar", C_DIM), text_width)
    blank()

    bar_width = max(10, min(24, text_width - LABEL_W - 30))
    cpu_pct_text = f"{de(m['cpu_pct'])} %"
    if multi_socket:
        cpu_pct_text += " gesamt"
    add_bar_row(out, "CPU-Auslastung", m["cpu_pct"], cpu_pct_text, text_width, bar_width)
    cpu_sockets = m.get("cpu_sockets") or []
    if multi_socket and len(cpu_sockets) > 1:
        for sock in cpu_sockets:
            add_bar_row(out, f"Sockel {sock['id']}", sock["pct"], f"{de(sock['pct'])} %", text_width, bar_width)
    ram_text = f"{de(m['ram_used'])} / {de(m['ram_total'])} GiB · {de(m['ram_pct'])} %"
    add_bar_row(out, "RAM-Auslastung", m["ram_pct"], ram_text, text_width, bar_width)
    blank()

    if multi:
        # one combined utilization/VRAM/temperature line per GPU keeps the view clear;
        # with mixed models every GPU additionally gets a line with its model name
        same_model = len({g["name"] for g in gpus}) == 1
        for i, gpu in enumerate(gpus):
            if same_model:
                add_row(out, f"GPU {i}", gpu_multi_tokens(gpu, text_width), text_width)
            else:
                add_row(out, f"GPU {i}", plain_tokens(gpu["name"], C_VALUE), text_width)
                add_row(out, "", gpu_multi_tokens(gpu, text_width), text_width)
    elif gpus:
        gpu = gpus[0]
        if gpu["util"] is not None:
            add_bar_row(out, "GPU-Auslastung", gpu["util"], f"{de(gpu['util'])} %", text_width, bar_width)
        else:
            add_row(out, "GPU-Auslastung", plain_tokens("nicht verfügbar", C_DIM), text_width)
        if gpu["mem_used"] is not None and gpu["mem_total"]:
            vpct = gpu["mem_used"] / gpu["mem_total"] * 100.0
            vtext = f"{gpu['mem_used']:.0f} / {gpu['mem_total']:.0f} MiB · {de(vpct, 2)} %"
            add_bar_row(out, "VRAM-Auslastung", vpct, vtext, text_width, bar_width)
        else:
            add_row(out, "VRAM-Auslastung", plain_tokens("nicht verfügbar", C_DIM), text_width)
    else:
        add_row(out, "GPU-Auslastung", plain_tokens("nicht verfügbar", C_DIM), text_width)
        add_row(out, "VRAM-Auslastung", plain_tokens("nicht verfügbar", C_DIM), text_width)
    blank()

    temps = m.get("cpu_temps") or []
    if temps and multi_socket and len(temps) > 1:
        for i, grp in enumerate(temps):
            label = "CPU-Temperatur" if i == 0 else ""
            add_row(out, label, cpu_socket_temp_tokens(i, grp), text_width)
    elif temps:
        tokens = []
        for i, grp in enumerate(temps):
            gt = cpu_temp_group_tokens(grp)
            if i and gt:
                tokens.append(("·", C_DIM))
            tokens += gt
        if tokens:
            add_row(out, "CPU-Temperatur", tokens, text_width)
        else:
            add_row(out, "CPU-Temperatur", plain_tokens("nicht verfügbar", C_DIM), text_width)
    else:
        add_row(out, "CPU-Temperatur", plain_tokens("nicht verfügbar", C_DIM), text_width)

    if multi:
        pass  # GPU temperatures are part of the per-GPU lines above
    elif gpus and gpus[0]["temp"] is not None:
        add_row(out, "GPU-Temperatur", [(f"{gpus[0]['temp']:.0f} °C", temp_color(gpus[0]["temp"]))], text_width)
    else:
        add_row(out, "GPU-Temperatur", plain_tokens("nicht verfügbar", C_DIM), text_width)
    blank()

    disk = m["disk"]
    free_gib = disk["free"] / (1024.0 ** 3)
    total_gib = disk["total"] / (1024.0 ** 3)
    free_pct = (free_gib / total_gib * 100.0) if total_gib else 0.0
    dcol = C_GOOD if free_pct >= 20.0 else (C_WARN if free_pct >= 10.0 else C_BAD)
    add_row(out, "SSD (/)", [
        (f"{de(free_gib)} GiB", dcol),
        ("frei", C_VALUE),
        ("von", C_VALUE),
        (f"{de(total_gib)} GiB", C_VALUE),
        ("·", C_DIM),
        (f"{de(free_pct)} % frei", dcol),
    ], text_width)
    blank()

    net = m.get("net")
    if net:
        speed_mbps = net.get("speed_mbps")
        capacity_bps = (speed_mbps * 1_000_000.0 / 8.0) if speed_mbps else None
        add_row(out, "Netzwerk", [
            (net["iface"], C_VALUE),
            ("·", C_DIM),
            (fmt_link_speed(speed_mbps), C_VALUE),
            ("·", C_DIM),
            ("↓", C_VALUE),
            (fmt_rate(net["rx_rate"]), net_traffic_color(net["rx_rate"], capacity_bps)),
            ("·", C_DIM),
            ("↑", C_VALUE),
            (fmt_rate(net["tx_rate"]), net_traffic_color(net["tx_rate"], capacity_bps)),
        ], text_width)
    else:
        add_row(out, "Netzwerk", plain_tokens("nicht verfügbar", C_DIM), text_width)
    blank()

    footer_tokens = [
        ("Stand", C_VALUE), (m["time"], C_VALUE), ("·", C_DIM),
        ("Aktualisierung alle 1 s", C_DIM),
    ]
    footer_width = sum(len(w) for w, _ in footer_tokens) + len(footer_tokens) - 1
    if footer_width > max(10, text_width - LABEL_W):
        footer_tokens = [
            ("Stand", C_VALUE), (m["time"], C_VALUE), ("·", C_DIM),
            ("1 s", C_DIM),
        ]
    add_row(out, "", footer_tokens, text_width)
    return out


def build_view(m, st, rows, cols, full=False, boot=False):
    """Build the dashboard frame for a screen of rows x cols.

    Layout reserves the bottom three rows:
        rows-2 : horizontal separator line
        rows-1 : login prompt ("<host> login: ")
        rows   : password prompt line after the username was entered
    """
    region_h = max(6, rows - 3)
    if cols >= 64:
        width = min(cols - 4, 100)
    else:
        width = max(20, cols)
    text_width = max(16, width - 4)

    content = build_content(m, st, text_width, compact=False)
    credit_extra = 2  # blank line + credit line below the box
    if len(content) + 2 + credit_extra > region_h:
        content_c = build_content(m, st, text_width, compact=True)
        if len(content_c) + 2 + credit_extra <= region_h or len(content) + 2 > region_h:
            content = content_c
    if len(content) + 2 > region_h and len(content) > 1:
        content = content[:-1]
    if len(content) + 2 > region_h:
        content = content[:max(1, region_h - 2)]

    box_h = len(content) + 2
    show_credit = box_h + credit_extra <= region_h
    total_h = box_h + (credit_extra if show_credit else 0)
    top_row = max(1, (region_h - total_h) // 2 + 1)
    left_col = max(1, (cols - width) // 2 + 1)
    credit_row = top_row + box_h + 1
    credit_col = max(1, (cols - vlen(CREDIT)) // 2 + 1)

    title = "Systemstatus"
    host = st["hostname"]
    left_plain = "┌─ " + title + " "
    right_plain = " " + host + " ─┐"
    fill = width - len(left_plain) - len(right_plain)
    if fill >= 1:
        top_border = (C_BORDER + "┌─ " + C_RESET + C_TITLE + title + C_RESET +
                      C_BORDER + " " + "─" * fill + " " + C_RESET +
                      C_LABEL + host + C_RESET + C_BORDER + " ─┐" + C_RESET)
    else:
        top_border = C_BORDER + "┌" + "─" * (width - 2) + "┐" + C_RESET
    bottom_border = C_BORDER + "└" + "─" * (width - 2) + "┘" + C_RESET

    parts = []

    def put(row, text):
        parts.append(f"\x1b[{row};{left_col}H{text}")

    put(top_row, top_border)
    for i, line in enumerate(content):
        put(top_row + 1 + i,
            C_BORDER + "│" + C_RESET + " " + pad_ansi(line, text_width) + " " +
            C_BORDER + "│" + C_RESET)
    put(top_row + 1 + len(content), bottom_border)
    box_str = "".join(parts)

    sep_row = rows - 2
    prompt_row = rows - 1
    full_str = None
    if full:
        separator = C_BORDER + "─" * cols + C_RESET
        full_str = "\x1b[2J\x1b[H" + box_str
        if show_credit:
            full_str += f"\x1b[{credit_row};{credit_col}H{C_TITLE}{CREDIT}{C_RESET}"
        full_str += f"\x1b[{sep_row};1H" + separator
        if boot:
            # agetty prints "\r\r\n<host> login: " first; leaving the cursor on
            # sep_row makes its login prompt appear on prompt_row.
            full_str += f"\x1b[{sep_row};1H"
        else:
            full_str += f"\x1b[{prompt_row};1H" + st["prompt"]
    return {"box": box_str, "full": full_str}


# --------------------------------------------------------------------------
# runtime / getty coordination
# --------------------------------------------------------------------------

def system_boot_finished():
    """True once the boot transaction is complete and its console messages are done."""
    try:
        res = subprocess.run(["systemctl", "is-system-running"],
                             capture_output=True, text=True, timeout=3)
    except Exception:
        return False
    lines = (res.stdout or "").strip().splitlines()
    state = lines[0].strip() if lines else ""
    return state in ("running", "degraded", "maintenance")


def write_all(fd, text):
    raw = text.encode("utf-8", "replace")
    while raw:
        n = os.write(fd, raw)
        raw = raw[n:]


def proc_comm(pid):
    try:
        with open(f"/proc/{pid}/comm", "r", encoding="ascii", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def proc_age(pid):
    try:
        with open(f"/proc/{pid}/stat", "r", encoding="ascii", errors="replace") as f:
            stat = f.read()
        rest = stat.rsplit(")", 1)[1].split()
        starttime = int(rest[19])
        with open("/proc/uptime", "r", encoding="ascii") as f:
            uptime = float(f.read().split()[0])
        return max(0.0, uptime - starttime / os.sysconf("SC_CLK_TCK"))
    except (OSError, ValueError, IndexError):
        return 0.0


def proc_children(pid):
    try:
        with open(f"/proc/{pid}/task/{pid}/children", "r", encoding="ascii") as f:
            data = f.read().strip()
        return [int(x) for x in data.split()] if data else []
    except (OSError, ValueError):
        return []


def getty_info():
    try:
        res = subprocess.run(
            ["systemctl", "show", "getty@tty1.service", "-p", "MainPID", "-p", "ActiveState", "--value"],
            capture_output=True, text=True, timeout=2)
    except Exception:
        return 0, "unknown"
    pid = 0
    state = "unknown"
    for line in res.stdout.splitlines():
        s = line.strip()
        if not s:
            continue
        if s.isdigit():
            pid = int(s)
        elif s in ("active", "inactive", "activating", "deactivating", "failed", "reloading"):
            state = s
    return pid, state


def getty_phase(pid, state):
    """Classify what getty@tty1 is currently doing.

    prompt  - agetty waits for the username
    auth    - login waits for the password (no child shell yet)
    session - an authenticated shell/session is active
    wait    - getty is not running (restarting / stopped)
    """
    if state != "active" or pid <= 0:
        return "wait"
    comm = proc_comm(pid)
    if comm == "agetty":
        return "prompt"
    if comm == "login":
        return "session" if proc_children(pid) else "auth"
    return "session"


class Dashboard:
    def __init__(self):
        self.collector = Collector()
        self.tty_fd = None
        self.stop = False
        self.active = False
        self.need_repaint = False
        self.last_pid = None

    def on_signal(self, signum, frame):
        self.stop = True

    def tty_size(self):
        try:
            sz = os.get_terminal_size(self.tty_fd)
            if sz.columns > 0 and sz.lines > 0:
                return sz.lines, sz.columns
        except OSError:
            pass
        try:
            with open("/dev/vcsa1", "rb") as f:
                head = f.read(2)
            if len(head) == 2 and head[0] > 0 and head[1] > 0:
                return head[0], head[1]
        except OSError:
            pass
        return DEFAULT_SIZE

    def reopen_tty(self):
        try:
            if self.tty_fd is not None:
                os.close(self.tty_fd)
        except OSError:
            pass
        self.tty_fd = None
        for _ in range(5):
            try:
                self.tty_fd = os.open(TTY_PATH, os.O_WRONLY | os.O_NOCTTY)
                return True
            except OSError:
                time.sleep(0.2)
        return False

    def write(self, text):
        if self.tty_fd is None and not self.reopen_tty():
            return False
        try:
            write_all(self.tty_fd, text)
            return True
        except OSError:
            # e.g. EIO after the VT was briefly hung up: reopen and retry once
            if not self.reopen_tty():
                return False
            try:
                write_all(self.tty_fd, text)
                return True
            except OSError:
                return False

    def paint_boot(self):
        rows, cols = self.tty_size()
        m = self.collector.sample()
        view = build_view(m, self.collector.static, rows, cols, full=True, boot=True)
        return self.write("\x1b[?25l" + view["full"] + "\x1b[?25h")

    def repaint_with_prompt(self):
        rows, cols = self.tty_size()
        m = self.collector.sample()
        view = build_view(m, self.collector.static, rows, cols, full=True, boot=False)
        return self.write("\x1b[?25l" + view["full"] + "\x1b[?25h")

    def refresh_live(self):
        rows, cols = self.tty_size()
        m = self.collector.sample()
        view = build_view(m, self.collector.static, rows, cols, full=False)
        return self.write("\x1b[?25l\x1b7" + view["box"] + "\x1b8\x1b[?25h")

    def run(self):
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, self.on_signal)

        # Let the boot transaction and all its console messages finish first,
        # otherwise kernel/systemd boot output would overwrite the dashboard.
        boot_deadline = time.monotonic() + 60.0
        while not self.stop and time.monotonic() < boot_deadline:
            if system_boot_finished():
                break
            time.sleep(0.3)
        if self.stop:
            return
        time.sleep(0.4)  # let any last console message settle

        while not self.stop and self.tty_fd is None:
            try:
                self.tty_fd = os.open(TTY_PATH, os.O_WRONLY | os.O_NOCTTY)
            except OSError:
                time.sleep(0.2)
        if self.tty_fd is None:
            return

        # Wait until agetty is (again) waiting at its login prompt, then take
        # over the screen: clear it, paint the dashboard and recreate the
        # prompt on the reserved row. The real agetty process keeps reading
        # the username from the tty.
        prompt_pid = None
        prompt_deadline = time.monotonic() + 20.0
        while not self.stop and time.monotonic() < prompt_deadline:
            pid_chk, state_chk = getty_info()
            if getty_phase(pid_chk, state_chk) == "prompt" and proc_age(pid_chk) >= 0.25:
                prompt_pid = pid_chk
                break
            time.sleep(0.2)

        time.sleep(0.25)  # short baseline for CPU usage deltas
        self.active = True
        if prompt_pid:
            ok = self.repaint_with_prompt()
            self.last_pid = prompt_pid
            self.need_repaint = not ok
        else:
            boot_ok = self.paint_boot()
            self.last_pid = None
            self.need_repaint = not boot_ok
        next_tick = time.monotonic() + REFRESH

        while not self.stop:
            pid, unit_state = getty_info()
            phase = getty_phase(pid, unit_state)
            now = time.monotonic()

            if phase == "wait":
                if self.last_pid is not None:
                    self.active = False
                    self.need_repaint = True
            elif phase == "session":
                self.active = False
                self.need_repaint = True
                if pid:
                    self.last_pid = pid
            elif phase == "auth":
                self.active = True
            elif phase == "prompt":
                if pid != self.last_pid:
                    first_ever = self.last_pid is None
                    self.last_pid = pid
                    if not first_ever:
                        # getty was restarted; repaint and recreate its prompt
                        self.need_repaint = True
                if self.need_repaint and proc_age(pid) >= 0.25:
                    if self.repaint_with_prompt():
                        self.active = True
                        self.need_repaint = False
                        next_tick = time.monotonic() + REFRESH

            if (self.active and not self.need_repaint and phase in ("prompt", "auth")
                    and now >= next_tick):
                if self.refresh_live():
                    next_tick = time.monotonic() + REFRESH
                else:
                    self.active = False
                    self.need_repaint = True
            time.sleep(0.2)

        try:
            os.close(self.tty_fd)
        except OSError:
            pass


def mock_demo_view(rows=30, cols=100, variant="same"):
    """Demo frames for docs/screenshots.

    variant="same"  : two identical NVIDIA GPUs
    variant="mixed" : mixed NVIDIA GPUs (RTX 4000 + P620)
    variant="dual"  : dual-socket Xeon system with one NVIDIA GPU
    """
    hostname = "gpu-workstation"
    cpu_model = "Intel(R) Xeon(R) E-2274G CPU @ 4.00GHz"
    static = {
        "model": cpu_model,
        "cores": 4,
        "threads": 8,
        "codename": "Coffee Lake",
        "sockets": [{"id": 0, "model": cpu_model, "cores": 4, "threads": 8}],
        "hostname": hostname,
        "prompt": f"{hostname} login: ",
        "cuda": "12.4",
        "ram_modules": {"count": 4, "total_mb": 4 * 16 * 1024, "speeds": [2666], "types": ["DDR4"]},
        "mem_total_gib": 62.7,
    }
    single_temp = {"pkg": ("Package id 0", 39.0),
                   "cores": [("Core 0", 36.0), ("Core 1", 39.0), ("Core 2", 38.0), ("Core 3", 41.0)]}
    if variant == "mixed":
        gpus = [
            {"name": "NVIDIA Quadro RTX 4000", "util": 31.2, "mem_used": 3277.0,
             "mem_total": 8192.0, "temp": 47.0, "driver": "620.73.04", "pcie": "PCIe 3.0 x16"},
            {"name": "NVIDIA Quadro P620", "util": 4.0, "mem_used": 307.0,
             "mem_total": 2048.0, "temp": 35.0, "driver": "620.73.04", "pcie": "PCIe 3.0 x8"},
        ]
    else:
        gpus = [
            {"name": "NVIDIA RTX A5000", "util": 47.2, "mem_used": 5120.0,
             "mem_total": 24576.0, "temp": 52.0, "driver": "620.73.04", "pcie": "PCIe 4.0 x16"},
            {"name": "NVIDIA RTX A5000", "util": 8.6, "mem_used": 1536.0,
             "mem_total": 24576.0, "temp": 39.0, "driver": "620.73.04", "pcie": "PCIe 4.0 x16"},
        ]
    m = {
        "cpu_pct": 23.4,
        "time": "Fr 25.12.2026 13:17:02 UTC",
        "ram_total": 62.7,
        "ram_used": 12.4,
        "ram_pct": 19.8,
        "cpu_sockets": [],
        "gpus": gpus,
        "cpu_temps": [single_temp],
        "disk": {"total": 1024 * (1024 ** 3), "free": 612 * (1024 ** 3)},
        "net": {"iface": "enp4s0", "speed_mbps": 2500,
                "rx_rate": 3.4 * 1024 * 1024, "tx_rate": 0.0},
    }
    if variant == "dual":
        hostname = "dual-xeon-workstation"
        cpu_model = "Intel(R) Xeon(R) Gold 6248 CPU @ 2.50GHz"
        static.update({
            "model": cpu_model,
            "cores": 40,
            "threads": 80,
            "codename": "Cascade Lake",
            "sockets": [
                {"id": 0, "model": cpu_model, "cores": 20, "threads": 40},
                {"id": 1, "model": cpu_model, "cores": 20, "threads": 40},
            ],
            "hostname": hostname,
            "prompt": f"{hostname} login: ",
            "ram_modules": {"count": 8, "total_mb": 8 * 32 * 1024, "speeds": [2933], "types": ["DDR4"]},
            "mem_total_gib": 251.5,
        })
        m.update({
            "cpu_pct": 23.4,
            "cpu_sockets": [{"id": 0, "pct": 18.1}, {"id": 1, "pct": 28.7}],
            "ram_total": 251.5,
            "ram_used": 42.3,
            "ram_pct": 16.8,
            "gpus": [
                {"name": "NVIDIA Quadro RTX 4000", "util": 12.4, "mem_used": 1024.0,
                 "mem_total": 8192.0, "temp": 43.0, "driver": "620.73.04", "pcie": "PCIe 3.0 x16"},
            ],
            "cpu_temps": [
                {"pkg": ("Package id 0", 45.0),
                 "cores": [("Core 0", 41.0), ("Core 1", 44.0), ("Core 2", 48.0), ("Core 3", 52.0)]},
                {"pkg": ("Package id 1", 47.0),
                 "cores": [("Core 0", 43.0), ("Core 1", 46.0), ("Core 2", 49.0), ("Core 3", 50.0)]},
            ],
            "disk": {"total": 2048 * (1024 ** 3), "free": 1536 * (1024 ** 3)},
            "net": {"iface": "enp4s0", "speed_mbps": 10000,
                    "rx_rate": 12.4 * 1024 * 1024, "tx_rate": 2.1 * 1024 * 1024},
        })
    return build_view(m, static, rows, cols, full=True, boot=False)


def main():
    mock_kind = None
    for arg in sys.argv:
        if arg == "--mock":
            mock_kind = "same"
        elif arg.startswith("--mock="):
            mock_kind = arg.split("=", 1)[1]
    if mock_kind:
        if mock_kind not in ("same", "mixed", "dual"):
            mock_kind = "same"
        rows, cols = 30, 100
        for arg in sys.argv:
            m_size = re.match(r"--size=(\d+)x(\d+)$", arg)
            if m_size:
                cols, rows = int(m_size.group(1)), int(m_size.group(2))
        view = mock_demo_view(rows, cols, variant=mock_kind)
        sys.stdout.buffer.write((view["full"] + "\x1b[0m\x1b[?25h").encode("utf-8"))
        sys.stdout.buffer.flush()
        return 0
    if "--once" in sys.argv:
        try:
            sz = os.get_terminal_size(1)
            rows, cols = (sz.lines, sz.columns) if sz.columns > 0 and sz.lines > 0 else DEFAULT_SIZE
        except OSError:
            rows, cols = DEFAULT_SIZE
        col = Collector()
        time.sleep(0.3)
        m = col.sample()
        view = build_view(m, col.static, rows, cols, full=True, boot=False)
        sys.stdout.buffer.write((view["full"] + "\x1b[0m\x1b[?25h").encode("utf-8"))
        sys.stdout.buffer.flush()
        return 0
    Dashboard().run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
PRELOGIN_DASHBOARD_EOF
chmod 0755 "$DASHBOARD_BIN"
python3 -m py_compile "$DASHBOARD_BIN"

info "systemd-Unit wird installiert: ${DASHBOARD_UNIT}"
cat > "$DASHBOARD_UNIT" <<'UNIT_EOF'
[Unit]
Description=Live system dashboard on tty1 (pre-login)
Documentation=man:agetty(8) man:systemd-getty-generator(8)
After=plymouth-quit-wait.service systemd-user-sessions.service getty@tty1.service
Wants=getty@tty1.service
ConditionPathExists=/dev/tty1

[Service]
Type=simple
Environment=TERM=linux
ExecStart=/usr/local/bin/prelogin-dashboard.py
Restart=always
RestartSec=1

[Install]
WantedBy=multi-user.target
UNIT_EOF
chmod 0644 "$DASHBOARD_UNIT"

info "agetty-Drop-in wird installiert: ${GETTY_DROPIN}"
install -d -m 0755 "$GETTY_DROPIN_DIR"
cat > "$GETTY_DROPIN" <<'DROPIN_EOF'
[Service]
ExecStart=
ExecStart=-/usr/sbin/agetty --noreset --noclear --issue-file=/dev/null - linux
TTYVTDisallocate=no
TTYVHangup=no
DROPIN_EOF
chmod 0644 "$GETTY_DROPIN"

# Falls getty@tty1 frueher maskiert wurde, Maskierung entfernen
if [[ -e /etc/systemd/system/getty@tty1.service || -L /etc/systemd/system/getty@tty1.service ]]; then
  rm -f /etc/systemd/system/getty@tty1.service
fi
systemctl unmask getty@tty1.service >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl enable getty@tty1.service >/dev/null
systemctl enable prelogin-dashboard.service >/dev/null

info "Getty und Dashboard werden neu gestartet ..."
best_effort "getty@tty1 Neustart" systemctl restart getty@tty1.service
systemctl restart prelogin-dashboard.service
sleep 2
if systemctl is-active --quiet prelogin-dashboard.service; then
  ok "Infokasten ist aktiv auf tty1 (vor dem Login)."
else
  warn "prelogin-dashboard.service ist nicht aktiv - bitte 'systemctl status prelogin-dashboard.service' pruefen."
fi
ok "Infokasten vor dem Login installiert."

# ---------------------------------------------------------------------------
# Zusammenfassung
# ---------------------------------------------------------------------------
printf '\n%s========================================================================%s\n' "$C_CYAN" "$C_RESET"
ok "Alle Schritte abgeschlossen."
printf '  Kernel (laufend): %s\n' "$(uname -r)"
printf '  Neuester Kernel:  %s\n' "$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -n1 | sed 's#^.*/vmlinuz-##' || echo unbekannt)"
if [[ $NVIDIA_PRESENT -eq 1 ]]; then
  printf '  NVIDIA-Treiber:   %s\n' "$(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null | head -n1 || echo 'wird nach Neustart aktiv')"
fi
CUDA_SUM="$( (nvcc --version 2>/dev/null || /usr/local/cuda/bin/nvcc --version 2>/dev/null) | sed -n 's/.*release \([0-9.]*\).*/\1/p' | head -n1 || true)"
printf '  CUDA-Toolkit:     %s\n' "${CUDA_SUM:-nicht installiert}"
printf '  Dashboard:        %s\n' "$(systemctl is-active prelogin-dashboard.service 2>/dev/null || true)"
printf '  Logdatei:         %s\n' "$LOG_FILE"
if [[ -f /var/run/reboot-required ]]; then
  REBOOT_RECOMMENDED=1
  info "System meldet: Neustart erforderlich (/var/run/reboot-required)."
fi
if [[ $REBOOT_RECOMMENDED -eq 1 ]]; then
  warn "Neustart empfohlen/erforderlich, damit Kernel, Treiber und Firmware aktiv werden."
  if [[ $OPT_REBOOT -eq 1 ]]; then
    info "Neustart wird ausgefuehrt (--reboot) ..."
    sync
    systemctl reboot
  else
    info "Neustart ausfuehren mit: sudo reboot   (oder Skript erneut mit --reboot starten)"
  fi
else
  info "Kein Neustart erforderlich."
  if [[ $OPT_REBOOT -eq 1 ]]; then
    info "Neustart wird ausgefuehrt (--reboot) ..."
    sync
    systemctl reboot
  fi
fi
