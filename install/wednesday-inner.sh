#!/usr/bin/env bash
# =============================================================================
#  Wednesday – In-Container-Setup (läuft im LXC, nicht auf dem Proxmox-Host)
#  WEDNESDAY-INNER-VERSION 1
#
#  Installiert bzw. aktualisiert Wednesday (https://github.com/InaGavazova/wednesday):
#    - Node.js 24 LTS von nodejs.org (SHA256 gegen SHASUMS256.txt geprüft) -> /opt/node
#    - App-Code als Git-Ref (Release-Tag oder main) -> /opt/wednesday
#    - .env mit HOST=0.0.0.0, PORT, TZ, DB_FILE, UPLOAD_DIR, SETUP_CODE
#    - npm ci --omit=dev + npm run build (public/app.js, public/wednesday-mcp.mjs)
#    - gehärtete systemd-Unit wednesday.service (User wednesday, ProtectSystem=strict)
#  Update (UPDATE=1) erhält .env, data/ und backups/ unverändert.
# =============================================================================
set -Eeuo pipefail

export PATH="/opt/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive
export LANG="${LANG:-C.UTF-8}"
export LC_ALL="${LC_ALL:-C.UTF-8}"

APP_DIR="${APP_DIR:-/opt/wednesday}"
APP_USER="${APP_USER:-wednesday}"
APP_PORT="${APP_PORT:-4000}"
SERVICE_NAME="${SERVICE_NAME:-wednesday}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
NODE_DIR="${NODE_DIR:-/opt/node}"
BIN_LINK_DIR="${BIN_LINK_DIR:-/usr/local/bin}"
NODE_MAJOR="${NODE_MAJOR:-24}"
NODE_DIST_BASE="${NODE_DIST_BASE:-https://nodejs.org/dist}"
UPSTREAM_GIT="${UPSTREAM_GIT:-https://github.com/InaGavazova/wednesday.git}"
REF="${REF:-main}"
PUBLIC_URL="${PUBLIC_URL:-}"
TZ_NAME="${TZ_NAME:-Europe/Berlin}"
SETUP_CODE="${SETUP_CODE:-}"
UPDATE="${UPDATE:-0}"
DEBUG="${DEBUG:-0}"
NETWORK_TRIES="${NETWORK_TRIES:-45}"
NETWORK_SLEEP="${NETWORK_SLEEP:-2}"
APT_RETRY_SLEEP="${APT_RETRY_SLEEP:-10}"
WORK_DIR=""

info() { echo "[INFO] $*"; }
ok()   { echo "[ OK ] $*"; }
warn() { echo "[WARN] $*" >&2; }
die()  { echo "[FAIL] $*" >&2; exit 1; }
header() { echo; echo "━━━ $* ━━━"; }

cleanup() {
  if [ -n "${WORK_DIR:-}" ] && [ -d "${WORK_DIR:-}" ]; then
    rm -rf "$WORK_DIR" || true
  fi
}
trap cleanup EXIT

