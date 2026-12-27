#!/usr/bin/env bash
# =============================================================================
#  Wednesday – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/WednesdayServer
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 13, Fallback Debian 12)
#  und installiert darin Wednesday (https://github.com/InaGavazova/wednesday,
#  AGPL-3.0): selbstgehostete Projektmanagement-App (Boards, Tabelle, Kanban,
#  Gantt, Kalender, Automatisierungen, Team, Client-Links, MCP) mit einer
#  SQLite-Datei + Uploads unter /opt/wednesday/data. Kein Docker.
#
#  Architektur im Container: offizielles Node.js 24 LTS von nodejs.org
#  (SHA256-geprüft) + Git-Release-Tag der App + npm ci --omit=dev + Build,
#  systemd-Unit wednesday.service (User wednesday, ProtectSystem=strict).
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " -- --id 150 --ip 10.120.1.50/24 --gateway 10.120.1.1
#    ... " -- --update | --status | --uninstall --yes | --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Konstanten ──────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="Wednesday"
APP_SLUG="wednesday"
APP_USER="wednesday"
APP_DIR="/opt/wednesday"
SERVICE_NAME="wednesday"
HEALTH_PATH="/api/health"
NODE_MAJOR="24"

UPSTREAM_OWNER="InaGavazova"
UPSTREAM_REPO="wednesday"
UPSTREAM_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}"
UPSTREAM_GIT="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git"
VERSION_FALLBACK="v1.0.1"
INNER_SHA256="1fcbfeb1bb1d1d2171ed62a321b2a251fa8a5a7d9ac101fb579266764ffbd015"   # SHA256 von install/wednesday-inner.sh – schützt vor CDN-Lag/stale Inner

REPO_OWNER="HatchetMan111"
REPO_NAME="WednesdayServer"
REPO_BRANCH="main"
RAW_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/install/wednesday.sh"
# ?ts=$(date +%s) umgeht den teils stark verzögerten Raw-CDN-Cache (Fastly).
ONE_LINER="bash -c \"\$(wget --no-cache --no-cookies -qLO - ${RAW_URL}?ts=\$(date +%s))\""

# ── Zustand (per Umgebungsvariable überschreibbar) ─────────────────────────
CTID="${CTID:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
CPU="${CPU:-2}"
RAM="${RAM:-2048}"
SWAP="${SWAP:-1024}"
DISK="${DISK:-6}"
BRIDGE="${BRIDGE:-vmbr0}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
CT_SSHKEY="${SSHKEY:-}"
UNPRIV="${UNPRIV:-1}"
APP_PORT="${PORT:-4000}"
APP_VERSION="${VERSION:-}"
PUBLIC_URL="${PUBLIC_URL:-}"
TZ_NAME="${TZ:-Europe/Berlin}"
SETUP_CODE="${SETUP_CODE:-}"

ACTION="install"
ASSUME_YES=0
FORCE=0
DEBUG=0
NON_INTERACTIVE=0

# Interne Zustände
TEMPLATE_VOLID=""
CT_IP=""
CURRENT_STAGE="Initialisierung"
ERROR_REPORTED=0
rc=0
USE_LOCAL=0
LOCAL_ROOT=""
WORK_DIR=""
LOG_FILE="/tmp/wednesday-install.log"
SERVICE_TRIES="${SERVICE_TRIES:-45}"
SERVICE_SLEEP="${SERVICE_SLEEP:-2}"
HEALTH_TRIES="${HEALTH_TRIES:-60}"
HEALTH_SLEEP="${HEALTH_SLEEP:-2}"
ROOT_TRIES="${ROOT_TRIES:-30}"
STOP_TRIES="${STOP_TRIES:-30}"
STOP_SLEEP="${STOP_SLEEP:-1}"

# ── Ausgabe & Log ───────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi

: > "$LOG_FILE" 2>/dev/null || true
log_line() {
  printf '%s %s\n' "$(date '+%F %T' 2>/dev/null || echo '-')" "$*" >> "$LOG_FILE" 2>/dev/null || true
}
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; log_line "[INFO] $*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; log_line "[ OK ] $*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; log_line "[WARN] $*"; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; log_line "[FAIL] $*"; }

cleanup() {
  if [ -n "${WORK_DIR:-}" ] && [ -d "${WORK_DIR:-}" ]; then
    rm -rf "$WORK_DIR" || true
  fi
}

show_container_diag() {
  [ -n "${CTID:-}" ] || return 0
  command -v pct >/dev/null 2>&1 || return 0
  set +e
  if pct status "$CTID" &>/dev/null; then
    echo
    echo "--- Container-Diagnose (${CTID}) ---"
    pct status "$CTID" 2>&1 || true
    local st=""
    st=$(pct status "$CTID" 2>/dev/null || true)
    if [[ "$st" == *running* ]]; then
      echo "--- systemctl status ${SERVICE_NAME} ---"
      pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 40 || true
      echo "--- journalctl -u ${SERVICE_NAME} -n 60 ---"
      pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n 60 --no-pager 2>&1 || true
      echo "--- Setup-Log (letzte 30 Zeilen) ---"
      pct exec "$CTID" -- tail -n 30 /var/log/wednesday-setup.log 2>/dev/null || true
      echo "--- ss -ltnp ---"
      pct exec "$CTID" -- ss -ltnp 2>/dev/null || true
    fi
  fi
}

on_error() {
  local exit_code=$1 line=$2 cmd=$3
  ERROR_REPORTED=1
  trap - ERR
  set +e
  {
    echo
    echo "==================== FEHLER ===================="
    echo "Exit-Code : ${exit_code}"
    echo "Zeile     : ${line}"
    echo "Befehl    : ${cmd}"
    echo "Phase     : ${CURRENT_STAGE:-unbekannt}"
    echo "CTID      : ${CTID:-<noch nicht gesetzt>}"
    echo "================================================"
  } >&2
  show_container_diag >&2
  if [ -f "$LOG_FILE" ]; then
    echo "--- Letzte Logzeilen (${LOG_FILE}) ---" >&2
    tail -n 20 "$LOG_FILE" >&2 || true
  fi
  echo "Komplette Ausgabe steht oben. Für den vollen Trace erneut mit --debug starten." >&2
}

