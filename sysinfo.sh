#!/usr/bin/env bash
# sysinfo.sh - Automatisiert Systemaktualisierung, Treiber- und Firmwareinstallation
# sowie die Installation des Live-Infokastens vor dem Login auf Ubuntu-Systemen
# (Intel/NVIDIA).
#
# Die NVIDIA-Treiber- und CUDA-Toolkit-Auswahl beruecksichtigt die erkannte
# GPU-Generation (Pascal, Volta, Turing, Ampere, Ada, Hopper, Blackwell -
# inkl. Tesla- und Quadro-Karten) und verhindert inkompatible Kombinationen.
#
# Nutzung: sudo ./sysinfo.sh [--reboot] [--skip-firmware] [--dry-run]
set -Eeuo pipefail

readonly SCRIPT_NAME="$(basename "$0")"
readonly LOG_FILE="/var/log/sysinfo-install.log"
readonly DASHBOARD_BIN="/usr/local/bin/prelogin-dashboard.py"
readonly DASHBOARD_UNIT="/etc/systemd/system/prelogin-dashboard.service"
readonly GETTY_DROPIN_DIR="/etc/systemd/system/getty@tty1.service.d"
readonly GETTY_DROPIN="${GETTY_DROPIN_DIR}/prelogin.conf"
readonly KERNEL_CHECK_BIN="/usr/local/bin/sysinfo-kernel-check"
readonly KERNEL_CHECK_SERVICE="/etc/systemd/system/sysinfo-kernel-check.service"
readonly KERNEL_CHECK_TIMER="/etc/systemd/system/sysinfo-kernel-check.timer"

OPT_REBOOT=0
OPT_SKIP_FIRMWARE=0
OPT_DRY_RUN=0
REBOOT_RECOMMENDED=0
NVIDIA_PRESENT=0

GPU_DESCRIPTIONS=()
GPU_ARCHES=()
GPU_COMPUTE_CAPS=()
MAX_DRIVER_BRANCH=9999
OPEN_OK=1
OPEN_REQUIRED=0
DRIVER_PKG=""
DRIVER_SKIP_REASON=""
DRIVER_BRANCH=""
DRIVER_FLAVOUR=""
SIGNED_MODULES_META=""
TARGET_KERNEL=""
CUDA_TOOLKIT_OK=0
CUDA_VERSION=""
CUDA_TOOLKIT_PKG=""
CUDA_SOURCE=""
CUDA_CAND=""
CUDA_SKIP_REASON=""

usage() {
  cat <<EOF
$SCRIPT_NAME - System-Update, Treiber, Firmware und Pre-Login-Dashboard (Intel/NVIDIA)

Aufruf:
  sudo ./$SCRIPT_NAME [Optionen]

Optionen:
  --reboot         System nach erfolgreichem Abschluss automatisch neu starten
  --skip-firmware  Firmwareaktualisierung ueber fwupd/LVFS ueberspringen
  --dry-run        Nur erkennen und anzeigen, welche GPU-Generation erkannt wurde
                   und welche Treiber-/CUDA-Version installiert wuerde (keine Aenderungen)
  -h, --help       Diese Hilfe anzeigen

Das Skript fuehrt folgende Schritte aus:
  1. Systemaktualisierung (apt full-upgrade, Snap-Refresh)
  2. Treiberinstallation passend zur GPU-Generation (Pascal bis Blackwell),
     NVIDIA/Intel, CUDA-Toolkit, nvtop
  3. Firmwareaktualisierung (linux-firmware, intel-microcode, fwupd/LVFS)
  4. Installation des Live-Infokastens auf tty1 vor dem Login

Logdatei: $LOG_FILE
EOF
}

for arg in "$@"; do
  case "$arg" in
    --reboot) OPT_REBOOT=1 ;;
    --skip-firmware) OPT_SKIP_FIRMWARE=1 ;;
    --dry-run) OPT_DRY_RUN=1 ;;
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

# ---------------------------------------------------------------------------
# NVIDIA GPU generation detection and compatibility matrix (Pascal .. Blackwell)
# ---------------------------------------------------------------------------

ver_ge() {
  # true when $1 >= $2 (version comparison, e.g. "12.4" >= "12.8")
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]
}

arch_label() {
  case "$1" in
    pascal) echo "Pascal" ;;
    volta) echo "Volta" ;;
    turing) echo "Turing" ;;
    ampere) echo "Ampere" ;;
    ada) echo "Ada Lovelace" ;;
    hopper) echo "Hopper" ;;
    blackwell) echo "Blackwell" ;;
    maxwell) echo "Maxwell" ;;
    kepler) echo "Kepler" ;;
    fermi) echo "Fermi" ;;
    *) echo "Unbekannt" ;;
  esac
}

arch_from_compute_cap() {
  case "$1" in
    5.0|5.2|5.3) echo maxwell ;;
    6.0|6.1|6.2) echo pascal ;;
    7.0|7.2) echo volta ;;
    7.5) echo turing ;;
    8.0|8.6|8.7) echo ampere ;;
    8.9) echo ada ;;
    9.0) echo hopper ;;
    10.0|10.1|10.3|12.0|12.1|12.2) echo blackwell ;;
    *) echo "" ;;
  esac
}

arch_from_gpu_name() {
  local name="$1"
  # Chip-Codenamen aus pci.ids/lspci, z. B. GP107, GV100, TU104GL, GA102, AD102, GH100, GB202
  case "$name" in
    *GK[0-9]*) echo kepler; return ;;
    *GM[0-9]*) echo maxwell; return ;;
    *GP[0-9]*) echo pascal; return ;;
    *GV[0-9]*) echo volta; return ;;
    *TU[0-9]*) echo turing; return ;;
    *GA[0-9]*) echo ampere; return ;;
    *AD[0-9]*) echo ada; return ;;
    *GH[0-9]*) echo hopper; return ;;
    *GB[0-9]*) echo blackwell; return ;;
    *GF[0-9]*|*G[89][0-9]*) echo fermi; return ;;
  esac
  # Fallback ueber Produktnamen (falls pci.ids keinen Codenamen kennt),
  # inkl. Datacenter-/Tesla-Karten wie Tesla T10, T4, P100, V100, A100, H100, L40
  case "$name" in
    *"Quadro RTX"*) echo turing; return ;;
    *"Tesla V100"*|*"V100"*) echo volta; return ;;
    *"Tesla T10"*|*"Tesla T4"*|*"T10"*|*"T4"*) echo turing; return ;;
    *"Tesla P100"*|*"P100"*|*"Tesla P40"*|*"P40"*|*"Tesla P4"*|*"Quadro P"*|*"GTX 10"*) echo pascal; return ;;
    *"Tesla K"*|*"Quadro K"*|*"GTX 6"*|*"GTX 7"*) echo kepler; return ;;
    *"TITAN V"*) echo volta; return ;;
    *"RTX 20"*|*"GTX 16"*) echo turing; return ;;
    *"RTX 30"*|*"RTX A"*|*"A100"*|*"A800"*|*"A40"*|*"A30"*|*"A10"*) echo ampere; return ;;
    *"Ada"*|*"L40"*|*"L4"*|*"RTX 40"*) echo ada; return ;;
    *"H100"*|*"H200"*|*"H800"*|*"GH200"*) echo hopper; return ;;
    *"RTX 50"*|*"RTX PRO"*|*"B100"*|*"B200"*|*"GB200"*) echo blackwell; return ;;
  esac
  echo ""
}

arch_max_driver_major() {
  # Hoechster NVIDIA-Treiber-Branch, der die GPU-Generation noch unterstuetzt.
  # R580 ist der letzte Branch fuer Pascal und Volta; ab Turing sind alle
  # aktuellen Branches geeignet (9999 = keine Einschraenkung).
  case "$1" in
    pascal|volta|maxwell) echo 580 ;;
    kepler) echo 470 ;;
    fermi) echo 390 ;;
    *) echo 9999 ;;
  esac
}

arch_allows_open() {
  # Open Kernel Modules werden erst ab Turing unterstuetzt
  case "$1" in
    turing|ampere|ada|hopper|blackwell|unknown|"") return 0 ;;
    *) return 1 ;;
  esac
}

arch_requires_open() {
  # Blackwell wird ausschliesslich von den Open Kernel Modules unterstuetzt
  [[ "$1" == "blackwell" ]]
}

arch_cuda_ok() {
  # Ist das CUDA-Toolkit in Version $2 fuer die GPU-Generation $1 geeignet?
  local arch="$1" cuda="$2" major="${2%%.*}"
  case "$arch" in
    pascal|volta|maxwell) (( major <= 12 )) ;;   # CUDA 13 hat Pascal/Volta entfernt
    kepler) (( major <= 11 )) ;;                  # CUDA 12 hat Kepler entfernt
    fermi) (( major <= 8 )) ;;
    blackwell) ver_ge "$cuda" "12.8" ;;           # Blackwell erfordert CUDA >= 12.8
    turing|ampere|ada|hopper|unknown|"") return 0 ;;
    *) return 0 ;;
  esac
}

cuda_min_driver_major() {
  # Mindest-Treiber-Branch fuer ein CUDA-Toolkit (Linux x86_64)
  local v="$1"
  local major="${v%%.*}"
  local minor="${v#*.}"
  if (( major >= 13 )); then echo 580
  elif (( major == 12 )); then
    if (( minor <= 0 )); then echo 525
    elif (( minor == 1 )); then echo 530
    elif (( minor <= 3 )); then echo 535
    elif (( minor <= 5 )); then echo 550
    elif (( minor <= 7 )); then echo 560
    elif (( minor == 8 )); then echo 570
    else echo 575; fi
  elif (( major == 11 )); then echo 450
  else echo 0; fi
}

readonly NVIDIA_CUDA_REPO_BASE="https://developer.download.nvidia.com/compute/cuda/repos"

nvidia_cuda_suite() {
  # Ubuntu-Suite-Verzeichnis im NVIDIA-CUDA-Repo, z. B. 26.04 -> ubuntu2604
  local ver
  ver="$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_ID:-}" || true)"
  ver="${ver//./}"
  if [[ -n "$ver" ]]; then echo "ubuntu${ver}"; fi
}

list_nvidia_repo_cuda_toolkits() {
  # Listet "version package" fuer alle cuda-toolkit-<M>-<m> aus dem NVIDIA-Repo
  # (hoechste Version zuletzt). Aendert nichts am System (reiner HTTP-Abruf).
  # Warnungen gehen nach stderr, damit ein fehlgeschlagener Abruf nicht wie ein
  # leeres Repository aussieht.
  local suite url list
  suite="$(nvidia_cuda_suite)"
  [[ -n "$suite" ]] || return 0
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl ist nicht installiert - das NVIDIA-CUDA-Repository wird bei der Auswahl nicht beruecksichtigt."
    return 0
  fi
  url="${NVIDIA_CUDA_REPO_BASE}/${suite}/x86_64/Packages.gz"
  if ! list="$(curl -fsSL --max-time 60 "$url" 2>/dev/null | gzip -dc 2>/dev/null | \
    awk '/^Package: cuda-toolkit-[0-9]+-[0-9]+$/ {
           pkg=$2; sub(/^cuda-toolkit-/, "", pkg); gsub(/-/, ".", pkg);
           print pkg, $2
         }' | sort -u -k1,1V)"; then
    warn "Paketliste des NVIDIA-CUDA-Repositorys (${url}) konnte nicht geladen werden - es wird bei der Auswahl nicht beruecksichtigt."
    return 0
  fi
  if [[ -n "$list" ]]; then printf '%s\n' "$list"; fi
}