on_error() {
  local code=$1 line=$2 cmd=$3
  trap - ERR
  set +e
  {
    echo
    echo "==================== FEHLER (In-Container-Setup) ===================="
    echo "Exit-Code : $code"
    echo "Zeile     : $line"
    echo "Befehl    : $cmd"
    echo "Update    : ${UPDATE:-?}"
    echo "App-Dir   : ${APP_DIR:-?}"
    echo "Ref       : ${REF:-?}"
    echo "====================================================================="
  } >&2
  exit "$code"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

validate_inputs() {
  [ -n "$APP_DIR" ] && [ "$APP_DIR" != "/" ] && [[ "$APP_DIR" == /* ]] \
    || die "Ungültiges APP_DIR: ${APP_DIR}"
  [ -n "$NODE_DIR" ] && [ "$NODE_DIR" != "/" ] && [[ "$NODE_DIR" == /* ]] \
    || die "Ungültiges NODE_DIR: ${NODE_DIR}"
  [ -n "$SYSTEMD_DIR" ] && [ "$SYSTEMD_DIR" != "/" ] && [[ "$SYSTEMD_DIR" == /* ]] \
    || die "Ungültiges SYSTEMD_DIR: ${SYSTEMD_DIR}"
  [[ "$APP_PORT" =~ ^[0-9]+$ ]] || die "Ungültiger APP_PORT: ${APP_PORT}"
  if (( APP_PORT < 1024 || APP_PORT > 65535 )); then
    die "APP_PORT muss zwischen 1024 und 65535 liegen (ist ${APP_PORT})."
  fi
  [[ "$NODE_MAJOR" =~ ^[0-9]+$ ]] && (( NODE_MAJOR >= 22 )) \
    || die "Ungültige NODE_MAJOR: ${NODE_MAJOR} (benötigt >= 22)"
  [[ "$REF" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,64}$ ]] \
    || die "Ungültige REF: ${REF}"
  [[ "$UPDATE" =~ ^[01]$ ]] || die "UPDATE muss 0 oder 1 sein (ist ${UPDATE})."
  [[ "$SERVICE_NAME" =~ ^[a-z0-9-]+$ ]] || die "Ungültiger SERVICE_NAME: ${SERVICE_NAME}"
  if [ -n "$SETUP_CODE" ] && ! [[ "$SETUP_CODE" =~ ^[A-Za-z0-9_-]{6,128}$ ]]; then
    die "Ungültiger SETUP_CODE (6–128 Zeichen: A-Z a-z 0-9 _ -)."
  fi
  if [ -n "$TZ_NAME" ] && ! [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+/.-]+$ ]]; then
    die "Ungültige TZ_NAME: ${TZ_NAME}"
  fi
  if [ -n "$PUBLIC_URL" ]; then
    PUBLIC_URL="${PUBLIC_URL%/}"
    [[ "$PUBLIC_URL" =~ ^https?://[^[:space:]]+$ ]] \
      || die "Ungültige PUBLIC_URL: ${PUBLIC_URL} (erwartet http://… oder https://…)"
  fi
}

gen_code() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 8
  else
    od -An -N8 -tx1 /dev/urandom | tr -d ' \n'
  fi
}

wait_for_network() {
  local i
  for ((i = 1; i <= NETWORK_TRIES; i++)); do
    if getent hosts github.com >/dev/null 2>&1 && getent hosts nodejs.org >/dev/null 2>&1; then
      return 0
    fi
    sleep "$NETWORK_SLEEP"
  done
  die "Kein DNS/Netzwerk im Container (github.com/nodejs.org nicht auflösbar) – /etc/resolv.conf prüfen."
}

install_base_packages() {
  header "Basis-Pakete"
  local ok_apt=0 attempt
  for attempt in 1 2 3 4 5; do
    if apt-get update -qq -o Acquire::Retries=3 >/dev/null 2>&1 \
      && apt-get install -y -qq -o Acquire::Retries=3 ca-certificates curl git xz-utils >/dev/null 2>&1; then
      ok_apt=1
      break
    fi
    warn "apt-Versuch ${attempt} fehlgeschlagen (evtl. Lock) – warte ${APT_RETRY_SLEEP} s"
    if [ "$attempt" -lt 5 ]; then sleep "$APT_RETRY_SLEEP"; fi
  done
  if [ "$ok_apt" -ne 1 ]; then
    die "apt-Installation (ca-certificates, curl, git, xz-utils) nach 5 Versuchen fehlgeschlagen."
  fi
  apt-get check >/dev/null || die "apt-get check meldet defekte Abhängigkeiten."
  for bin in curl git tar xz sha256sum; do
    command -v "$bin" >/dev/null 2>&1 || die "Benötigtes Werkzeug fehlt: ${bin}"
  done
  ok "Basis-Pakete installiert"
}

ensure_timezone() {
  [ -n "$TZ_NAME" ] || return 0
  if command -v timedatectl >/dev/null 2>&1; then
    if ! timedatectl set-timezone "$TZ_NAME" >/dev/null 2>&1; then
      warn "Zeitzone ${TZ_NAME} konnte nicht gesetzt werden – .env nutzt TZ trotzdem."
    fi
  fi
}

ensure_user() {
  if id -u "$APP_USER" >/dev/null 2>&1; then
    return 0
  fi
  info "Lege Systembenutzer ${APP_USER} an"
  # Kein --create-home: /opt/wednesday wird gleich von git clone angelegt; die
  # Skeleton-Dateien aus /etc/skel würden clone sonst als "nicht leer" blockieren.
  useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$APP_USER" \
    || die "Benutzer ${APP_USER} konnte nicht angelegt werden."
}

node_version_ok() {
  local v maj min
  [ -x "$NODE_DIR/bin/node" ] || return 1
  v=$("$NODE_DIR/bin/node" -v 2>/dev/null || true)
  v="${v#v}"
  [[ "$v" =~ ^([0-9]+)\.([0-9]+)\. ]] || return 1
  maj="${BASH_REMATCH[1]}"
  min="${BASH_REMATCH[2]}"
  if (( maj > 22 )); then return 0; fi
  if (( maj == 22 && min >= 13 )); then return 0; fi
  return 1
}

link_node_bins() {
  mkdir -p "$BIN_LINK_DIR"
  local b
  for b in node npm npx corepack; do
    if [ -e "$NODE_DIR/bin/$b" ]; then
      ln -sf "$NODE_DIR/bin/$b" "$BIN_LINK_DIR/$b"
    fi
  done
}

install_node() {
  header "Node.js"
  if node_version_ok; then
    info "Node.js $("$NODE_DIR/bin/node" -v) bereits vorhanden (>= 22.13)"
    link_node_bins
    return 0
  fi

  local arch node_arch
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  case "$arch" in
    amd64) node_arch="x64" ;;
    arm64) node_arch="arm64" ;;
    *) die "Nicht unterstützte Architektur: ${arch} (unterstützt: amd64, arm64)" ;;
  esac

  local base="${NODE_DIST_BASE}/latest-v${NODE_MAJOR}.x"
  local sums="${WORK_DIR}/node-SHASUMS256.txt"
  info "Lade Node.js ${NODE_MAJOR}.x LTS von nodejs.org (${node_arch})"
  curl -fsSL --retry 3 --max-time 60 -o "$sums" "${base}/SHASUMS256.txt" \
    || die "SHASUMS256.txt konnte nicht geladen werden (${base})."

  local expected="" file=""
  local match
  match=$(LC_ALL=C awk -v a="linux-${node_arch}.tar.xz" '
    $2 ~ /^node-v[0-9]+\.[0-9]+\.[0-9]+-/ && substr($2, length($2) - length(a) + 1) == a {
      print $1, $2; exit
    }' "$sums") || true
  if [ -n "$match" ]; then
    read -r expected file <<< "$match" || true
  fi
  if [ -z "$expected" ] || [ -z "$file" ]; then
    die "Kein Node-Tarball für linux-${node_arch} in SHASUMS256.txt gefunden."
  fi

  local tarball="${WORK_DIR}/${file}"
  curl -fsSL --retry 3 --max-time 300 -o "$tarball" "${base}/${file}" \
    || die "Node-Tarball ${file} konnte nicht geladen werden."

  if ! ( cd "$WORK_DIR" && printf '%s  %s\n' "$expected" "$file" | sha256sum -c - >/dev/null 2>&1 ); then
    die "SHA256-Prüfung des Node-Tarballs fehlgeschlagen (${file})."
  fi
  info "SHA256 geprüft: ${file}"

  local stage="${NODE_DIR}.new.$$"
  rm -rf "$stage"
  mkdir -p "$stage"
  if ! tar -xJf "$tarball" -C "$stage" --strip-components=1; then
    rm -rf "$stage"
    die "Node-Tarball konnte nicht entpackt werden (xz-utils prüfen)."
  fi
  rm -rf "$NODE_DIR"
  mv "$stage" "$NODE_DIR"
  link_node_bins
  node_version_ok || die "Node.js unter ${NODE_DIR} startet nicht oder erfüllt >= 22.13 nicht."
  ok "Node.js $("$NODE_DIR/bin/node" -v) installiert (${NODE_DIR})"
}

clone_or_update() {
  header "App-Code"
  local git_safe=(-c "safe.directory=${APP_DIR}")

  if [ -d "$APP_DIR/.git" ]; then
    info "Bestehender Checkout in ${APP_DIR} – hole ${REF}"
    git "${git_safe[@]}" -C "$APP_DIR" fetch --depth 1 origin "$REF" \
      || die "git fetch von ${REF} fehlgeschlagen (Ref ${REF} existiert nicht?)."
    git "${git_safe[@]}" -C "$APP_DIR" reset --hard FETCH_HEAD \
      || die "git reset auf ${REF} fehlgeschlagen."
    git "${git_safe[@]}" -C "$APP_DIR" clean -fd >/dev/null \
      || die "git clean in ${APP_DIR} fehlgeschlagen."
    return 0
  fi

  if [ "$UPDATE" = "1" ]; then
    die "Update angefordert, aber ${APP_DIR} ist kein Git-Checkout."
  fi
  if [ -d "$APP_DIR" ]; then
    # Skeleton-Dateien (.bashrc/.profile/.bash_logout) aus einer früheren
    # useradd --create-home-Anlage tolerieren und entfernen.
    local non_skel=0 entry name
    for entry in "$APP_DIR"/* "$APP_DIR"/.[!.]* "$APP_DIR"/..?*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      name="${entry##*/}"
      case "$name" in
        .bashrc|.profile|.bash_logout) ;;
        *) non_skel=1 ;;
      esac
    done
    if [ "$non_skel" -eq 0 ]; then
      rm -f "${APP_DIR}/.bashrc" "${APP_DIR}/.profile" "${APP_DIR}/.bash_logout"
    fi
  fi
  if [ -d "$APP_DIR" ] && [ -n "$(ls -A "$APP_DIR" 2>/dev/null || true)" ]; then
    die "${APP_DIR} ist nicht leer und kein Git-Checkout – bitte prüfen und aufräumen."
  fi

  mkdir -p "$(dirname "$APP_DIR")"
  info "Klone ${UPSTREAM_GIT} (${REF}) nach ${APP_DIR}"
  git "${git_safe[@]}" clone --depth 1 --branch "$REF" "$UPSTREAM_GIT" "$APP_DIR" \
    || die "git clone von ${UPSTREAM_GIT} (${REF}) fehlgeschlagen."
}