die() {
  msg_err "$*"
  if [ "${ERROR_REPORTED:-0}" != "1" ]; then
    on_error 1 "${BASH_LINENO[0]:-$LINENO}" "die: $*"
  fi
  exit 1
}

on_exit() {
  local ec=$?
  if [ "$ec" -ne 0 ] && [ "${ERROR_REPORTED:-0}" != "1" ]; then
    on_error "$ec" "${BASH_LINENO[0]:-$LINENO}" "(Exit ohne ERR-Trap)"
  fi
  cleanup
}
trap on_exit EXIT
trap 'rc=$?; on_error "$rc" "$LINENO" "$BASH_COMMAND"; exit "$rc"' ERR

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE (Installer v${INSTALLER_VERSION})

  bash wednesday.sh [Optionen]

  Ohne Optionen: interaktive Installation (Defaults in eckigen Klammern).
  Mit Optionen direkt hinter dem schließenden Anführungszeichen, z. B.:
    ... " -- --non-interactive --id 150 --ip 10.120.1.50/24 --gateway 10.120.1.1

Aktionen:
  --update             Vorhandene Installation aktualisieren (Konfiguration/Daten bleiben)
  --status             Zustand der Installation anzeigen
  --uninstall          Container entfernen (mit --yes ohne Rückfrage)

Optionen:
  --id, --ctid ID      Container-ID (Default: pvesh nextid / nächste freie)
  --cores, --cpu N     vCPUs (Default: ${CPU})
  --memory, --ram MB   RAM in MB (Default: ${RAM})
  --swap MB            Swap in MB (Default: ${SWAP})
  --rootfs, --disk GB  Disk in GB (Default: ${DISK})
  --storage NAME       Rootfs-Storage (Default: automatisch, Thin-Pool mit Reserve zuerst)
  --template-storage S Template-Storage (Default: ${TEMPLATE_STORAGE})
  --bridge BR          Netzwerk-Bridge (Default: ${BRIDGE})
  --ip CIDR            Statische IP, z. B. 10.120.1.50/24 (Default: DHCP)
  --gateway GW         Gateway für statische IP
  --password PW        Root-Passwort des Containers (Default: generiert)
  --sshkey PFAD|URL    Public-Key-Datei oder URL für SSH-Login als root
  --privileged         Privileged Container (nicht empfohlen)
  --port PORT          HTTP-Port im Container (Default: ${APP_PORT})
  --version TAG|main   Upstream-Ref pinnen (Default: neuestes Release, Fallback ${VERSION_FALLBACK})
  --public-url URL     PUBLIC_URL setzen (z. B. https://wednesday.example.com), setzt TRUST_PROXY=1
  --tz ZONE            Zeitzone (Default: ${TZ_NAME})
  --setup-code CODE    Eigener Setup-Code für das erste Admin-Konto (Default: generiert)
  --non-interactive    Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  --yes, -y            Rückfragen automatisch mit ja beantworten
  --force              Bestehenden Wednesday-Container löschen und neu anlegen
  --debug, -x          Bash-Trace (set -x) für vollständige Fehlersuche
  -h, --help           Diese Hilfe

Umgebungsvariablen: CTID CPU RAM SWAP DISK STORAGE TEMPLATE_STORAGE BRIDGE STATIC_IP
                    GATEWAY CT_PASSWORD SSHKEY UNPRIV PORT VERSION PUBLIC_URL TZ SETUP_CODE
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
# `bash -c "$(wget …)" --id 150` setzt $0 auf "--id" (und $1 auf "150") –
# `bash -c "$(wget …)" -- --update` setzt $0 auf "--" und $1 auf "--update".
# Copy-Paste kann ein überzähliges Anführungszeichen hinterlassen.
parse_args() {
  local -a args=("$@")
  if [[ "$0" == -* && "$0" != "--" ]]; then
    args=("$0" "${args[@]}")
  fi
  local i=0 arg n
  while (( i < ${#args[@]} )); do
    arg="${args[$i]}"
    n=$((i + 1))
    case "$arg" in
      ""|"--"|"\""|"'")    i=$((i + 1)) ;;
      --update)            ACTION="update"; i=$((i + 1)) ;;
      --status)            ACTION="status"; i=$((i + 1)) ;;
      --uninstall)         ACTION="uninstall"; i=$((i + 1)) ;;
      --yes|-y)            ASSUME_YES=1; i=$((i + 1)) ;;
      --force)             FORCE=1; i=$((i + 1)) ;;
      --debug|-x)          DEBUG=1; i=$((i + 1)) ;;
      --non-interactive)   NON_INTERACTIVE=1; i=$((i + 1)) ;;
      --privileged)        UNPRIV=0; i=$((i + 1)) ;;
      -h|--help)           usage; exit 0 ;;
      --id|--ctid|--cores|--cpu|--memory|--ram|--swap|--rootfs|--disk|--storage|--template-storage|\
      --bridge|--ip|--gateway|--password|--sshkey|--port|--version|--public-url|--tz|--setup-code)
        if (( n >= ${#args[@]} )); then
          msg_err "Option ${arg} benötigt einen Wert."
          usage
          exit 1
        fi
        case "$arg" in
          --id|--ctid)          CTID="${args[$n]}" ;;
          --cores|--cpu)        CPU="${args[$n]}" ;;
          --memory|--ram)       RAM="${args[$n]}" ;;
          --swap)               SWAP="${args[$n]}" ;;
          --rootfs|--disk)      DISK="${args[$n]}" ;;
          --storage)            STORAGE="${args[$n]}" ;;
          --template-storage)   TEMPLATE_STORAGE="${args[$n]}" ;;
          --bridge)             BRIDGE="${args[$n]}" ;;
          --ip)                 STATIC_IP="${args[$n]}" ;;
          --gateway)            GATEWAY="${args[$n]}" ;;
          --password)           CT_PASSWORD="${args[$n]}" ;;
          --sshkey)             CT_SSHKEY="${args[$n]}" ;;
          --port)               APP_PORT="${args[$n]}" ;;
          --version)            APP_VERSION="${args[$n]}" ;;
          --public-url)         PUBLIC_URL="${args[$n]}" ;;
          --tz)                 TZ_NAME="${args[$n]}" ;;
          --setup-code)         SETUP_CODE="${args[$n]}" ;;
        esac
        i=$((i + 2))
        ;;
      *)
        msg_err "Unbekannte Option: $arg"
        usage
        exit 1
        ;;
    esac
  done
}