cuda_repo_active() {
  # Ist das NVIDIA-CUDA-Repo fuer die Suite $1 in einer aktiven apt-Quelle eingetragen?
  # Auskommentierte Eintraege und "Enabled: no" (z. B. nach do-release-upgrade) zaehlen nicht.
  local suite="$1" f
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
    [[ -r "$f" ]] || continue
    if grep -qE "^[[:space:]]*deb[[:space:]].*/cuda/repos/${suite}/" "$f"; then return 0; fi
  done
  for f in /etc/apt/sources.list.d/*.sources; do
    [[ -r "$f" ]] || continue
    if awk -v RS= -v suite="$suite" '
         { stanza = "\n" $0 "\n" }
         tolower(stanza) ~ /\nenabled:[ \t]*(no|false|off|0)[ \t]*\n/ { next }
         {
           n = split($0, lines, "\n")
           for (i = 1; i <= n; i++)
             if (lines[i] !~ /^#/ && index(lines[i], "/cuda/repos/" suite "/")) found = 1
         }
         END { exit !found }' "$f"; then
      return 0
    fi
  done
  return 1
}

disable_stale_cuda_repos() {
  # Quellen des NVIDIA-CUDA-Repos fuer andere Ubuntu-Versionen stilllegen, damit apt
  # keine Pakete verschiedener Releases mischt (*.disabled ignoriert apt).
  local suite="$1" f
  for f in /etc/apt/sources.list.d/cuda-*.list /etc/apt/sources.list.d/cuda-*.sources; do
    [[ -f "$f" ]] || continue
    if grep -q '/cuda/repos/ubuntu' "$f" && ! grep -q "/cuda/repos/${suite}/" "$f"; then
      info "Veraltete NVIDIA-CUDA-Quelle wird deaktiviert: ${f} -> ${f}.disabled"
      mv -f "$f" "${f}.disabled"
    fi
  done
}

ensure_nvidia_cuda_repo() {
  # Richtet das offizielle NVIDIA-CUDA-Repository (keyring + apt-Quelle) ein.
  local suite tmpdir tmpdeb
  suite="$(nvidia_cuda_suite)"
  [[ -n "$suite" ]] || { warn "Ubuntu-Version nicht ermittelbar - NVIDIA-CUDA-Repo kann nicht eingerichtet werden."; return 1; }
  if cuda_repo_active "$suite"; then
    info "NVIDIA-CUDA-Repository ist bereits eingerichtet (${suite})."
    return 0
  fi
  info "NVIDIA-CUDA-Repository wird eingerichtet (${suite}) ..."
  # Privates Verzeichnis (0700): das Paket wird als root installiert und darf nicht
  # unter einem vorhersagbaren Namen in einem allgemein beschreibbaren Pfad liegen.
  tmpdir="$(mktemp -d)" || { warn "Temporaeres Verzeichnis konnte nicht angelegt werden."; return 1; }
  tmpdeb="${tmpdir}/cuda-keyring.deb"
  if ! curl -fsSL --max-time 60 -o "$tmpdeb" \
      "${NVIDIA_CUDA_REPO_BASE}/${suite}/x86_64/cuda-keyring_1.1-1_all.deb"; then
    warn "cuda-keyring konnte nicht von ${NVIDIA_CUDA_REPO_BASE} geladen werden."
    rm -rf "$tmpdir"
    return 1
  fi
  if ! dpkg --force-confdef --force-confold -i "$tmpdeb" >/dev/null 2>&1; then
    warn "cuda-keyring konnte nicht installiert werden."
    rm -rf "$tmpdir"
    return 1
  fi
  rm -rf "$tmpdir"
  disable_stale_cuda_repos "$suite"
  apt_update || warn "apt-get update nach dem Einrichten des NVIDIA-CUDA-Repositorys fehlgeschlagen."
  return 0
}

detect_installed_cuda_version() {
  # Ermittelt die hoechste installierte nvcc-Version (Ubuntu-Paket oder NVIDIA-Repo).
  local candidates=() versions=() f c v
  if command -v nvcc >/dev/null 2>&1; then candidates+=("$(command -v nvcc)"); fi
  if [[ -x /usr/local/cuda/bin/nvcc ]]; then candidates+=(/usr/local/cuda/bin/nvcc); fi
  for f in /usr/local/cuda-*/bin/nvcc; do
    if [[ -x "$f" ]]; then candidates+=("$f"); fi
  done
  for c in "${candidates[@]}"; do
    v="$("$c" --version 2>/dev/null | sed -n 's/.*release \([0-9.]*\).*/\1/p' | head -n1 || true)"
    if [[ -n "$v" ]]; then versions+=("$v"); fi
  done
  if [[ ${#versions[@]} -gt 0 ]]; then
    printf '%s\n' "${versions[@]}" | sort -V | tail -n1
  fi
}

provision_nvidia_cuda_env() {
  # Macht ein aus dem NVIDIA-Repository installiertes Toolkit systemweit nutzbar:
  # /usr/local/cuda -> /usr/local/cuda-<version>, PATH/LD_LIBRARY_PATH fuer Login-Shells.
  local ver="${1:-}" root
  [[ -n "$ver" ]] || return 0
  root="/usr/local/cuda-${ver}"
  if [[ ! -d "$root" ]]; then
    # Fallback: passendes Verzeichnis suchen (z.B. 13.5 vs. 13.5.0)
    root="$(ls -d /usr/local/cuda-${ver}* 2>/dev/null | sort -V | tail -n1 || true)"
  fi
  if [[ -z "$root" || ! -d "$root/bin" ]]; then
    warn "CUDA-Installationsverzeichnis fuer ${ver} nicht gefunden - PATH nicht angepasst."
    return 0
  fi
  if [[ ! -e /usr/local/cuda || -L /usr/local/cuda ]]; then
    ln -sfn "$root" /usr/local/cuda
  fi
  if [[ -d /etc/profile.d ]]; then
    {
      printf '# CUDA Toolkit %s (NVIDIA-CUDA-Repository)\n' "$ver"
      printf 'if [ -d "%s/bin" ]; then\n' "$root"
      printf '  case ":$PATH:" in\n'
      printf '    *":%s/bin:"*) ;;\n' "$root"
      printf '    *) PATH="%s/bin:$PATH" ;;\n' "$root"
      printf '  esac\n'
      printf '  export PATH\n'
      printf 'fi\n'
      printf 'if [ -d "%s/lib64" ]; then\n' "$root"
      printf '  case ":${LD_LIBRARY_PATH:-}:" in\n'
      printf '    *":%s/lib64:"*) ;;\n' "$root"
      printf '    *) LD_LIBRARY_PATH="%s/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ;;\n' "$root"
      printf '  esac\n'
      printf '  export LD_LIBRARY_PATH\n'
      printf 'fi\n'
    } > /etc/profile.d/cuda.sh
    chmod 644 /etc/profile.d/cuda.sh
  fi
  if [[ -d /etc/ld.so.conf.d ]]; then
    printf '%s/lib64\n' "$root" > /etc/ld.so.conf.d/cuda.conf
    ldconfig || true
  fi
  ok "CUDA-Umgebung eingerichtet: ${root}/bin im PATH (/etc/profile.d/cuda.sh), /usr/local/cuda -> ${root}"
}

normalize_pci_bdf() {
  # Bus-ID von nvidia-smi ("00000000:3B:00.0") in die sysfs-Schreibweise ("0000:3b:00.0")
  local bdf="${1,,}"
  if [[ "$bdf" =~ ^([0-9a-f]+):([0-9a-f]+:[0-9a-f]+\.[0-9a-f]+)$ ]]; then
    printf '%04x:%s\n' "$((16#${BASH_REMATCH[1]}))" "${BASH_REMATCH[2]}"
  else
    printf '%s\n' "$bdf"
  fi
}

detect_nvidia_gpus() {
  # Ermittelt alle NVIDIA-GPUs samt Generation/Compute Capability.
  # Massgeblich ist der PCI-Bus: nvidia-smi listet nur GPUs, die der gerade geladene
  # Treiber unterstuetzt, und wuerde z. B. eine Pascal-Karte neben einer Turing-Karte
  # mit Treiber 620 verschweigen. nvidia-smi ergaenzt nur Name und Compute Capability.
  GPU_DESCRIPTIONS=()
  GPU_ARCHES=()
  GPU_COMPUTE_CAPS=()
  local dev vendor cls bdf desc name cc arch out bus include_vfio
  local -A smi_names=() smi_caps=()

  if command -v nvidia-smi >/dev/null 2>&1; then
    if out="$(nvidia-smi --query-gpu=pci.bus_id,compute_cap,name --format=csv,noheader,nounits 2>/dev/null)" && [[ -n "$out" ]]; then
      while IFS=, read -r bus cc name; do
        bus="$(normalize_pci_bdf "${bus//[[:space:]]/}")"
        [[ -n "$bus" ]] || continue
        smi_caps["$bus"]="${cc//[[:space:]]/}"
        smi_names["$bus"]="$(printf '%s' "$name" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      done <<< "$out"
    fi
  fi

  # An VMs durchgereichte GPUs (vfio-pci) braucht der Host-Treiber nicht zu unterstuetzen;
  # sie zaehlen nur, wenn es keine anderen NVIDIA-GPUs gibt.
  for include_vfio in 0 1; do
    for dev in /sys/bus/pci/devices/*; do
      [[ -r "$dev/vendor" ]] || continue
      vendor="$(cat "$dev/vendor" 2>/dev/null || true)"
      [[ "$vendor" == "0x10de" ]] || continue
      cls="$(cat "$dev/class" 2>/dev/null || true)"
      case "$cls" in
        0x03*) ;;
        *) continue ;;
      esac
      if (( include_vfio == 0 )) && [[ "$(basename "$(readlink "$dev/driver" 2>/dev/null || true)")" == "vfio-pci" ]]; then
        continue
      fi
      bdf="$(basename "$dev")"
      cc="${smi_caps[$bdf]:-}"
      desc="${smi_names[$bdf]:-}"
      arch="$(arch_from_compute_cap "$cc")"
      if [[ -z "$desc" ]] && command -v lspci >/dev/null 2>&1; then
        desc="$(lspci -s "$bdf" -nn 2>/dev/null | sed 's/^[^ ]* [^[]*\[[0-9a-fA-F]*\]: //' || true)"
        desc="${desc#NVIDIA Corporation }"
        desc="${desc% \[10de:*}"
      fi
      if [[ -z "$desc" ]]; then desc="NVIDIA GPU ${bdf}"; fi
      if [[ -z "$arch" ]]; then arch="$(arch_from_gpu_name "$desc")"; fi
      GPU_DESCRIPTIONS+=("$desc")
      GPU_ARCHES+=("${arch:-unknown}")
      GPU_COMPUTE_CAPS+=("$cc")
    done
    if [[ ${#GPU_ARCHES[@]} -gt 0 ]]; then break; fi
  done

  # Nur fuer Tests/Dokumentation: Generation per Umgebungsvariable ueberschreiben,
  # z. B. SYSINFO_TEST_GPU_ARCH="pascal" oder "turing,blackwell"
  if [[ -n "${SYSINFO_TEST_GPU_ARCH:-}" ]]; then
    GPU_ARCHES=()
    local overrides=() o
    IFS=',' read -r -a overrides <<< "$SYSINFO_TEST_GPU_ARCH"
    for o in "${overrides[@]}"; do
      o="$(printf '%s' "$o" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
      if [[ -n "$o" ]]; then GPU_ARCHES+=("$o"); fi
    done
  fi
}

list_driver_candidates() {
  # Gibt "branch package open(0|1)" fuer alle verfuegbaren nvidia-driver-<N>[-open] aus
  local pkg br op
  while read -r pkg _; do
    if [[ "$pkg" =~ ^nvidia-driver-([0-9]+)(-open)?$ ]]; then
      br="${BASH_REMATCH[1]}"
      op=0
      if [[ -n "${BASH_REMATCH[2]:-}" ]]; then op=1; fi
      printf '%s %s %s\n' "$br" "$pkg" "$op"
    fi
  done < <(apt-cache search --names-only '^nvidia-driver-[0-9]+(-open)?$' 2>/dev/null | sort)
}

select_driver_package() {
  # $1 = max. erlaubter Branch (9999 = unbegrenzt), $2 = Open-Module erlaubt (1/0),
  # $3 = empfohlenes Paket (optional), $4 = Open-Module erforderlich (1/0).
  # Gibt das passende Paket aus.
  local max_branch="$1" open_ok="$2" rec="${3:-}" open_required="${4:-0}"
  local br pkg op best_pkg="" best_branch=0 best_open=0 line
  local -a cands=()
  mapfile -t cands < <(list_driver_candidates)

  # 1) Empfohlenes Paket bevorzugen, wenn es zur GPU-Generation passt
  if [[ -n "$rec" ]]; then
    for line in "${cands[@]}"; do
      read -r br pkg op <<< "$line"
      if [[ "$pkg" == "$rec" ]] && (( br <= max_branch )) && { (( op == 0 )) || (( open_ok == 1 )); } \
         && { (( op == 1 )) || (( open_required == 0 )); }; then
        echo "$pkg"
        return 0
      fi
    done
  fi

  # 2) Sonst hoechster kompatibler Branch (bei gleichem Branch Open bevorzugen, falls erlaubt)
  for line in "${cands[@]}"; do
    read -r br pkg op <<< "$line"
    if (( br > max_branch )); then continue; fi
    if (( op == 1 )) && (( open_ok == 0 )); then continue; fi
    if (( op == 0 )) && (( open_required == 1 )); then continue; fi
    if (( best_branch == 0 )) || (( br > best_branch )) || { (( br == best_branch )) && (( op == 1 )) && (( best_open == 0 )); }; then
      best_pkg="$pkg"
      best_branch="$br"
      best_open="$op"
    fi
  done
  if [[ -n "$best_pkg" ]]; then echo "$best_pkg"; fi
  return 0
}

driver_branch_of() {
  if [[ "$1" =~ ^nvidia-driver-([0-9]+) ]]; then
    echo "${BASH_REMATCH[1]}"
  fi
}

secureboot_enabled() {
  # 0 = UEFI-Secure Boot ist aktiv (Test: SYSINFO_TEST_SECUREBOOT=1/0)
  if [[ -n "${SYSINFO_TEST_SECUREBOOT:-}" ]]; then
    [[ "$SYSINFO_TEST_SECUREBOOT" == "1" ]] && return 0
    return 1
  fi
  local f sb=""
  for f in /sys/firmware/efi/efivars/SecureBoot-*; do
    [[ -r "$f" ]] || continue
    sb="$(od -An -t u1 -N 5 "$f" 2>/dev/null | awk '{print $5}')"
    [[ "$sb" == "1" ]] && return 0
    [[ -n "$sb" ]] && return 1
  done
  if command -v mokutil >/dev/null 2>&1; then
    local out
    out="$(mokutil --sb-state 2>/dev/null || true)"
    if grep -qi 'SecureBoot enabled' <<< "$out"; then
      return 0
    fi
  fi
  return 1
}

nvidia_driver_flavour() {
  # $1 = Treiberpaket, $2 = Branch -> "580" bzw. "580-open" (Namensbestandteil der
  # vorgebauten Module: linux-modules-nvidia-<flavour>-<kernel-flavour>)
  if [[ "$1" == *-open ]]; then
    echo "${2}-open"
  else
    echo "${2}"
  fi
}

boot_target_kernel() {
  # Kernel, der nach dem naechsten Neustart laeuft: der neueste installierte. Nach einem
  # full-upgrade im selben Lauf ist das nicht mehr der laufende Kernel (uname -r).
  local f rel best=""
  for f in /boot/vmlinuz-*; do
    rel="${f#/boot/vmlinuz-}"
    [[ -d "/lib/modules/${rel}" ]] || continue
    if [[ -z "$best" ]] || ver_ge "$rel" "$best"; then best="$rel"; fi
  done
  printf '%s\n' "${best:-$(uname -r)}"
}

find_signed_nvidia_modules_meta() {
  # Sucht das Metapaket fuer vorgebaute, von Canonical signierte Kernelmodule
  # (z. B. linux-modules-nvidia-580-generic), das nvidia-dkms-<flavour> bereitstellt
  # und die Module fuer den Zielkernel ($2 = linux-modules-nvidia-<flavour>-<Kernel>)
  # enthaelt. Gibt nichts aus, wenn fuer den Kernel keine vorgebauten Module existieren.
  local flavour="$1" abi_pkg="$2"
  local pkg cand info
  local -a candidates=("linux-modules-nvidia-${flavour}-generic")
  LC_ALL=C apt-cache show "$abi_pkg" >/dev/null 2>&1 || return 0
  while read -r pkg _; do
    if [[ -n "$pkg" && "$pkg" != "linux-modules-nvidia-${flavour}-generic" && "$pkg" != "$abi_pkg" ]]; then
      candidates+=("$pkg")
    fi
  done < <(LC_ALL=C apt-cache search --names-only "^linux-modules-nvidia-${flavour}-" 2>/dev/null | LC_ALL=C sort)
  for pkg in "${candidates[@]}"; do
    [[ "$pkg" == "$abi_pkg" ]] && continue
    cand="$(LC_ALL=C apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ && !c {print $2; c=1}')"
    [[ -n "$cand" && "$cand" != "(none)" ]] || continue
    info="$(LC_ALL=C apt-cache show "${pkg}=${cand}" 2>/dev/null || true)"
    grep -qE "^Provides:.*nvidia-dkms-${flavour}([ ,(]|$)" <<< "$info" || continue
    grep -qE "^Depends:.*${abi_pkg}([ ,(]|$)" <<< "$info" || continue
    printf '%s\n' "$pkg"
    return 0
  done
  return 0
}

plan_nvidia_driver() {
  # Erkennt GPU-Generationen und waehlt die passende Treiberversion (DRIVER_PKG/DRIVER_BRANCH).
  detect_nvidia_gpus
  local i arch label desc cc mb

  if [[ ${#GPU_ARCHES[@]} -eq 0 ]]; then
    GPU_ARCHES=("unknown")
  fi
  info "NVIDIA-GPU-Erkennung:"
  for i in "${!GPU_ARCHES[@]}"; do
    arch="${GPU_ARCHES[$i]}"
    label="$(arch_label "$arch")"
    desc="${GPU_DESCRIPTIONS[$i]:-NVIDIA GPU}"
    cc="${GPU_COMPUTE_CAPS[$i]:-}"
    if [[ -n "$cc" ]]; then
      info "  GPU ${i}: ${desc} - Generation ${label} (Compute Capability ${cc})"
    else
      info "  GPU ${i}: ${desc} - Generation ${label}"
    fi
  done
  if [[ -n "${SYSINFO_TEST_GPU_ARCH:-}" ]]; then
    info "  Hinweis: GPU-Generation per SYSINFO_TEST_GPU_ARCH ueberschrieben (${SYSINFO_TEST_GPU_ARCH})"
  fi

  MAX_DRIVER_BRANCH=9999
  OPEN_OK=1
  OPEN_REQUIRED=0
  DRIVER_SKIP_REASON=""
  for arch in "${GPU_ARCHES[@]}"; do
    mb="$(arch_max_driver_major "$arch")"
    if (( mb < MAX_DRIVER_BRANCH )); then MAX_DRIVER_BRANCH=$mb; fi
    if ! arch_allows_open "$arch"; then OPEN_OK=0; fi
    if arch_requires_open "$arch"; then OPEN_REQUIRED=1; fi
  done

  local rec=""
  if command -v ubuntu-drivers >/dev/null 2>&1; then
    info "Empfohlene Treiber laut ubuntu-drivers:"
    ubuntu-drivers devices || true
    rec="$(ubuntu-drivers devices 2>/dev/null | awk '/recommended/ {print $3; exit}' || true)"
  fi

  DRIVER_PKG=""
  DRIVER_BRANCH=""
  if (( OPEN_REQUIRED == 1 )) && (( OPEN_OK == 0 )); then
    # Kein Treiber bedient alle Karten: nichts umstellen, statt eine davon lahmzulegen
    DRIVER_SKIP_REASON="Blackwell erfordert Open-Kernel-Module, mindestens eine aeltere GPU (vor Turing) unterstuetzt nur den proprietaeren Treiber - kein Treiber funktioniert mit allen eingebauten GPUs"
    warn "${DRIVER_SKIP_REASON}. Der vorhandene Treiber bleibt unveraendert."
    DRIVER_FLAVOUR=""
    SIGNED_MODULES_META=""
    return 0
  fi

  DRIVER_PKG="$(select_driver_package "$MAX_DRIVER_BRANCH" "$OPEN_OK" "$rec" "$OPEN_REQUIRED")"
  if [[ -n "$DRIVER_PKG" ]]; then
    DRIVER_BRANCH="$(driver_branch_of "$DRIVER_PKG")"
    if [[ -n "$rec" && "$DRIVER_PKG" == "$rec" ]]; then
      info "Treiberauswahl: ${DRIVER_PKG} (empfohlen und fuer alle erkannten GPUs geeignet)."
    else
      info "Treiberauswahl: ${DRIVER_PKG} (hoechste zur GPU-Generation passende Treiberversion; empfohlen war ${rec:-nicht ermittelbar})."
    fi
    if (( OPEN_OK == 0 )); then
      info "Open-Kernel-Module sind erst ab Turing verfuegbar - proprietaerer Treiber wird verwendet."
    fi
  else
    DRIVER_SKIP_REASON="keine zur GPU-Generation passende Treiberversion in den Paketquellen (max. zulaessiger Branch: ${MAX_DRIVER_BRANCH}; empfohlen war ${rec:-unbekannt})"
    warn "NVIDIA-Treiberinstallation wird uebersprungen: ${DRIVER_SKIP_REASON}."
  fi

  DRIVER_FLAVOUR=""
  SIGNED_MODULES_META=""
  if [[ -n "$DRIVER_PKG" && -n "$DRIVER_BRANCH" ]]; then
    DRIVER_FLAVOUR="$(nvidia_driver_flavour "$DRIVER_PKG" "$DRIVER_BRANCH")"
    TARGET_KERNEL="$(boot_target_kernel)"
    if [[ "$TARGET_KERNEL" != "$(uname -r)" ]]; then
      info "Nach dem Neustart laeuft Kernel ${TARGET_KERNEL} (derzeit $(uname -r)) - Kernelmodule werden dafuer ausgewaehlt."
    fi
    SIGNED_MODULES_META="$(find_signed_nvidia_modules_meta "$DRIVER_FLAVOUR" "linux-modules-nvidia-${DRIVER_FLAVOUR}-${TARGET_KERNEL}")"
    if [[ -n "$SIGNED_MODULES_META" ]]; then
      info "Kernelmodule: vorgebaut und von Canonical signiert (${SIGNED_MODULES_META} fuer Kernel ${TARGET_KERNEL}) - Secure-Boot-tauglich, kein DKMS erforderlich."
    elif secureboot_enabled; then
      warn "Secure Boot ist aktiv, aber fuer Kernel ${TARGET_KERNEL} gibt es keine vorgebauten signierten NVIDIA-Module - das DKMS-Modul wird mit einem lokalen MOK signiert und muss nach dem Neustart im MokManager bestaetigt werden."
    fi
  fi
}

plan_cuda_toolkit() {
  # Ermittelt fuer die erkannten GPU-Generationen das AKTUELLSTE kompatible
  # CUDA-Toolkit. Kandidaten sind das Ubuntu-Paket nvidia-cuda-toolkit und die
  # cuda-toolkit-<M>-<m> Pakete aus dem offiziellen NVIDIA-CUDA-Repository.
  # Geprueft wird gegen GPU-Generation, Treiber-Branch und aktive UMD-Version.
  # Setzt CUDA_TOOLKIT_OK (1/0), CUDA_VERSION, CUDA_TOOLKIT_PKG, CUDA_SOURCE,
  # CUDA_CAND und CUDA_SKIP_REASON.
  CUDA_TOOLKIT_OK=0
  CUDA_VERSION=""
  CUDA_TOOLKIT_PKG=""
  CUDA_SOURCE=""
  CUDA_CAND=""
  CUDA_SKIP_REASON=""

  # Maximal vom aktiven Treiber unterstuetzte CUDA-Version (falls Treiber laeuft)
  local umd=""
  if command -v nvidia-smi >/dev/null 2>&1; then
    umd="$(nvidia-smi 2>/dev/null | sed -n 's/.*CUDA UMD Version:[[:space:]]*\([0-9.]*\).*/\1/p' | head -n1 || true)"
  fi

  # Kandidaten sammeln: "version source package"
  local -a cands=()
  local ubuntu_cand="" ubuntu_ver="" ver pkg
  ubuntu_cand="$(LC_ALL=C apt-cache policy nvidia-cuda-toolkit 2>/dev/null | awk '/Candidate:/ {print $2; exit}' || true)"
  if [[ -n "$ubuntu_cand" && "$ubuntu_cand" != "(none)" ]]; then
    ubuntu_ver="$(printf '%s' "$ubuntu_cand" | grep -oE '^[0-9]+\.[0-9]+' || true)"
    if [[ -n "$ubuntu_ver" ]]; then
      cands+=("${ubuntu_ver} ubuntu nvidia-cuda-toolkit")
    fi
  fi

  local repo_candidates=""
  repo_candidates="$(list_nvidia_repo_cuda_toolkits || true)"
  if [[ -n "$repo_candidates" ]]; then
    while read -r ver pkg; do
      if [[ -n "$ver" && -n "$pkg" ]]; then
        cands+=("${ver} nvidia-repo ${pkg}")
      fi
    done <<< "$repo_candidates"
  fi

  if [[ ${#cands[@]} -eq 0 ]]; then
    CUDA_SKIP_REASON="Keine CUDA-Toolkit-Pakete in Ubuntu- oder NVIDIA-Paketquellen gefunden"
    return 0
  fi

  # Hoechste kompatible Version gewinnt (Versionen absteigend sortiert)
  local line rest src min_drv ok arch best_ver="" best_pkg="" best_src=""
  while read -r line; do
    [[ -n "$line" ]] || continue
    ver="${line%% *}"
    rest="${line#* }"
    src="${rest%% *}"
    pkg="${rest#* }"
    [[ -n "$ver" && -n "$pkg" ]] || continue

    # 1) Unterstuetzung aller erkannten GPU-Generationen
    ok=1
    for arch in "${GPU_ARCHES[@]}"; do
      if ! arch_cuda_ok "$arch" "$ver"; then ok=0; fi
    done
    if (( ok == 0 )); then continue; fi

    # 2) Treiber-Anforderung des Toolkits
    if [[ -z "${DRIVER_BRANCH:-}" ]]; then continue; fi
    min_drv="$(cuda_min_driver_major "$ver")"
    if (( DRIVER_BRANCH < min_drv )); then continue; fi

    # 3) Aktive UMD-Version des Treibers
    if [[ -n "$umd" ]] && ! ver_ge "$umd" "$ver"; then continue; fi

    best_ver="$ver"
    best_pkg="$pkg"
    best_src="$src"
    break
  done < <(printf '%s\n' "${cands[@]}" | sort -k1,1Vr)

  if [[ -n "$best_ver" ]]; then
    CUDA_VERSION="$best_ver"
    CUDA_TOOLKIT_PKG="$best_pkg"
    CUDA_SOURCE="$best_src"
    if [[ "$best_src" == "nvidia-repo" ]]; then
      CUDA_CAND="${best_pkg} (NVIDIA-Repo)"
    else
      CUDA_CAND="$ubuntu_cand"
    fi
    CUDA_TOOLKIT_OK=1
  else
    local arch_names="" avail=""
    for arch in "${GPU_ARCHES[@]}"; do arch_names+="${arch_names:+/}$(arch_label "$arch")"; done
    avail="$(printf '%s\n' "${cands[@]}" | awk '{print $1}' | sort -uV | paste -sd/ -)"
    CUDA_SKIP_REASON="Kein CUDA-Toolkit ist mit allen GPUs (${arch_names}) und Treiber Branch ${DRIVER_BRANCH:-?} kompatibel (Blackwell >= 12.8, Pascal/Volta <= 12.x, aktive UMD ${umd:-unbekannt}; verfuegbar: ${avail})"
  fi
  return 0
}

print_nvidia_plan() {
  if [[ -n "$DRIVER_PKG" ]]; then
    ok "Treiber: ${DRIVER_PKG} (Branch ${DRIVER_BRANCH})"
    if [[ -n "$SIGNED_MODULES_META" ]]; then
      ok "Kernelmodule: ${SIGNED_MODULES_META} (vorgebaut, Canonical-signiert, Secure-Boot-tauglich; kein DKMS)"
    elif secureboot_enabled; then
      warn "Kernelmodule: keine vorgebauten signierten Module fuer Kernel ${TARGET_KERNEL} - DKMS-Modul benoetigt MOK-Enrollment (Secure Boot aktiv)"
    fi
  else
    warn "Treiber: Installation uebersprungen - ${DRIVER_SKIP_REASON}"
  fi
  if [[ $CUDA_TOOLKIT_OK -eq 1 ]]; then
    if [[ "$CUDA_SOURCE" == "nvidia-repo" ]]; then
      ok "CUDA-Toolkit: ${CUDA_VERSION} (${CUDA_TOOLKIT_PKG} aus dem NVIDIA-CUDA-Repository) - kompatibel"
    else
      ok "CUDA-Toolkit: ${CUDA_VERSION} (nvidia-cuda-toolkit ${CUDA_CAND}) - kompatibel"
    fi
  else
    warn "CUDA-Toolkit: Installation uebersprungen - ${CUDA_SKIP_REASON}"
  fi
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

if [[ $OPT_DRY_RUN -eq 1 ]]; then
  info "Dry-Run: es werden keine Systemaenderungen vorgenommen."
  if [[ $NVIDIA_PRESENT -eq 1 ]]; then
    if command -v apt-get >/dev/null 2>&1; then
      info "Paketlisten werden fuer die Ermittlung aktualisiert ..."
      apt_update || warn "apt-get update fehlgeschlagen - verwende vorhandene Paketlisten."
    fi
    plan_nvidia_driver
    plan_cuda_toolkit
    printf '\n'
    print_nvidia_plan
  else
    info "Keine NVIDIA-Grafikkarte erkannt - nichts zu planen."
  fi
  info "Dry-Run beendet - keine Aenderungen vorgenommen."
  exit 0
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
PKGS=(linux-firmware fwupd nvtop pciutils dmidecode smartmontools curl ca-certificates)
if apt-cache show ubuntu-drivers-common >/dev/null 2>&1; then
  PKGS+=(ubuntu-drivers-common)
fi
if grep -qi 'GenuineIntel' /proc/cpuinfo 2>/dev/null && apt-cache show intel-microcode >/dev/null 2>&1; then
  PKGS+=(intel-microcode)
fi
apt_install "${PKGS[@]}"
ok "Pakete installiert: ${PKGS[*]}"

if [[ $NVIDIA_PRESENT -eq 1 ]]; then
  plan_nvidia_driver

  if [[ -n "$DRIVER_PKG" ]]; then
    if [[ -n "$SIGNED_MODULES_META" ]]; then
      info "NVIDIA-Treiber wird mit vorgebauten, signierten Kernelmodulen installiert: ${DRIVER_PKG} + ${SIGNED_MODULES_META} ..."
      # Beide in einem apt-Aufruf: das Metapaket stellt nvidia-dkms-<Branch> bereit,
      # daher wird das echte DKMS-Paket (Module nur mit lokalem MOK signiert, unter
      # Secure Boot ohne Enrollment abgelehnt) gar nicht erst installiert.
      DRIVER_INSTALL_PKGS=("$DRIVER_PKG" "$SIGNED_MODULES_META")
      if [[ "$TARGET_KERNEL" != "$(uname -r)" ]]; then
        # Module zusaetzlich fuer den noch laufenden Kernel, sofern dessen Paket zur
        # Treiberversion passt (aeltere ABI-Pakete sind an eine Version gebunden).
        RUNNING_MODULES_PKG="linux-modules-nvidia-${DRIVER_FLAVOUR}-$(uname -r)"
        if apt-get -s "${APT_OPTS[@]}" install "${DRIVER_INSTALL_PKGS[@]}" "$RUNNING_MODULES_PKG" >/dev/null 2>&1; then
          DRIVER_INSTALL_PKGS+=("$RUNNING_MODULES_PKG")
        fi
      fi
      apt_install "${DRIVER_INSTALL_PKGS[@]}"
      DKMS_PKG="nvidia-dkms-${DRIVER_FLAVOUR}"
      if [[ "$(dpkg-query -W -f='${Status}' "$DKMS_PKG" 2>/dev/null || true)" == "install ok installed" ]]; then
        # DKMS-Module liegen in updates/dkms und verdecken die signierten Module
        info "DKMS-Paket ${DKMS_PKG} wird entfernt, damit die vorgebauten signierten Module aktiv werden ..."
        apt-get "${APT_OPTS[@]}" remove "$DKMS_PKG"
      fi
      ok "NVIDIA-Treiber installiert: ${DRIVER_PKG} (Branch ${DRIVER_BRANCH}, Kernelmodule ${SIGNED_MODULES_META})"
    else
      info "NVIDIA-Treiber wird installiert: ${DRIVER_PKG} ..."
      apt_install "$DRIVER_PKG"
      ok "NVIDIA-Treiber installiert: ${DRIVER_PKG} (Branch ${DRIVER_BRANCH})"
    fi
  else
    warn "NVIDIA-Treiberinstallation uebersprungen (${DRIVER_SKIP_REASON})."
  fi

  plan_cuda_toolkit
  if [[ $CUDA_TOOLKIT_OK -eq 1 ]]; then
    if [[ "$CUDA_SOURCE" == "nvidia-repo" ]]; then
      info "CUDA-Toolkit ${CUDA_VERSION} wird aus dem NVIDIA-CUDA-Repository installiert (${CUDA_TOOLKIT_PKG}) ..."
      if ! ensure_nvidia_cuda_repo; then
        warn "NVIDIA-CUDA-Repository konnte nicht eingerichtet werden - CUDA-Toolkit ${CUDA_VERSION} wird uebersprungen."
      elif ! apt_install "$CUDA_TOOLKIT_PKG"; then
        warn "CUDA-Toolkit ${CUDA_VERSION} konnte nicht installiert werden (z. B. zu wenig Speicherplatz) - wird uebersprungen."
      else
        provision_nvidia_cuda_env "$CUDA_VERSION"
        # Aelteres Ubuntu-Toolkit entfernen, damit keine konkurrierende nvcc-Version bleibt
        UBUNTU_OLD_STATUS="$(dpkg-query -W -f='${Status} ${Version}\n' nvidia-cuda-toolkit 2>/dev/null || true)"
        if [[ "$UBUNTU_OLD_STATUS" == "install ok installed"* ]]; then
          UBUNTU_OLD_VER="${UBUNTU_OLD_STATUS##* }"
          if ! ver_ge "$UBUNTU_OLD_VER" "$CUDA_VERSION"; then
            info "Aelteres Ubuntu-CUDA-Toolkit (${UBUNTU_OLD_VER}) wird entfernt ..."
            best_effort "Entfernen von nvidia-cuda-toolkit" apt-get "${APT_OPTS[@]}" remove nvidia-cuda-toolkit
            best_effort "Aufraeumen alter CUDA-Pakete" apt-get "${APT_OPTS[@]}" autoremove
          fi
        fi
        CUDA_INSTALLED="$(detect_installed_cuda_version || true)"
        ok "CUDA-Toolkit installiert: ${CUDA_INSTALLED:-${CUDA_VERSION:-unbekannt}}"
      fi
    else
      info "CUDA-Toolkit ${CUDA_VERSION} wird installiert (nvidia-cuda-toolkit ${CUDA_CAND}) ..."
      if apt_install nvidia-cuda-toolkit; then
        CUDA_INSTALLED="$(detect_installed_cuda_version || true)"
        ok "CUDA-Toolkit installiert: ${CUDA_INSTALLED:-${CUDA_VERSION:-unbekannt}}"
      else
        warn "CUDA-Toolkit ${CUDA_VERSION} konnte nicht installiert werden (z. B. zu wenig Speicherplatz) - wird uebersprungen."
      fi
    fi
  else
    warn "CUDA-Toolkit wird nicht installiert: ${CUDA_SKIP_REASON}."
  fi

  # Abfrageform nutzen: ein blosses "nvidia-smi" kann trotz funktionierendem Treiber
  # mit Exit-Code 14 enden (z. B. "WARNING: infoROM is corrupted"), die Query liefert 0.
  if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi --query-gpu=name,driver_version --format=csv,noheader >/dev/null 2>&1; then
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

Other tools can extend the dashboard without modifying this file: they start a
wrapper via a systemd drop-in that loads this module and post-processes
build_content()/build_view(). The signatures of these two functions and the
returned mapping ({"box": ..., "full": ...} with cursor positioning) are
therefore kept stable across updates.
"""

import datetime
import glob
import json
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
KERNEL_CHECK_STATE = "/var/lib/sysinfo/kernel-check.json"

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
CURSOR_RE = re.compile(r"\x1b\[(\d+);(\d+)H")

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
C_ORANGE = "\x1b[33m"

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
    """Return aggregate (total, idle) and per-CPU {cpu_id: (total, idle)} times.

    guest/guest_nice (fields 9 and 10) are already included in user/nice and must
    not be added again, otherwise the load of KVM hosts is overestimated.
    """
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
                agg = (sum(vals[:8]), idle)
            else:
                try:
                    per_cpu[int(parts[0][3:])] = (sum(vals[:8]), idle)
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


def read_rapl_packages():
    """Read RAPL package energy counters: {key: {"name", "energy", "max"}} in µJ.

    The same package may be exposed by several interfaces (intel-rapl:0 via MSR,
    intel-rapl-mmio:0 via MMIO). Every package is only counted once, MSR preferred.
    """
    base = "/sys/class/powercap"
    packages = {}
    try:
        entries = sorted(os.listdir(base),
                         key=lambda e: (not e.startswith("intel-rapl:"), e))
    except OSError:
        return packages
    seen_names = set()
    for entry in entries:
        if not entry.startswith("intel-rapl") or entry.count(":") != 1:
            continue
        path = os.path.join(base, entry)
        try:
            with open(os.path.join(path, "name"), "r", encoding="ascii") as f:
                name = f.read().strip()
            if not name.startswith("package") or name in seen_names:
                continue
            with open(os.path.join(path, "energy_uj"), "r", encoding="ascii") as f:
                energy = int(f.read().strip())
        except (OSError, ValueError):
            continue
        try:
            with open(os.path.join(path, "max_energy_range_uj"), "r", encoding="ascii") as f:
                max_energy = int(f.read().strip())
        except (OSError, ValueError):
            max_energy = None
        seen_names.add(name)
        packages[entry] = {"name": name, "energy": energy, "max": max_energy}
    return packages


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
    """Maximum possible PCIe link from sysfs.

    The GPU's own max_link_* attributes only describe its capability (e.g. x16)
    even when it is plugged into a x4 slot.  The usable link is limited by the
    weakest component in the path, so take the minimum over the GPU and all
    upstream PCIe bridges/root ports.
    """
    if not bus_id:
        return None
    # nvidia-smi prints "00000000:3B:00.0", sysfs uses "0000:3b:00.0"
    dev_name = bus_id.strip().lower()
    domain_m = re.match(r"^([0-9a-f]+):([0-9a-f]+:[0-9a-f]+\.[0-9a-f]+)$", dev_name)
    if domain_m:
        dev_name = f"{int(domain_m.group(1), 16):04x}:{domain_m.group(2)}"
    path = os.path.realpath(f"/sys/bus/pci/devices/{dev_name}")
    if not os.path.isdir(path):
        return None
    devices_root = os.path.realpath("/sys/devices")
    gen = None
    width = None
    cur = path
    while cur == devices_root or cur.startswith(devices_root + os.sep):
        try:
            with open(os.path.join(cur, "max_link_speed"), "r", encoding="ascii") as f:
                speed = f.read().strip()
            match = re.match(r"([0-9.]+)\s*GT/s", speed)
            cur_gen = PCIE_GEN_BY_RATE.get(match.group(1)) if match else None
            if cur_gen and (gen is None or cur_gen < gen):
                gen = cur_gen
        except OSError:
            pass
        try:
            with open(os.path.join(cur, "max_link_width"), "r", encoding="ascii") as f:
                cur_width = int(f.read().strip())
            if cur_width > 0 and (width is None or cur_width < width):
                width = cur_width
        except (OSError, ValueError):
            pass
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    if gen and width:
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
    lines = []
    for extra in (",pci.bus_id,pcie.link.gen.max,pcie.link.width.max,power.draw",
                  ",pci.bus_id,pcie.link.gen.max,pcie.link.width.max",
                  ""):
        fields = base + extra
        expected = len(fields.split(","))
        lines = query(fields)
        if lines and all(len(ln.split(",")) >= expected for ln in lines):
            break
        lines = []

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
        power = None
        bus_id = ""
        if len(parts) >= 9:
            bus_id = parts[6]
        if len(parts) >= 10:
            power = num(parts[9])
        pcie = read_pcie_link_from_sysfs(bus_id)
        if not pcie and len(parts) >= 9:
            pcie = pcie_link_text(parts[7], parts[8])
        gpus.append({
            "name": name,
            "util": num(parts[1]),
            "mem_used": num(parts[2]),
            "mem_total": num(parts[3]),
            "temp": num(parts[4]),
            "driver": parts[5],
            "pcie": pcie,
            "power": power,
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


def read_uptime():
    """System uptime in seconds from /proc/uptime, or None."""
    try:
        with open("/proc/uptime", "r", encoding="ascii") as f:
            return float(f.read().split()[0])
    except (OSError, ValueError, IndexError):
        return None


def kernel_release_tuple(release):
    match = re.match(r"^(\d+)\.(\d+)\.(\d+)-(\d+)", release or "")
    if not match:
        return None
    return tuple(int(x) for x in match.groups())


def read_kernel_newer(running):
    """True when the daily kernel check found a newer kernel than the running one."""
    try:
        with open(KERNEL_CHECK_STATE, "r", encoding="utf-8") as f:
            state = json.load(f)
    except (OSError, ValueError):
        return False
    newest = kernel_release_tuple(state.get("newest"))
    current = kernel_release_tuple(running)
    return bool(newest and current and newest > current)


def fmt_uptime(seconds):
    if seconds is None:
        return "n/a"
    total = int(seconds)
    days, rem = divmod(total, 86400)
    hours, rem = divmod(rem, 3600)
    minutes, secs = divmod(rem, 60)
    if days:
        day_txt = f"{days} Tag" if days == 1 else f"{days} Tage"
        return f"{day_txt} · {hours} Std. · {minutes} Min."
    if hours:
        return f"{hours} Std. · {minutes} Min."
    if minutes:
        return f"{minutes} Min. · {secs} s"
    return f"{secs} s"


def read_ipv4_address(iface):
    """Primary IPv4 address of an interface (SIOCGIFADDR, fallback to `ip`)."""
    try:
        import fcntl
        import struct
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            req = struct.pack("256s", iface[:15].encode("utf-8"))
            res = fcntl.ioctl(sock.fileno(), 0x8915, req)
        return socket.inet_ntoa(res[20:24])
    except Exception:
        pass
    try:
        res = subprocess.run(
            ["ip", "-4", "-o", "addr", "show", "dev", iface],
            capture_output=True, text=True, timeout=3)
        match = re.search(r"inet (\d+\.\d+\.\d+\.\d+)", res.stdout or "")
        if match:
            return match.group(1)
    except Exception:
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


def fmt_watts(watts):
    if watts is None:
        return "n/a"
    if watts >= 100.0:
        return f"{watts:.0f} W"
    return f"{de(watts)} W"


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


# ATA attribute IDs that indicate reliability problems when their raw value is non-zero.
# 188 (command timeout) and 199 (CRC errors) are left out on purpose: some vendors pack
# several counters into the raw value of 188, and both keep old, harmless events forever.
# They still count once the drive itself reports them via when_failed.
SMART_CRITICAL_ATA_IDS = {5, 10, 183, 184, 187, 196, 197, 198, 201}


def root_block_devices():
    """Physical disks (e.g. ["sda", "sdb"]) backing the root filesystem.

    Stacked devices (LVM, LUKS, md RAID) are resolved through all of their slaves.
    """
    try:
        st = os.stat("/")
    except OSError:
        return []
    disks = []
    seen = set()
    pending = [f"/sys/dev/block/{os.major(st.st_dev)}:{os.minor(st.st_dev)}"]
    while pending:
        cur = os.path.realpath(pending.pop(0))
        if cur in seen:
            continue
        seen.add(cur)
        slaves_dir = os.path.join(cur, "slaves")
        try:
            slaves = sorted(os.listdir(slaves_dir)) if os.path.isdir(slaves_dir) else []
        except OSError:
            slaves = []
        if slaves:
            pending.extend(os.path.join(slaves_dir, name) for name in slaves)
            continue
        if os.path.exists(os.path.join(cur, "partition")):
            cur = os.path.dirname(cur)
        base = os.path.basename(cur)
        if base and base not in disks:
            disks.append(base)
    return disks


def evaluate_smart(data):
    """Classify SMART data from smartctl JSON as 'ok', 'warn' or 'fail' (or None)."""
    if not isinstance(data, dict):
        return None
    passed = None
    status = data.get("smart_status")
    if isinstance(status, dict) and "passed" in status:
        passed = bool(status.get("passed"))
    if passed is False:
        return "fail"

    warn = False
    nvme = data.get("nvme_smart_health_information_log")
    if isinstance(nvme, dict):
        if nvme.get("critical_warning", 0):
            warn = True
        if nvme.get("media_errors", 0):
            warn = True
        pct = nvme.get("percentage_used")
        if isinstance(pct, (int, float)) and pct >= 90:
            warn = True
        spare = nvme.get("available_spare")
        if isinstance(spare, (int, float)) and spare <= 10:
            warn = True

    ata = data.get("ata_smart_attributes")
    if isinstance(ata, dict):
        for attr in ata.get("table") or []:
            if not isinstance(attr, dict):
                continue
            if attr.get("when_failed"):
                warn = True
            if attr.get("id") in SMART_CRITICAL_ATA_IDS:
                raw = attr.get("raw")
                raw_val = raw.get("value", 0) if isinstance(raw, dict) else raw
                if isinstance(raw_val, (int, float)) and raw_val > 0:
                    warn = True

    if passed is True or isinstance(nvme, dict) or isinstance(ata, dict):
        return "warn" if warn else "ok"
    return None


def read_disk_smart(smartctl, dev):
    """SMART state of a single disk: 'ok'/'warn'/'fail', or None if unavailable."""
    try:
        res = subprocess.run([smartctl, "-j", "-H", "-A", f"/dev/{dev}"],
                             capture_output=True, text=True, timeout=4)
    except Exception:
        return None
    out = (res.stdout or "").strip()
    if not out:
        return None
    try:
        data = json.loads(out)
    except ValueError:
        return None
    return evaluate_smart(data)


def read_smart_status():
    """Worst SMART state of all disks backing the root filesystem.

    'ok' is only returned when every disk was checked; a disk without SMART data
    yields None unless another one already reports a problem.
    """
    devs = root_block_devices()
    if not devs:
        return None
    smartctl = shutil.which("smartctl")
    if not smartctl:
        for cand in ("/usr/sbin/smartctl", "/sbin/smartctl"):
            if os.path.exists(cand):
                smartctl = cand
                break
    if not smartctl:
        return None
    states = [read_disk_smart(smartctl, dev) for dev in devs]
    for state in ("fail", "warn", None):
        if state in states:
            return state
    return "ok"


def detect_cuda_toolkit():
    """Return the newest installed CUDA toolkit version (e.g. "13.5") or None."""
    candidates = []
    nvcc = shutil.which("nvcc")
    if nvcc:
        candidates.append(nvcc)
    candidates.append("/usr/local/cuda/bin/nvcc")
    for path in sorted(glob.glob("/usr/local/cuda-*/bin/nvcc"), reverse=True):
        candidates.append(path)
    versions = []
    for path in candidates:
        try:
            res = subprocess.run([path, "--version"], capture_output=True, text=True, timeout=3)
        except Exception:
            continue
        match = re.search(r"release\s+(\d+\.\d+)", (res.stdout or "") + " " + (res.stderr or ""))
        if match:
            versions.append(match.group(1))
    if versions:
        def _ver_key(v):
            try:
                return tuple(int(x) for x in v.split("."))
            except ValueError:
                return (0,)
        return max(versions, key=_ver_key)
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
        self.static["kernel"] = os.uname().release
        self.static["hostname"] = socket.gethostname()
        self.static["prompt"] = f"{self.static['hostname']} login: "
        self.static["cuda"] = detect_cuda_toolkit()
        self.static["ram_modules"] = read_ram_modules()
        self.static["mem_total_gib"] = read_mem()["ram_total"]
        self.net_iface = None  # re-evaluated on every sample, see read_network()
        self.prev_net = None
        self.prev_net_time = None
        self.prev_rapl = read_rapl_packages()
        self.prev_rapl_time = time.monotonic()
        self.smart_status = None
        self.smart_time = None

    def read_network(self):
        # The default route may appear only after the service has started (DHCP) or
        # move to another NIC later, so never pin the interface.
        iface = default_network_interface()
        if iface != self.net_iface:
            self.net_iface = iface
            self.prev_net = None
            self.prev_net_time = None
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
            "ip": read_ipv4_address(self.net_iface),
            "speed_mbps": read_link_speed(self.net_iface),
            "rx_rate": rx_rate,
            "tx_rate": tx_rate,
        }

    def read_smart_cached(self):
        """SMART status is cached for 30 s; it rarely changes between refreshes."""
        now = time.monotonic()
        if self.smart_time is None or now - self.smart_time >= 30.0:
            self.smart_status = read_smart_status()
            self.smart_time = now
        return self.smart_status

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

        rapl = read_rapl_packages()
        now_mono = time.monotonic()
        cpu_power = None
        power_by_socket = {}
        elapsed = now_mono - self.prev_rapl_time
        if rapl and self.prev_rapl and elapsed > 0:
            total_w = 0.0
            for key, cur in rapl.items():
                prev = self.prev_rapl.get(key)
                if prev is None:
                    continue
                delta = cur["energy"] - prev["energy"]
                if delta < 0:
                    wrap = cur["max"] or prev["max"]
                    if wrap:
                        delta += wrap
                if delta < 0:
                    continue
                watts = delta / 1_000_000.0 / elapsed
                total_w += watts
                # "package-0", or "package-0-die-1" on multi-die packages
                pkg_m = re.match(r"package-(\d+)(?:-die-\d+)?$", cur["name"])
                if pkg_m:
                    pkg_id = int(pkg_m.group(1))
                    power_by_socket[pkg_id] = power_by_socket.get(pkg_id, 0.0) + watts
            if power_by_socket:
                cpu_power = total_w
        self.prev_rapl = rapl
        self.prev_rapl_time = now_mono
        for sock in cpu_sockets:
            sock["power"] = power_by_socket.get(sock["id"])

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
        m = {"cpu_pct": cpu_pct, "time": stamp, "cpu_sockets": cpu_sockets,
             "cpu_power": cpu_power}
        m.update(read_mem())
        m["gpus"] = read_gpus()
        m["cpu_temps"] = read_cpu_temps()
        m["disk"] = read_disk("/")
        m["smart"] = self.read_smart_cached()
        m["net"] = self.read_network()
        m["uptime"] = read_uptime()
        m["kernel_newer"] = read_kernel_newer(self.static.get("kernel", ""))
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

    power_txt = fmt_watts(gpu.get("power"))
    fixed = 13 + len(util_txt) + len(vram_txt) + len(temp_txt) + len(power_txt) + 3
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
        (power_txt, C_VALUE),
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
    """Return the dashboard rows as styled token lists (extension API, stable)."""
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

    kernel_tokens = [(st.get("kernel") or "n/a", C_VALUE)]
    if m.get("kernel_newer"):
        kernel_tokens.append(("▲", C_ORANGE))
    add_row(out, "Kernel", kernel_tokens, text_width)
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
    cpu_pct_text += f" · {fmt_watts(m.get('cpu_power'))}"
    add_bar_row(out, "CPU-Auslastung", m["cpu_pct"], cpu_pct_text, text_width, bar_width)
    cpu_sockets = m.get("cpu_sockets") or []
    if multi_socket and len(cpu_sockets) > 1:
        for sock in cpu_sockets:
            sock_text = f"{de(sock['pct'])} % · {fmt_watts(sock.get('power'))}"
            add_bar_row(out, f"Sockel {sock['id']}", sock["pct"], sock_text, text_width, bar_width)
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
            gpu_util_text = f"{de(gpu['util'])} % · {fmt_watts(gpu.get('power'))}"
            add_bar_row(out, "GPU-Auslastung", gpu["util"], gpu_util_text, text_width, bar_width)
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
    smart = m.get("smart")
    if smart == "ok":
        smart_tokens = [("SMART OK", C_GOOD)]
    elif smart == "warn":
        smart_tokens = [("SMART Warnung", C_WARN)]
    elif smart == "fail":
        smart_tokens = [("SMART Fehler", C_BAD)]
    else:
        smart_tokens = [("SMART n/a", C_DIM)]
    add_row(out, "SSD (/)", [
        (f"{de(free_gib)} GiB", dcol),
        ("frei", C_VALUE),
        ("von", C_VALUE),
        (f"{de(total_gib)} GiB", C_VALUE),
        ("·", C_DIM),
        (f"{de(free_pct)} % frei", dcol),
        ("·", C_DIM),
    ] + smart_tokens, text_width)
    blank()

    net = m.get("net")
    if net:
        speed_mbps = net.get("speed_mbps")
        capacity_bps = (speed_mbps * 1_000_000.0 / 8.0) if speed_mbps else None
        net_tokens = [(net["iface"], C_VALUE)]
        if net.get("ip"):
            net_tokens += [("·", C_DIM), (net["ip"], C_VALUE)]
        add_row(out, "Netzwerk", net_tokens + [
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
    add_row(out, "Laufzeit", plain_tokens(fmt_uptime(m.get("uptime")), C_VALUE), text_width)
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

    Returns {"box": cursor-addressed dashboard frame, "full": complete screen
    paint (or None)}. Wrappers of other installers rely on this shape and on
    the separator/prompt cursor positions, so keep it stable.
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


def box_layout(view):
    """Cursor positions used by the box; they change when the box grows or shrinks."""
    return tuple(CURSOR_RE.findall(view["box"]))


def overlay_frame(full_text, prompt, rows):
    """Turn a full screen paint into one that leaves the login prompt rows untouched.

    Only the dashboard region above the separator is cleared, and the prompt is not
    printed again, so a partially typed username stays intact.
    """
    clear_all = "\x1b[2J\x1b[H"
    if full_text.startswith(clear_all):
        full_text = full_text[len(clear_all):]
    tail = f"\x1b[{rows - 1};1H" + prompt
    if full_text.endswith(tail):
        full_text = full_text[:-len(tail)]
    clear_rows = "".join(f"\x1b[{row};1H\x1b[2K" for row in range(1, rows - 2))
    return C_RESET + clear_rows + full_text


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
        self.getty_pid = 0   # MainPID of getty@tty1 as seen by the main loop
        self.layout = None   # box layout currently on screen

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

    def phase_is(self, *phases):
        """Re-check the getty phase right before writing to the tty.

        Collecting the samples can take seconds (nvidia-smi, smartctl). A user may
        have logged in meanwhile, and a session must never be painted over.
        """
        return getty_phase(self.getty_pid, "active") in phases

    def paint_boot(self):
        rows, cols = self.tty_size()
        m = self.collector.sample()
        view = build_view(m, self.collector.static, rows, cols, full=True, boot=True)
        if not self.write("\x1b[?25l" + view["full"] + "\x1b[?25h"):
            return False
        self.layout = box_layout(view)
        return True

    def repaint_with_prompt(self):
        rows, cols = self.tty_size()
        m = self.collector.sample()
        view = build_view(m, self.collector.static, rows, cols, full=True, boot=False)
        if not self.phase_is("prompt"):
            return False
        if not self.write("\x1b[?25l" + view["full"] + "\x1b[?25h"):
            return False
        self.layout = box_layout(view)
        return True

    def refresh_live(self):
        rows, cols = self.tty_size()
        m = self.collector.sample()
        static = self.collector.static
        view = build_view(m, static, rows, cols, full=False)
        frame = view["box"]
        layout = box_layout(view)
        if self.layout is not None and layout != self.layout:
            # The box changed its size or position (a row wraps now, or no longer
            # does): remove the remains of the previous frame as well.
            view = build_view(m, static, rows, cols, full=True, boot=False)
            frame = overlay_frame(view["full"], static["prompt"], rows)
        if not self.phase_is("prompt", "auth"):
            return False
        if not self.write("\x1b[?25l\x1b7" + frame + "\x1b8\x1b[?25h"):
            return False
        self.layout = layout
        return True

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
            self.getty_pid = prompt_pid
            ok = self.repaint_with_prompt()
            self.last_pid = prompt_pid
            self.need_repaint = not ok
        else:
            pid, unit_state = getty_info()
            if getty_phase(pid, unit_state) == "wait":
                boot_ok = self.paint_boot()
                self.last_pid = None
                self.need_repaint = not boot_ok
            else:
                # Somebody is logged in (or logging in) on tty1, e.g. because the
                # service was restarted: leave the screen alone until the next prompt.
                self.active = False
                self.last_pid = pid
                self.need_repaint = True
        next_tick = time.monotonic() + REFRESH

        while not self.stop:
            pid, unit_state = getty_info()
            phase = getty_phase(pid, unit_state)
            self.getty_pid = pid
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
    variant="worst" : worst case - two 32-core CPUs and four NVIDIA RTX A5000
    """
    hostname = "gpu-workstation"
    cpu_model = "Intel(R) Xeon(R) E-2274G CPU @ 4.00GHz"
    static = {
        "model": cpu_model,
        "cores": 4,
        "threads": 8,
        "codename": "Coffee Lake",
        "sockets": [{"id": 0, "model": cpu_model, "cores": 4, "threads": 8}],
        "kernel": "7.0.0-56-generic",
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
             "mem_total": 8192.0, "temp": 47.0, "driver": "620.73.04", "pcie": "PCIe 3.0 x16", "power": 48.7},
            {"name": "NVIDIA Quadro P620", "util": 4.0, "mem_used": 307.0,
             "mem_total": 2048.0, "temp": 35.0, "driver": "620.73.04", "pcie": "PCIe 3.0 x8", "power": 12.4},
        ]
    else:
        gpus = [
            {"name": "NVIDIA RTX A5000", "util": 47.2, "mem_used": 5120.0,
             "mem_total": 24576.0, "temp": 52.0, "driver": "620.73.04", "pcie": "PCIe 4.0 x16", "power": 118.6},
            {"name": "NVIDIA RTX A5000", "util": 8.6, "mem_used": 1536.0,
             "mem_total": 24576.0, "temp": 39.0, "driver": "620.73.04", "pcie": "PCIe 4.0 x16", "power": 42.1},
        ]
    m = {
        "cpu_pct": 23.4,
        "cpu_power": 34.6,
        "time": "Fr 25.12.2026 13:17:02 UTC",
        "ram_total": 62.7,
        "ram_used": 12.4,
        "ram_pct": 19.8,
        "cpu_sockets": [],
        "gpus": gpus,
        "cpu_temps": [single_temp],
        "disk": {"total": 1024 * (1024 ** 3), "free": 612 * (1024 ** 3)},
        "smart": "ok",
        "net": {"iface": "enp4s0", "ip": "192.168.25.95", "speed_mbps": 2500,
                "rx_rate": 3.4 * 1024 * 1024, "tx_rate": 0.0},
        "uptime": 5 * 86400 + 7 * 3600 + 23 * 60,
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
            "cpu_power": 96.5,
            "cpu_sockets": [{"id": 0, "pct": 18.1, "power": 42.3},
                            {"id": 1, "pct": 28.7, "power": 54.2}],
            "ram_total": 251.5,
            "ram_used": 42.3,
            "ram_pct": 16.8,
            "gpus": [
                {"name": "NVIDIA Quadro RTX 4000", "util": 12.4, "mem_used": 1024.0,
                 "mem_total": 8192.0, "temp": 43.0, "driver": "620.73.04", "pcie": "PCIe 3.0 x16", "power": 21.5},
            ],
            "cpu_temps": [
                {"pkg": ("Package id 0", 45.0),
                 "cores": [("Core 0", 41.0), ("Core 1", 44.0), ("Core 2", 48.0), ("Core 3", 52.0)]},
                {"pkg": ("Package id 1", 47.0),
                 "cores": [("Core 0", 43.0), ("Core 1", 46.0), ("Core 2", 49.0), ("Core 3", 50.0)]},
            ],
            "disk": {"total": 2048 * (1024 ** 3), "free": 1536 * (1024 ** 3)},
            "net": {"iface": "enp4s0", "ip": "192.168.25.95", "speed_mbps": 10000,
                    "rx_rate": 12.4 * 1024 * 1024, "tx_rate": 2.1 * 1024 * 1024},
            "uptime": 12 * 86400 + 4 * 3600 + 41 * 60,
        })
    if variant == "worst":
        hostname = "gpu-server-01"
        cpu_model = "Intel(R) Xeon(R) Platinum 8358 CPU @ 2.60GHz"
        static.update({
            "model": cpu_model,
            "cores": 64,
            "threads": 128,
            "codename": "Ice Lake",
            "sockets": [
                {"id": 0, "model": cpu_model, "cores": 32, "threads": 64},
                {"id": 1, "model": cpu_model, "cores": 32, "threads": 64},
            ],
            "hostname": hostname,
            "prompt": f"{hostname} login: ",
            "ram_modules": {"count": 16, "total_mb": 16 * 32 * 1024, "speeds": [3200], "types": ["DDR4"]},
            "mem_total_gib": 502.0,
        })
        m.update({
            "cpu_pct": 61.8,
            "cpu_power": 168.4,
            "cpu_sockets": [{"id": 0, "pct": 58.2, "power": 81.6},
                            {"id": 1, "pct": 65.4, "power": 86.8}],
            "ram_total": 502.0,
            "ram_used": 214.6,
            "ram_pct": 42.8,
            "gpus": [
                {"name": "NVIDIA RTX A5000", "util": 87.4, "mem_used": 18432.0,
                 "mem_total": 24576.0, "temp": 71.0, "driver": "620.73.04", "pcie": "PCIe 4.0 x16", "power": 198.4},
                {"name": "NVIDIA RTX A5000", "util": 64.2, "mem_used": 14336.0,
                 "mem_total": 24576.0, "temp": 64.0, "driver": "620.73.04", "pcie": "PCIe 4.0 x16", "power": 156.2},
                {"name": "NVIDIA RTX A5000", "util": 45.8, "mem_used": 9216.0,
                 "mem_total": 24576.0, "temp": 58.0, "driver": "620.73.04", "pcie": "PCIe 4.0 x16", "power": 128.6},
                {"name": "NVIDIA RTX A5000", "util": 12.6, "mem_used": 2560.0,
                 "mem_total": 24576.0, "temp": 43.0, "driver": "620.73.04", "pcie": "PCIe 4.0 x16", "power": 52.4},
            ],
            "cpu_temps": [
                {"pkg": ("Package id 0", 58.0),
                 "cores": [("Core 0", 62.0), ("Core 1", 66.0), ("Core 2", 69.0), ("Core 3", 71.0)]},
                {"pkg": ("Package id 1", 61.0),
                 "cores": [("Core 0", 64.0), ("Core 1", 68.0), ("Core 2", 70.0), ("Core 3", 74.0)]},
            ],
            "disk": {"total": 2048 * (1024 ** 3), "free": 1536 * (1024 ** 3)},
            "net": {"iface": "enp4s0", "ip": "192.168.25.95", "speed_mbps": 10000,
                    "rx_rate": 12.4 * 1024 * 1024, "tx_rate": 2.1 * 1024 * 1024},
            "uptime": 12 * 86400 + 4 * 3600 + 41 * 60,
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
        if mock_kind not in ("same", "mixed", "dual", "worst"):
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

install_dashboard_unit() {
  # Die Unit wird nur geschrieben, wenn sie fehlt. Eine bestehende Unit, die
  # von anderen Installern angepasst wurde, bleibt unveraendert; Drop-ins unter
  # ${DASHBOARD_UNIT}.d werden generell nicht veraendert oder entfernt.
  local tmp dropins
  tmp="$(mktemp)"
  cat > "$tmp" <<'UNIT_EOF'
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
  if [[ ! -e "$DASHBOARD_UNIT" ]]; then
    install -D -m 0644 "$tmp" "$DASHBOARD_UNIT"
    ok "systemd-Unit installiert: ${DASHBOARD_UNIT}"
  elif cmp -s "$tmp" "$DASHBOARD_UNIT"; then
    ok "systemd-Unit unveraendert: ${DASHBOARD_UNIT}"
  else
    info "Bestehende systemd-Unit weicht vom Standard ab - bleibt unveraendert: ${DASHBOARD_UNIT}"
  fi
  rm -f "$tmp"
  if [[ -d "${DASHBOARD_UNIT}.d" ]] && compgen -G "${DASHBOARD_UNIT}.d/*.conf" >/dev/null 2>&1; then
    dropins="$(ls -1 "${DASHBOARD_UNIT}.d"/*.conf 2>/dev/null | xargs -r -n1 basename | paste -sd', ' -)"
    info "Drop-ins anderer Installer bleiben erhalten: ${dropins}"
  fi
}

display_manager_claims_tty1() {
  # GDM (und je nach Version SDDM) belegt tty1 und steht im Konflikt mit getty@tty1:
  # ein Start von getty@tty1 - auch ueber Wants= des Dashboards - beendet dann die
  # grafische Sitzung.
  systemctl show display-manager.service -p Conflicts --value 2>/dev/null | \
    tr ' ' '\n' | grep -x 'getty@tty1.service' >/dev/null || return 1
  if systemctl is-active --quiet display-manager.service; then return 0; fi
  [[ "$(systemctl get-default 2>/dev/null || true)" == "graphical.target" ]]
}

tty1_session_active() {
  # Laeuft auf tty1 mehr als der Login-Prompt (angemeldete Sitzung)?
  local procs
  procs="$(ps -t tty1 -o comm= 2>/dev/null || true)"
  grep -qvxE '[[:space:]]*(\(agetty\)|agetty|login)?[[:space:]]*' <<< "$procs"
}

foreign_getty_execstart() {
  # Gibt fremde Konfigurationen aus, die fuer getty@tty1 ein eigenes ExecStart setzen
  # (z. B. Autologin aus "systemctl edit getty@tty1").
  local f
  for f in /etc/systemd/system/getty@tty1.service /etc/systemd/system/getty@.service \
           /etc/systemd/system/getty@tty1.service.d/*.conf /etc/systemd/system/getty@.service.d/*.conf; do
    [[ -f "$f" && "$f" != "$GETTY_DROPIN" ]] || continue
    if grep -qE '^[[:space:]]*ExecStart[[:space:]]*=[[:space:]]*[^[:space:]]' "$f"; then
      printf '%s\n' "$f"
    fi
  done
}

install_getty_dropin() {
  local foreign
  foreign="$(foreign_getty_execstart | paste -sd' ' -)"
  install -d -m 0755 "$GETTY_DROPIN_DIR"
  {
    printf '[Service]\n'
    if [[ -z "$foreign" ]]; then
      printf 'ExecStart=\n'
      printf 'ExecStart=-/usr/sbin/agetty --noreset --noclear --issue-file=/dev/null - linux\n'
    fi
    printf 'TTYVTDisallocate=no\n'
    printf 'TTYVHangup=no\n'
  } > "$GETTY_DROPIN"
  chmod 0644 "$GETTY_DROPIN"
  if [[ -n "$foreign" ]]; then
    warn "Vorhandener agetty-Aufruf bleibt aktiv (${foreign}). Bei Autologin erscheint der Infokasten nicht, da tty1 dann dauerhaft angemeldet ist."
  fi
}

info "systemd-Unit wird installiert: ${DASHBOARD_UNIT}"
install_dashboard_unit

DASHBOARD_ENABLED=1
if display_manager_claims_tty1; then
  DASHBOARD_ENABLED=0
fi

info "Kernel-Check wird installiert: ${KERNEL_CHECK_BIN}"
cat > "$KERNEL_CHECK_BIN" <<'KERNEL_CHECK_EOF'
#!/usr/bin/env python3
"""Taeglicher Kernel-Check fuer den sysinfo-Infokasten.

Laeuft ueber systemd-Timer taeglich um 01:00 Uhr (Systemzeit), aktualisiert die
APT-Paketlisten und ermittelt die neueste Kernel-Version, die fuer die
installierten Kernel-Metapakete (z. B. linux-generic, linux-image-generic)
verfuegbar ist - zusaetzlich bereits unter /boot installierte Kernel. Das
Ergebnis wird als JSON in /var/lib/sysinfo/kernel-check.json abgelegt; der
Infokasten zeigt ein oranges Warndreieck neben der Kernel-Version, sobald die
dort gespeicherte Version neuer als der laufende Kernel ist.
"""

from __future__ import annotations

import datetime
import json
import os
import re
import subprocess
import sys

STATE_DIR = "/var/lib/sysinfo"
STATE_FILE = os.path.join(STATE_DIR, "kernel-check.json")
ENV = dict(os.environ, LC_ALL="C")

RELEASE_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)-(\d+)(?:-[A-Za-z0-9_.+-]+)?$")
# Metapakete: "6.8.0-163.163", bis Ubuntu 22.04 jedoch "5.15.0.217.182"
PKG_VER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)[-.](\d+)")
META_RE = re.compile(
    r"^linux-(?:image-)?(?:generic|virtual|lowlatency|kvm|oem|raspi|realtime|aws|azure|gcp|oracle)"
    r"(?:-(?:hwe-)?[0-9]+(?:\.[0-9]+)*(?:-edge)?)?$"
)


def run(cmd, timeout=300):
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=ENV)
        return res.returncode, res.stdout or "", res.stderr or ""
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, "", str(exc)


def kernel_tuple(text):
    """Vergleichbare Kernelversion (major, minor, patch, abi) aus Release/Paketversion."""
    if not text:
        return None
    match = RELEASE_RE.match(text.strip()) or PKG_VER_RE.match(text.strip())
    if not match:
        return None
    return tuple(int(x) for x in match.groups()[:4])


def flavor_of(release):
    parts = release.split("-")
    return parts[-1] if len(parts) > 1 else ""


def installed_meta_packages():
    rc, out, _ = run(["dpkg-query", "-W", "-f=${Package} ${Status}\n", "linux-*"], timeout=30)
    names = []
    if rc != 0:
        return names
    for line in out.splitlines():
        line = line.strip()
        if not line or not line.endswith("install ok installed"):
            continue
        name = line.split(" ", 1)[0]
        if META_RE.match(name):
            names.append(name)
    return sorted(set(names))


def apt_candidates(packages):
    """Candidate versions {pkg: version} for the given packages."""
    if not packages:
        return {}
    rc, out, _ = run(["apt-cache", "policy"] + packages, timeout=60)
    if rc != 0:
        return {}
    result = {}
    current = None
    for line in out.splitlines():
        stripped = line.strip()
        if line and not line[0].isspace() and stripped.endswith(":"):
            current = stripped[:-1]
            continue
        if current and stripped.startswith("Candidate:"):
            value = stripped.split(":", 1)[1].strip()
            if value and value != "(none)":
                result[current] = value
    return result


def boot_kernels():
    kernels = []
    try:
        entries = os.listdir("/boot")
    except OSError:
        return kernels
    for entry in entries:
        if entry.startswith("vmlinuz-"):
            kernels.append(entry[len("vmlinuz-"):])
    return sorted(kernels)


def main():
    skip_update = "--skip-update" in sys.argv[1:]
    running = os.uname().release
    flavor = flavor_of(running)
    notes = []

    if not skip_update:
        rc, _, err = run(["apt-get", "-o", "DPkg::Lock::Timeout=300", "update", "-qq"], timeout=600)
        if rc != 0:
            last = err.strip().splitlines()[-1] if err.strip() else "unbekannter Fehler"
            notes.append(f"apt-get update fehlgeschlagen: {last}")

    releases = {}
    candidates = apt_candidates(installed_meta_packages())
    for pkg, version in sorted(candidates.items()):
        kt = kernel_tuple(version)
        if kt is None:
            continue
        suffix = f"-{flavor}" if flavor else ""
        releases[f"apt:{pkg}"] = f"{kt[0]}.{kt[1]}.{kt[2]}-{kt[3]}{suffix}"

    boots = boot_kernels()
    for release in boots:
        if kernel_tuple(release):
            releases[f"boot:{release}"] = release

    running_tuple = kernel_tuple(running)
    best_source = "running"
    best_release = running
    best_tuple = running_tuple
    for source, release in releases.items():
        kt = kernel_tuple(release)
        if kt is not None and (best_tuple is None or kt > best_tuple):
            best_tuple = kt
            best_release = release
            best_source = source

    newer = bool(best_tuple and running_tuple and best_tuple > running_tuple)
    state = {
        "checked_at": datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec="seconds"),
        "running": running,
        "newest": best_release,
        "newer": newer,
        "source": best_source,
        "apt_candidates": candidates,
        "boot_kernels": boots,
        "notes": notes,
    }
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        tmp = STATE_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f, indent=2, ensure_ascii=False)
            f.write("\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, STATE_FILE)
    except OSError as exc:
        sys.stderr.write(f"kernel-check: Zustand konnte nicht geschrieben werden: {exc}\n")
        return 1

    print(f"kernel-check: laufend={running} neueste={best_release} neuer={newer} quelle={best_source}")
    for note in notes:
        print(f"kernel-check: {note}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
KERNEL_CHECK_EOF
chmod 0755 "$KERNEL_CHECK_BIN"
python3 -m py_compile "$KERNEL_CHECK_BIN"

info "Kernel-Check-Timer (taeglich 01:00) wird installiert: ${KERNEL_CHECK_TIMER}"
cat > "$KERNEL_CHECK_SERVICE" <<'KERNEL_SERVICE_EOF'
[Unit]
Description=Daily kernel version check (sysinfo)
Documentation=man:systemd.timer(5)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sysinfo-kernel-check
KERNEL_SERVICE_EOF
chmod 0644 "$KERNEL_CHECK_SERVICE"

cat > "$KERNEL_CHECK_TIMER" <<'KERNEL_TIMER_EOF'
[Unit]
Description=Daily kernel version check at 01:00 (sysinfo)

[Timer]
OnCalendar=*-*-* 01:00:00
Persistent=true
Unit=sysinfo-kernel-check.service

[Install]
WantedBy=timers.target
KERNEL_TIMER_EOF
chmod 0644 "$KERNEL_CHECK_TIMER"

if [[ $DASHBOARD_ENABLED -eq 1 ]]; then
  info "agetty-Drop-in wird installiert: ${GETTY_DROPIN}"
  install_getty_dropin
  # Falls getty@tty1 frueher maskiert wurde, Maskierung entfernen. unmask loescht nur
  # den Symlink auf /dev/null; eine eigene Unit unter diesem Namen bleibt erhalten.
  systemctl unmask getty@tty1.service >/dev/null 2>&1 || true
  systemctl daemon-reload
  systemctl enable getty@tty1.service >/dev/null
  systemctl enable prelogin-dashboard.service >/dev/null
else
  # Aktivierung einer frueheren sysinfo-Version zuruecknehmen
  rm -f "$GETTY_DROPIN"
  systemctl daemon-reload
  systemctl disable --now prelogin-dashboard.service >/dev/null 2>&1 || true
fi
systemctl enable --now sysinfo-kernel-check.timer >/dev/null 2>&1 || true

if [[ $DASHBOARD_ENABLED -eq 1 ]]; then
  if tty1_session_active; then
    info "Auf tty1 ist eine Sitzung aktiv - getty@tty1 wird nicht neu gestartet. Der Infokasten erscheint nach dem Abmelden."
  else
    info "Getty wird neu gestartet ..."
    best_effort "getty@tty1 Neustart" systemctl restart getty@tty1.service
  fi
  info "Dashboard wird neu gestartet ..."
  systemctl restart prelogin-dashboard.service
  sleep 2
fi
if [[ $DASHBOARD_ENABLED -eq 0 ]]; then
  warn "Der Display-Manager nutzt tty1 (Konflikt mit getty@tty1) - der Infokasten wird nicht aktiviert, um die grafische Sitzung nicht zu beenden."
  info "Fuer den Infokasten auf Konsolenbetrieb umstellen (sudo systemctl set-default multi-user.target), neu starten und das Skript erneut ausfuehren."
elif systemctl is-active --quiet prelogin-dashboard.service; then
  ok "Infokasten ist aktiv auf tty1 (vor dem Login)."
  EFFECTIVE_EXEC="$(systemctl show prelogin-dashboard.service -p ExecStart --value 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' | head -n1 || true)"
  if [[ -n "$EFFECTIVE_EXEC" && "$EFFECTIVE_EXEC" != "$DASHBOARD_BIN" ]]; then
    info "Dashboard wird mit Erweiterung eines anderen Installers gestartet: ${EFFECTIVE_EXEC}"
  fi
else
  warn "prelogin-dashboard.service ist nicht aktiv - bitte 'systemctl status prelogin-dashboard.service' pruefen."
fi

info "Kernel-Check wird ausgefuehrt ..."
if systemctl start sysinfo-kernel-check.service; then
  KC_INFO="$(python3 -c 'import json; s=json.load(open("/var/lib/sysinfo/kernel-check.json")); print(s.get("newest","?"), "(neuer Kernel verfuegbar)" if s.get("newer") else "(aktuell)")' 2>/dev/null || true)"
  ok "Kernel-Check: ${KC_INFO:-Statusdatei geschrieben} - naechster Lauf: $(systemctl show sysinfo-kernel-check.timer -p NextElapseUSecRealtime --value 2>/dev/null || echo unbekannt)"
else
  warn "Kernel-Check konnte nicht ausgefuehrt werden - der Timer bleibt aktiv."
fi
if [[ $DASHBOARD_ENABLED -eq 1 ]]; then
  ok "Infokasten vor dem Login installiert."
fi

# ---------------------------------------------------------------------------
# Zusammenfassung
# ---------------------------------------------------------------------------
printf '\n%s========================================================================%s\n' "$C_CYAN" "$C_RESET"
ok "Alle Schritte abgeschlossen."
printf '  Kernel (laufend): %s\n' "$(uname -r)"
printf '  Neuester Kernel:  %s\n' "$(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | tail -n1 | sed 's#^.*/vmlinuz-##' || echo unbekannt)"
if [[ $NVIDIA_PRESENT -eq 1 ]]; then
  GPU_GEN_SUM="$(for a in "${GPU_ARCHES[@]}"; do arch_label "$a"; done | awk '!seen[$0]++' | paste -sd/ -)"
  printf '  GPU-Generation:   %s\n' "${GPU_GEN_SUM:-unbekannt}"
  printf '  NVIDIA-Treiber:   %s\n' "${DRIVER_PKG:-nicht installiert (${DRIVER_SKIP_REASON})}"
  printf '  Treiber aktiv:    %s\n' "$(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null | head -n1 || echo 'wird nach Neustart aktiv')"
fi
CUDA_SUM="$(detect_installed_cuda_version || true)"
printf '  CUDA-Toolkit:     %s\n' "${CUDA_SUM:-nicht installiert}"
printf '  Dashboard:        %s\n' "$(systemctl is-active prelogin-dashboard.service 2>/dev/null || true)"
printf '  Kernel-Check:     %s (taeglich 01:00)\n' "$(systemctl is-active sysinfo-kernel-check.timer 2>/dev/null || true)"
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