write_env() {
  local env_file="${APP_DIR}/.env"
  if [ -f "$env_file" ]; then
    info "${env_file} existiert bereits – bleibt unverändert (Konfiguration erhalten)"
  else
    if [ -z "$SETUP_CODE" ]; then
      SETUP_CODE=$(gen_code)
    fi
    {
      printf '# Wednesday – vom Installer erzeugte Konfiguration. Referenz: .env.example im Repo.\n'
      printf 'HOST=0.0.0.0\n'
      printf 'PORT=%s\n' "$APP_PORT"
      printf 'TZ=%s\n' "$TZ_NAME"
      printf 'DB_FILE=data/wednesday.db\n'
      printf 'UPLOAD_DIR=data/uploads\n'
      printf 'SETUP_CODE=%s\n' "$SETUP_CODE"
      if [ -n "$PUBLIC_URL" ]; then
        printf 'PUBLIC_URL=%s\n' "$PUBLIC_URL"
        printf 'TRUST_PROXY=1\n'
      fi
    } > "$env_file"
    info ".env erstellt (${env_file})"
  fi
  chmod 600 "$env_file" || die "Rechte auf ${env_file} konnten nicht gesetzt werden."
  chown "${APP_USER}:${APP_USER}" "$env_file" || die "Besitzer von ${env_file} konnte nicht gesetzt werden."
  mkdir -p "${APP_DIR}/data/uploads" "${APP_DIR}/backups"
  chown -R "${APP_USER}:${APP_USER}" "${APP_DIR}/data" "${APP_DIR}/backups" \
    || die "Datenverzeichnisse konnten nicht übergeben werden."
}