# ── Validierung ─────────────────────────────────────────────────────────────
validate_ipv4() { # <ip> <bezeichnung>
  local ip=$1 label=${2:-IP}
  if ! [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    msg_err "Ungültige ${label}: ${ip}"
    return 1
  fi
  local -a oct
  IFS='.' read -r -a oct <<< "$ip"
  local o
  for o in "${oct[@]}"; do
    if ! [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] || (( 10#$o > 255 )); then
      msg_err "Ungültige ${label}: ${ip} (Oktett ungültig)"
      return 1
    fi
  done
  return 0
}

validate_cidr() { # <ip/prefix>
  local cidr=$1
  [[ "$cidr" == */* ]] || { msg_err "Ungültige IP (CIDR erwartet, z. B. 192.168.1.50/24): ${cidr}"; return 1; }
  local ip="${cidr%/*}" prefix="${cidr#*/}"
  validate_ipv4 "$ip" "IP" || return 1
  if ! [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || (( prefix < 1 || prefix > 32 )); then
    msg_err "Ungültiges Präfix in ${cidr} (1–32)."
    return 1
  fi
  return 0
}

validate_args() {
  [[ "$CPU" =~ ^[0-9]+$ ]] || die "Ungültige CPU-Anzahl: ${CPU}"
  (( CPU >= 1 && CPU <= 64 )) || die "CPU-Kerne müssen zwischen 1 und 64 liegen."
  [[ "$RAM" =~ ^[0-9]+$ ]] || die "Ungültiger RAM-Wert: ${RAM}"
  (( RAM >= 512 && RAM <= 1048576 )) || die "RAM muss zwischen 512 und 1048576 MB liegen."
  [[ "$SWAP" =~ ^[0-9]+$ ]] || die "Ungültiger SWAP-Wert: ${SWAP}"
  (( SWAP >= 0 && SWAP <= 1048576 )) || die "SWAP muss zwischen 0 und 1048576 MB liegen."
  [[ "$DISK" =~ ^[0-9]+$ ]] || die "Ungültiger Disk-Wert: ${DISK}"
  (( DISK >= 2 && DISK <= 4096 )) || die "Disk muss zwischen 2 und 4096 GB liegen."
  [[ "$APP_PORT" =~ ^[0-9]+$ ]] || die "Ungültiger Port: ${APP_PORT}"
  (( APP_PORT >= 1024 && APP_PORT <= 65535 )) || die "Port muss zwischen 1024 und 65535 liegen."
  [[ "$UNPRIV" =~ ^[01]$ ]] || die "UNPRIV muss 0 oder 1 sein."
  [[ "$BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]] || die "Ungültige Bridge: ${BRIDGE}"
  [ -n "$TEMPLATE_STORAGE" ] || die "TEMPLATE_STORAGE darf nicht leer sein."
  if [ -n "$APP_VERSION" ] && ! [[ "$APP_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,64}$ ]]; then
    die "Ungültige Version/Ref: ${APP_VERSION}"
  fi
  if [ -n "$SETUP_CODE" ] && ! [[ "$SETUP_CODE" =~ ^[A-Za-z0-9_-]{6,128}$ ]]; then
    die "Ungültiger Setup-Code (6–128 Zeichen: A-Z a-z 0-9 _ -): ${SETUP_CODE}"
  fi
  if [ -n "$TZ_NAME" ] && ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+/.-]+$ ]]; then
    die "Ungültige Zeitzone: ${TZ_NAME}"
  fi
  if [ -n "$PUBLIC_URL" ]; then
    PUBLIC_URL="${PUBLIC_URL%/}"
    [[ "$PUBLIC_URL" =~ ^https?://[^[:space:]]+$ ]] \
      || die "Ungültige Public-URL: ${PUBLIC_URL} (erwartet http://… oder https://…)"
  fi
  if [ -n "$STATIC_IP" ] && [ "$STATIC_IP" != "dhcp" ]; then
    validate_cidr "$STATIC_IP" || exit 1
  fi
  if [ -n "$GATEWAY" ]; then
    validate_ipv4 "$GATEWAY" "Gateway" || exit 1
  fi
}

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    msg_err "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
    exit 1
  fi
  command -v pct >/dev/null 2>&1 || {
    msg_err "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
    exit 1
  }
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if (( NON_INTERACTIVE )); then
    printf -v "$__var" '%s' "$default"
    return 0
  fi
  if [ -n "$default" ]; then
    read -erp "${prompt} [${default}]: " answer || true
  else
    read -erp "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer=""
  if (( NON_INTERACTIVE )); then
    if [ "$default" = "y" ]; then return 0; fi
    return 1
  fi
  read -r -p "${prompt} [j/N]: " answer || true
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

gen_secret_hex() { # 16 Hex-Zeichen
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 8
  else
    od -An -N8 -tx1 /dev/urandom | tr -d ' \n'
  fi
}

# ── Container-Helfer ────────────────────────────────────────────────────────
next_free_id() {
  local id i=0
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    id=$((id + 1))
    i=$((i + 1))
    if (( i > 500 )); then break; fi
  done
  printf '%s\n' "$id"
}

validate_ctid() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || { msg_err "CTID muss numerisch sein."; return 1; }
  (( id >= 100 && id <= 999999999 )) || {
    msg_err "CTID muss zwischen 100 und 999999999 liegen."
    return 1
  }
  if pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; then
    msg_err "ID ${id} ist bereits belegt (CT oder VM)."
    return 1
  fi
  return 0
}

# SIGPIPE-sicher (kein `pct status | grep -q` unter pipefail).
ct_running() { # <ctid>
  local id=$1 st=""
  st=$(pct status "$id" 2>/dev/null) || return 1
  [[ "$st" == *running* ]]
}

container_running() { # globaler CTID
  ct_running "$CTID"
}

find_ct_by_hostname() {
  pct list 2>/dev/null | LC_ALL=C awk -v n="$APP_SLUG" '
    NR > 1 { for (i = 2; i <= NF; i++) if ($i == n) { print $1; exit } }' || true
}

# Wartet, bis ein Container wirklich gestoppt ist (pct stop ist auf PVE 9
# abrupt; kein --timeout-Option vorhanden).
wait_ct_stopped() { # <ctid>
  local id=$1 i st=""
  for ((i = 1; i <= STOP_TRIES; i++)); do
    st=$(pct status "$id" 2>/dev/null || true)
    if [[ "$st" == *stopped* ]] || [ -z "$st" ]; then return 0; fi
    sleep "$STOP_SLEEP"
  done
  return 1
}

stop_ct_for_destroy() { # <ctid>
  local id=$1
  if ct_running "$id"; then
    pct stop "$id" >/dev/null 2>&1 || true
    if ! wait_ct_stopped "$id"; then
      die "Container ${id} stoppt nicht (Status: $(pct status "$id" 2>/dev/null || echo unbekannt))."
    fi
  fi
}

confirm_force_destroy() {
  local id=$1
  if (( ! ASSUME_YES )); then
    if (( NON_INTERACTIVE )); then
      die "--force im non-interactive Modus benötigt --yes."
    fi
    if ! ask_yes_no "Container ${id} inkl. aller Daten wirklich löschen und neu anlegen?" n; then
      msg_info "Abgebrochen."
      exit 0
    fi
  fi
  stop_ct_for_destroy "$id"
  pct destroy "$id" --purge >/dev/null || die "Container ${id} konnte nicht entfernt werden."
  msg_ok "Container ${id} entfernt (Neuanlage)."
}

resolve_existing_ctid() {
  if [ -n "$CTID" ]; then return 0; fi
  local id=""
  id=$(find_ct_by_hostname)
  if [ -n "$id" ]; then
    CTID="$id"
    msg_info "Container ${CTID} (${APP_SLUG}) automatisch gefunden"
    return 0
  fi
  if (( NON_INTERACTIVE )); then
    die "Kein Container für '${APP_SLUG}' gefunden – CTID=<id> setzen."
  fi
  ask "Container-ID der bestehenden Installation" "" CTID
  [ -n "$CTID" ] || die "Keine Container-ID angegeben."
}

ct_read_env() { # <ctid> <KEY>
  local id=$1 key=$2 out=""
  out=$(pct exec "$id" -- sh -c "sed -n 's/^${key}=//p' '${APP_DIR}/.env' 2>/dev/null" 2>/dev/null \
    | tr -d '\r' | LC_ALL=C awk 'NR == 1 { print; exit }' || true)
  printf '%s' "$out"
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  if [ -n "$STORAGE" ]; then
    local state="" type=""
    state=$(pvesm status --content rootdir 2>/dev/null \
      | LC_ALL=C awk -v n="$STORAGE" 'NR > 1 && $1 == n { print $3; exit }' || true)
    if [ -z "$state" ]; then
      die "Storage '${STORAGE}' existiert nicht oder unterstützt kein rootdir."
    fi
    if [ "$state" != "active" ]; then
      die "Storage '${STORAGE}' ist nicht aktiv (Status: ${state})."
    fi
    msg_warn "Storage '${STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
    return 0
  fi

  # pvesm status: Name Type Status Total Used Available %. PVE 9 druckt KiB
  # (Header enthält "KiB"), ältere Versionen Bytes – der Header verrät die Einheit.
  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR == 1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4
      avail = $(NF - 1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }') || true

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    [ -n "$row" ] || continue
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        # Thin-Pool nur wählen, wenn nach der Disk mind. 25 % (min. 5 GB) frei bleiben.
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if [ "$fits" = "1" ] && [ -z "$thin_pick" ]; then
          thin_pick="$name"
          thin_pick_avail="$avail_gb"
        fi
        ;;
      dir|lvm)
        # Andere Storages brauchen mindestens die Disk-Größe frei.
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if [ "$fits" = "1" ] && [ -z "$other_pick" ]; then
          other_pick="$name"
          other_pick_avail="$avail_gb"
        fi
        ;;
    esac
  done

  if [ -n "$thin_pick" ]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [ -n "$other_pick" ]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleineres Disk wählen oder STORAGE explizit setzen."
    exit 1
  fi
}

# ── Template ────────────────────────────────────────────────────────────────
select_template() {
  CURRENT_STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Liste"

  local arch ver tpl=""
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  for ver in 13 12; do
    tpl=$(pveam available --section system 2>/dev/null \
      | LC_ALL=C awk -v p="^debian-${ver}-standard_" -v a="_${arch}.tar" \
          '$2 ~ p && index($2, a) { print $2 }' \
      | sort -V | tail -n1 || true)
    if [ -n "$tpl" ]; then break; fi
  done
  if [ -z "$tpl" ]; then
    die "Kein Template debian-13/debian-12 (${arch}) in pveam available gefunden."
  fi

  msg_info "Lade Template ${tpl} nach ${TEMPLATE_STORAGE}"
  pveam download "$TEMPLATE_STORAGE" "$tpl" >/dev/null 2>&1 || true

  TEMPLATE_VOLID=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
    {
      line = $0
      sub(/^.*\//, "", line)
      sub(/[[:space:]].*$/, "", line)
      if (line == b) { print $1; exit }
    }') || true
  if [ -z "$TEMPLATE_VOLID" ]; then
    die "Template ${tpl} wurde nicht in '${TEMPLATE_STORAGE}' gefunden (pveam list ${TEMPLATE_STORAGE})."
  fi
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

# ── Upstream-Version ────────────────────────────────────────────────────────
resolve_upstream_version() {
  if [ -n "$APP_VERSION" ]; then
    msg_info "Upstream-Ref vorgegeben: ${APP_VERSION}"
    return 0
  fi
  local tag=""
  tag=$(curl -fsSL --max-time 15 \
    "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
    | LC_ALL=C awk -F'"' '/"tag_name"/ { print $4; exit }' || true)
  if ! [[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,64}$ ]]; then
    tag=""
  fi
  if [ -z "$tag" ]; then
    local tags=""
    tags=$(git ls-remote --tags --refs "$UPSTREAM_GIT" 2>/dev/null || true)
    tag=$(printf '%s\n' "$tags" \
      | LC_ALL=C awk '$2 ~ /^refs\/tags\// { sub(/^refs\/tags\//, "", $2); if ($2 ~ /^v?[0-9]/) print $2 }' \
      | sort -V | tail -n1 || true)
  fi
  if [ -z "$tag" ]; then
    tag="$VERSION_FALLBACK"
    msg_warn "Upstream-Version nicht ermittelbar – nutze Fallback ${tag}"
  fi
  APP_VERSION="$tag"
  msg_info "Upstream-Version: ${APP_VERSION}"
}

# ── Container erstellen ─────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [ -n "$STATIC_IP" ] && [ "$STATIC_IP" != "dhcp" ]; then
    net+=",ip=${STATIC_IP}"
    if [ -n "$GATEWAY" ]; then net+=",gw=${GATEWAY}"; fi
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CTID" "$TEMPLATE_VOLID"
    --hostname "$APP_SLUG"
    --cores "$CPU"
    --memory "$RAM"
    --swap "$SWAP"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "Wednesday - self-hosted project management - ${UPSTREAM_URL}"
  )
  if [ -n "$CT_PASSWORD" ]; then args+=(--password "$CT_PASSWORD"); fi
  if [ -n "$CT_SSHKEY" ]; then args+=(--ssh-public-keys "$CT_SSHKEY"); fi

  msg_info "Erstelle Container ${CTID}: ${CPU} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}"
  pct create "${args[@]}" || die "pct create ${CTID} fehlgeschlagen."
  # PVE 9 setzt onboot nicht zuverlässig aus --onboot -> explizit setzen und prüfen.
  pct set "$CTID" --onboot 1 >/dev/null || die "pct set --onboot fehlgeschlagen."
  local onboot=""
  onboot=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^onboot:/ { print $2; exit }' || true)
  if [ "$onboot" != "1" ] && [ -n "$onboot" ]; then
    msg_warn "onboot steht auf '${onboot:-?}' – setze erneut"
    pct set "$CTID" --onboot 1 >/dev/null || true
  fi
  msg_ok "Container ${CTID} erstellt und gestartet"
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for ((i = 1; i <= 60; i++)); do
    if ct_running "$CTID"; then break; fi
    sleep 1
  done
  if ! ct_running "$CTID"; then
    die "Container ${CTID} läuft nach 60 s nicht."
  fi

  CT_IP=""
  for ((i = 1; i <= 90; i++)); do
    CT_IP=$(pct exec "$CTID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | LC_ALL=C awk 'NR == 1 { split($4, a, "/"); print a[1] }' || true)
    if [[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then break; fi
    CT_IP=""
    sleep 1
  done
  if [ -z "$CT_IP" ]; then
    msg_err "Container ${CTID} hat keine IPv4-Adresse erhalten."
    pct exec "$CTID" -- ip addr 2>/dev/null || true
    exit 1
  fi
  msg_ok "Container-IP: ${CT_IP}"
}

# ── Inner-Skript holen und ausführen ────────────────────────────────────────
detect_local_checkout() {
  USE_LOCAL=0
  LOCAL_ROOT=""
  if [ "${WEDNESDAY_FORCE_DOWNLOAD:-0}" != "1" ] && [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    local dir root
    dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || true
    root=$(cd "${dir}/.." && pwd) || true
    if [ -n "$root" ] && [ -f "${root}/install/wednesday-inner.sh" ]; then
      USE_LOCAL=1
      LOCAL_ROOT="$root"
    fi
  fi
}

# Lädt eine Kandidaten-URL nach <dest> und akzeptiert nur exakt den erwarteten
# SHA256 (schützt vor veralteten CDN-/Raw-Antworten nach einem Push).
fetch_inner_candidate() { # <url> <dest>
  local url=$1 dest=$2 got=""
  rm -f "$dest"
  if [[ "$url" == *api.github.com* ]]; then
    curl -fsSL --max-time 30 -H "Accept: application/vnd.github.raw" -o "$dest" "$url" 2>/dev/null \
      || return 1
  else
    if ! wget --no-cache --no-cookies -qO "$dest" "$url" 2>/dev/null; then
      curl -fsSL --max-time 30 -o "$dest" "$url" 2>/dev/null || return 1
    fi
  fi
  [ -s "$dest" ] || return 1
  got=$(sha256sum "$dest" 2>/dev/null | LC_ALL=C awk '{ print $1 }') || true
  [ -n "$got" ] && [ "$got" = "$INNER_SHA256" ]
}

fetch_inner() {
  local dest="${WORK_DIR}/inner.sh" ok=0 src got=""
  if [ "$USE_LOCAL" -eq 1 ]; then
    cp "${LOCAL_ROOT}/install/wednesday-inner.sh" "$dest" \
      || die "Lokales Inner-Skript konnte nicht kopiert werden."
    got=$(sha256sum "$dest" 2>/dev/null | LC_ALL=C awk '{ print $1 }') || true
    if [ "$got" != "$INNER_SHA256" ]; then
      die "Lokales install/wednesday-inner.sh passt nicht zur INNER_SHA256 im Host-Skript."
    fi
    msg_info "Nutze lokale Projektdateien (${LOCAL_ROOT})"
  else
    # jsDelivr zuerst (nach Pushes meist schneller aktuell als raw), dann raw, dann GitHub-API.
    for src in \
      "https://cdn.jsdelivr.net/gh/${REPO_OWNER}/${REPO_NAME}@${REPO_BRANCH}/install/wednesday-inner.sh" \
      "https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/install/wednesday-inner.sh" \
      "https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/contents/install/wednesday-inner.sh?ref=${REPO_BRANCH}"; do
      if fetch_inner_candidate "$src" "$dest"; then
        ok=1
        break
      fi
    done
    if [ "$ok" -ne 1 ]; then
      die "Konnte install/wednesday-inner.sh nicht von GitHub/CDN laden (oder SHA256 passt nicht – CDN-Lag? Bitte erneut versuchen)."
    fi
  fi
  grep -F "WEDNESDAY-INNER-VERSION" "$dest" >/dev/null \
    || die "Inner-Skript ohne Versions-Marker – CDN-Lag? Bitte erneut versuchen."
}

push_and_run_inner() { # <update_flag 0|1>
  local update_flag=$1
  CURRENT_STAGE="App-Installation"
  fetch_inner

  msg_info "Übertrage Setup-Skript in Container ${CTID}"
  pct push "$CTID" "${WORK_DIR}/inner.sh" /root/wednesday-inner.sh --perms 0700 >/dev/null \
    || die "pct push nach ${CTID} fehlgeschlagen."

  local -a envs=(
    "APP_DIR=${APP_DIR}"
    "APP_USER=${APP_USER}"
    "APP_PORT=${APP_PORT}"
    "SERVICE_NAME=${SERVICE_NAME}"
    "REF=${APP_VERSION}"
    "UPSTREAM_GIT=${UPSTREAM_GIT}"
    "PUBLIC_URL=${PUBLIC_URL}"
    "TZ_NAME=${TZ_NAME}"
    "SETUP_CODE=${SETUP_CODE}"
    "UPDATE=${update_flag}"
    "DEBUG=${DEBUG}"
  )
  if [ "$update_flag" = "1" ]; then
    msg_info "Starte Update im Container ${CTID} (git fetch/reset, npm ci, Build, Service-Restart)"
  else
    msg_info "Starte Installation im Container ${CTID} (Node ${NODE_MAJOR} + npm ci + Build, ca. 1–3 Minuten)"
  fi
  if ! pct exec "$CTID" -- env "${envs[@]}" \
      bash -c "set -o pipefail; bash /root/wednesday-inner.sh 2>&1 | tee /var/log/wednesday-setup.log" </dev/null
  then
    die "In-Container-Setup fehlgeschlagen (Log: /var/log/wednesday-setup.log im Container ${CTID})."
  fi
  msg_ok "In-Container-Setup abgeschlossen"
}

# ── HTTP-Helfer ─────────────────────────────────────────────────────────────
http_code() { # <url>
  local url=$1 code=""
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null) || true
  if ! [[ "$code" =~ ^[0-9]{3}$ ]]; then code="000"; fi
  printf '%s' "$code"
}

http_body() { # <url>
  local url=$1 body=""
  body=$(curl -fsSL --max-time 10 "$url" 2>/dev/null) || true
  printf '%s' "$body"
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify_installation() {
  CURRENT_STAGE="Verifikation"
  local i svc="inactive" active=0 health_ok=0 root_ok=0
  local health_code="000" root_code="000" health_body="" root_body=""
  local health_url="http://${CT_IP}:${APP_PORT}${HEALTH_PATH}"
  local root_url="http://${CT_IP}:${APP_PORT}/"

  for ((i = 1; i <= SERVICE_TRIES; i++)); do
    svc=$(pct exec "$CTID" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
    if [ "$svc" = "active" ]; then active=1; break; fi
    sleep "$SERVICE_SLEEP"
  done
  if (( active )); then
    msg_ok "systemd-Unit ${SERVICE_NAME} ist aktiv"
  else
    msg_err "systemd-Unit ${SERVICE_NAME} ist NICHT aktiv (Status: ${svc:-unbekannt})"
  fi

  for ((i = 1; i <= HEALTH_TRIES; i++)); do
    health_code=$(http_code "$health_url")
    if [ "$health_code" = "200" ]; then
      health_body=$(http_body "$health_url")
      if [[ "$health_body" == *'"ok":true'* ]] || [[ "$health_body" == *'"ok": true'* ]]; then
        health_ok=1
        break
      fi
    fi
    sleep "$HEALTH_SLEEP"
  done
  if (( health_ok )); then
    msg_ok "Healthcheck antwortet: HTTP 200 auf ${HEALTH_PATH}"
  else
    msg_err "Healthcheck antwortet nicht korrekt (HTTP ${health_code:-000} auf ${HEALTH_PATH})"
  fi

  for ((i = 1; i <= ROOT_TRIES; i++)); do
    root_code=$(http_code "$root_url")
    case "$root_code" in
      200|301|302|303|307|308) root_ok=1; break ;;
    esac
    sleep "$HEALTH_SLEEP"
  done
  if (( root_ok )); then
    msg_ok "Web-UI antwortet: HTTP ${root_code} auf /"
  else
    msg_err "Web-UI antwortet nicht korrekt (HTTP ${root_code:-000} auf /)"
  fi

  if (( ! active )) || (( ! health_ok )) || (( ! root_ok )); then
    die "Verifikation fehlgeschlagen – Installation unvollständig (siehe Diagnose unten)."
  fi
}

# ── Zusammenfassung ─────────────────────────────────────────────────────────
print_summary() { # <mode install|update> <setup_code>
  local mode="${1:-install}" setup_code="${2:-}"
  local cfg cores_c mem_m rootfs storage_info disk_info root_body setup_state
  cfg=$(pct config "$CTID" 2>/dev/null || true)
  cores_c=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^cores:/ { print $2; exit }')
  mem_m=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^memory:/ { print $2; exit }')
  rootfs=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^rootfs:/ { print $2; exit }')
  storage_info="$STORAGE"
  if [ -z "$storage_info" ] && [ -n "$rootfs" ]; then storage_info="${rootfs%%:*}"; fi
  disk_info=$(printf '%s\n' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p')
  if [ -z "$disk_info" ]; then disk_info="${DISK}G"; fi
  if [ -z "$cores_c" ]; then cores_c="$CPU"; fi
  if [ -z "$mem_m" ]; then mem_m="$RAM"; fi

  setup_state="open"
  root_body=$(http_body "http://${CT_IP}:${APP_PORT}/")
  if [[ "$root_body" == *'"setup":false'* ]]; then setup_state="done"; fi

  printf '\n'
  if [ "$mode" = "update" ]; then
    msg_ok "${APP_NAME} wurde erfolgreich aktualisiert (${APP_VERSION})."
  else
    msg_ok "${APP_NAME} wurde erfolgreich installiert (${APP_VERSION})."
  fi
  printf '  URL           : %shttp://%s:%s/%s\n' "$GN" "$CT_IP" "$APP_PORT" "$CL"
  if [ "$setup_state" = "done" ]; then
    printf '  Setup         : abgeschlossen (Admin-Konto existiert bereits)\n'
  elif [ -n "$setup_code" ]; then
    printf '  Setup-Link    : %shttp://%s:%s/#setup=%s%s\n' "$GN" "$CT_IP" "$APP_PORT" "$setup_code" "$CL"
    printf '                  (nur beim ersten Start nötig, solange kein Admin existiert; Code auch in %s/.env)\n' "$APP_DIR"
  else
    printf '  Setup         : Code im Container lesen: pct exec %s -- journalctl -u %s -n 30\n' "$CTID" "$SERVICE_NAME"
  fi
  printf '  Container     : %s (%s), %s vCPU, %s MB RAM, %s Disk' "$CTID" "$APP_SLUG" "$cores_c" "$mem_m" "$disk_info"
  if [ -n "$storage_info" ]; then printf ' (%s)' "$storage_info"; fi
  printf '\n'
  printf '  IP            : %s · Port %s (HTTP im LAN, kein HTTPS)\n' "$CT_IP" "$APP_PORT"
  if [ -n "$CT_PASSWORD" ]; then
    printf '  Root-PW (CT)  : %s (wird angezeigt – danach ändern)\n' "$CT_PASSWORD"
  fi
  printf '  Daten         : %s/data (SQLite wednesday.db + uploads), Backups: %s/backups\n' "$APP_DIR" "$APP_DIR"
  printf '  Logs          : pct exec %s -- journalctl -u %s -f\n' "$CTID" "$SERVICE_NAME"
  printf '  Update        : CTID=%s %s -- --update\n' "$CTID" "$ONE_LINER"
  printf '  Status        : CTID=%s %s -- --status\n' "$CTID" "$ONE_LINER"
  printf '  Entfernen     : CTID=%s %s -- --uninstall --yes\n' "$CTID" "$ONE_LINER"
  printf '  Konsole       : pct enter %s\n' "$CTID"
  printf '\n'
  printf '  Erste Schritte:\n'
  if [ "$setup_state" != "done" ]; then
    printf '    1) Setup-Link oben öffnen und das erste Admin-Konto anlegen.\n'
  else
    printf '    1) %s/ öffnen und anmelden.\n' "http://${CT_IP}:${APP_PORT}"
  fi
  printf '    2) Admin > Branding (Name, Logo, Farben) und Admin > Users (Einladungen) prüfen.\n'
  local backup_cmd
  backup_cmd="pct exec ${CTID} -- bash -c 'cd ${APP_DIR} && runuser -u ${APP_USER} -- env PATH=/opt/node/bin:/usr/local/bin:/usr/bin:/bin npm run backup'"
  printf '    3) Backup (läuft bei Bedarf im laufenden Betrieb): %s\n' "$backup_cmd"
  printf '\n'
  msg_warn "HTTP im LAN: nicht direkt ins Internet stellen. Für HTTPS/Internet Reverse Proxy davor setzen"
  msg_warn "und beim Installieren --public-url https://… angeben (setzt PUBLIC_URL + TRUST_PROXY=1)."
  msg_warn "Vor Updates/Änderungen Snapshot oder Proxmox-Backup des Containers anlegen."
}

# ── Update ──────────────────────────────────────────────────────────────────
do_update() {
  CURRENT_STAGE="Update"
  resolve_existing_ctid
  pct status "$CTID" &>/dev/null || die "Container ${CTID} existiert nicht."
  if ! ct_running "$CTID"; then
    msg_info "Container ${CTID} ist gestoppt – wird gestartet"
    pct start "$CTID" >/dev/null || die "Container ${CTID} konnte nicht gestartet werden."
  fi
  wait_for_container

  local env_port=""
  env_port=$(ct_read_env "$CTID" PORT)
  if [[ "$env_port" =~ ^[0-9]+$ ]] && (( env_port >= 1024 && env_port <= 65535 )); then
    APP_PORT="$env_port"
  fi

  resolve_upstream_version
  msg_info "Aktualisiere ${APP_NAME} auf ${APP_VERSION} (Konfiguration/Daten bleiben erhalten)"
  push_and_run_inner 1
  verify_installation

  local setup_code=""
  setup_code=$(ct_read_env "$CTID" SETUP_CODE)
  print_summary "update" "$setup_code"
}

# ── Status ──────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  resolve_existing_ctid
  pct status "$CTID" &>/dev/null || die "Container ${CTID} existiert nicht."

  local state="stopped" ip="" svc="inactive" health="000" root="000" version="" setup_code="" env_port=""
  if container_running; then
    state="running"
    svc=$(pct exec "$CTID" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
    ip=$(pct exec "$CTID" -- hostname -I 2>/dev/null | tr ' ' '\n' | sed -n '1p' || true)
    version=$(pct exec "$CTID" -- sh -c "git -c safe.directory='${APP_DIR}' -C '${APP_DIR}' describe --tags --always 2>/dev/null" 2>/dev/null | tr -d '\r' || true)
    setup_code=$(ct_read_env "$CTID" SETUP_CODE)
    env_port=$(ct_read_env "$CTID" PORT)
    if [[ "$env_port" =~ ^[0-9]+$ ]] && (( env_port >= 1024 && env_port <= 65535 )); then
      APP_PORT="$env_port"
    fi
    if [ -n "$ip" ]; then
      health=$(http_code "http://${ip}:${APP_PORT}${HEALTH_PATH}")
      root=$(http_code "http://${ip}:${APP_PORT}/")
    fi
  fi

  printf '  Container : %s (%s)\n' "$CTID" "$APP_SLUG"
  printf '  Zustand   : %s\n' "$state"
  printf '  Service   : %s (%s)\n' "$svc" "$SERVICE_NAME"
  printf '  IP        : %s\n' "${ip:-<keine>}"
  printf '  Version   : %s\n' "${version:-<unbekannt>}"
  printf '  Health    : %s -> http://%s:%s%s\n' "$health" "${ip:-<ip>}" "$APP_PORT" "$HEALTH_PATH"
  printf '  Web-UI    : %s -> http://%s:%s/\n' "$root" "${ip:-<ip>}" "$APP_PORT"
  if [ "$state" = "running" ] && [ -n "$setup_code" ]; then
    printf '  Setup-URL : http://%s:%s/#setup=%s (nur solange kein Admin existiert)\n' "$ip" "$APP_PORT" "$setup_code"
  fi
  printf '  Daten     : %s/data (SQLite + Uploads)\n' "$APP_DIR"

  if [ "$state" = "running" ] && [ "$svc" = "active" ] && [ "$health" = "200" ]; then
    exit 0
  fi
  exit 1
}

# ── Uninstall ───────────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Uninstall"
  resolve_existing_ctid
  pct status "$CTID" &>/dev/null || die "Container ${CTID} existiert nicht."
  if (( ! ASSUME_YES )); then
    if (( NON_INTERACTIVE )); then
      die "Uninstall im non-interactive Modus benötigt --yes."
    fi
    if ! ask_yes_no "Container ${CTID} (${APP_NAME}) inkl. aller Daten wirklich löschen?" n; then
      msg_info "Abgebrochen."
      exit 0
    fi
  fi
  if container_running; then
    stop_ct_for_destroy "$CTID"
  fi
  pct destroy "$CTID" --purge >/dev/null || die "Container ${CTID} konnte nicht entfernt werden."
  msg_ok "Container ${CTID} (${APP_NAME}) entfernt."
}

# ── Install ─────────────────────────────────────────────────────────────────
resolve_sshkey() {
  [ -n "$CT_SSHKEY" ] || return 0
  if [[ "$CT_SSHKEY" =~ ^https?:// ]]; then
    local dest="${WORK_DIR}/sshkey.pub"
    curl -fsSL --max-time 20 -o "$dest" "$CT_SSHKEY" || die "SSH-Key konnte nicht geladen werden: ${CT_SSHKEY}"
    CT_SSHKEY="$dest"
  fi
  [ -f "$CT_SSHKEY" ] || die "SSH-Key-Datei nicht gefunden: ${CT_SSHKEY}"
}

do_install() {
  CURRENT_STAGE="Installation"

  # Bestehenden Container finden -> Update anbieten (oder mit --force neu anlegen).
  if [ -n "$CTID" ]; then
    if pct status "$CTID" &>/dev/null; then
      local existing_host=""
      existing_host=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^hostname:/ { print $2; exit }' || true)
      if [ "$existing_host" = "$APP_SLUG" ]; then
        if (( FORCE )); then
          confirm_force_destroy "$CTID"
        else
          msg_info "Container '${APP_SLUG}' existiert bereits (${CTID}) – Update-Modus"
          do_update
          return 0
        fi
      else
        die "CT ${CTID} existiert bereits (Hostname: '${existing_host:-unbekannt}') – andere --id wählen."
      fi
    fi
  else
    local existing=""
    existing=$(find_ct_by_hostname)
    if [ -n "$existing" ]; then
      CTID="$existing"
      if (( FORCE )); then
        confirm_force_destroy "$CTID"
      else
        msg_info "Container '${APP_SLUG}' existiert bereits (${CTID}) – Update-Modus"
        do_update
        return 0
      fi
    fi
  fi

  if [ -z "$CTID" ]; then
    CTID=$(next_free_id)
  fi

  # Interaktive Abfragen (Defaults in Klammern).
  if (( ! NON_INTERACTIVE )); then
    local input=""
    ask "Container-ID" "$CTID" input
    while ! validate_ctid "$input"; do
      ask "Container-ID" "$CTID" input
    done
    CTID="$input"

    ask "CPU-Kerne" "$CPU" CPU
    ask "RAM in MB" "$RAM" RAM
    ask "Swap in MB" "$SWAP" SWAP
    ask "Disk in GB" "$DISK" DISK

    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
      UNPRIV=1
    else
      UNPRIV=0
      msg_warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi

    ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
    if [ -n "$STATIC_IP" ] && [ "$STATIC_IP" != "dhcp" ]; then
      ask "Gateway" "$GATEWAY" GATEWAY
    fi
    ask "HTTP-Port" "$APP_PORT" APP_PORT
    ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
  fi

  if [ -z "$CT_PASSWORD" ]; then
    CT_PASSWORD=$(gen_secret_hex)
  fi
  if [ -z "$SETUP_CODE" ]; then
    SETUP_CODE=$(gen_secret_hex)
  fi

  validate_args
  validate_ctid "$CTID" || exit 1
  resolve_sshkey
  resolve_upstream_version

  select_storage
  select_template
  create_container
  wait_for_container
  push_and_run_inner 0
  verify_installation

  local setup_code=""
  setup_code=$(ct_read_env "$CTID" SETUP_CODE)
  if [ -z "$setup_code" ]; then setup_code="$SETUP_CODE"; fi
  print_summary "install" "$setup_code"
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  if (( DEBUG )); then set -x; fi
  require_root
  detect_local_checkout
  validate_args
  WORK_DIR=$(mktemp -d)

  case "$ACTION" in
    update)    do_update; exit 0 ;;
    status)    status_script; exit 0 ;;
    uninstall) uninstall_script; exit 0 ;;
    install)   do_install ;;
  esac
}

main "$@"