npm_as_app() {
  (
    cd "$APP_DIR" || exit 1
    runuser -u "$APP_USER" -- env \
      HOME="$APP_DIR" \
      NPM_CONFIG_CACHE="/tmp/npm-cache-wednesday" \
      PATH="${NODE_DIR}/bin:${PATH}" \
      "$@"
  )
}

install_and_build_app() {
  header "Abhängigkeiten & Build"
  info "npm ci --omit=dev"
  npm_as_app npm ci --omit=dev --no-audit --no-fund \
    || die "npm ci fehlgeschlagen."
  info "npm run build (esbuild: public/app.js + public/wednesday-mcp.mjs)"
  npm_as_app npm run build \
    || die "npm run build fehlgeschlagen."
  if [ ! -s "${APP_DIR}/public/app.js" ]; then
    die "Build unvollständig: ${APP_DIR}/public/app.js fehlt."
  fi
  if [ ! -s "${APP_DIR}/public/wednesday-mcp.mjs" ]; then
    die "Build unvollständig: ${APP_DIR}/public/wednesday-mcp.mjs fehlt."
  fi
  ok "Build abgeschlossen"
}

write_unit() {
  header "systemd-Unit"
  mkdir -p "$SYSTEMD_DIR"
  local unit="${SYSTEMD_DIR}/${SERVICE_NAME}.service"
  cat > "$unit" <<UNIT
[Unit]
Description=Wednesday - self-hosted work management (boards, Gantt, calendar)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_DIR}
Environment=NODE_ENV=production
Environment=PATH=${NODE_DIR}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${NODE_DIR}/bin/node --disable-warning=ExperimentalWarning --import tsx src/server/index.ts
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${APP_DIR}/data ${APP_DIR}/backups
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
UNIT
  chmod 644 "$unit" || die "Rechte auf ${unit} konnten nicht gesetzt werden."
  ok "Unit geschrieben: ${unit}"
}

reload_service() {
  header "Service starten"
  systemctl daemon-reload || die "systemctl daemon-reload fehlgeschlagen."
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || die "systemctl enable ${SERVICE_NAME} fehlgeschlagen."
  systemctl restart "$SERVICE_NAME" || die "systemctl restart ${SERVICE_NAME} fehlgeschlagen."
  ok "Service ${SERVICE_NAME} aktiviert und gestartet"
}

main() {
  if [ "$DEBUG" = "1" ]; then set -x; fi
  validate_inputs
  WORK_DIR=$(mktemp -d)
  wait_for_network
  install_base_packages
  ensure_timezone
  ensure_user
  install_node
  clone_or_update
  chown -R "${APP_USER}:${APP_USER}" "$APP_DIR" \
    || die "Besitzer von ${APP_DIR} konnte nicht gesetzt werden."
  write_env
  install_and_build_app
  write_unit
  reload_service
  ok "Wednesday (${REF}) ist eingerichtet in ${APP_DIR}"
}

main "$@"
