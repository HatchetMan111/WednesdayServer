#!/usr/bin/env bash
# =============================================================================
#  WednesdayServer – Inner-Script-Tests (ohne LXC, gemockte Umgebung)
#  Testet install/wednesday-inner.sh: frischer Install, .env/Rechte,
#  Node-Download + SHA256, git clone/fetch/reset, npm ci/build, systemd-Unit,
#  Update-Erhalt von .env/data/backups, Fehlerfälle, Validierung.
#  Aufruf: bash harness/inner_test.sh
# =============================================================================
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
INNER="$ROOT/install/wednesday-inner.sh"
[[ -f "$INNER" ]] || { echo "Inner-Script fehlt: $INNER" >&2; exit 1; }

TMP=$(mktemp -d /tmp/wednesday-inner-harness.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
IBIN="$TMP/bin"; FIX="$TMP/fixture"; RUNS="$TMP/runs"
mkdir -p "$IBIN" "$FIX/public" "$FIX/src/server" "$RUNS"

PASSED=0; FAILED=0
OUT=""; RC=0
I_STATE=""; I_APP=""; I_SYSTEMD=""; I_NODE=""; I_BINLINK=""

begin() { echo; echo "── $*"; }
pass() { PASSED=$((PASSED + 1)); echo "  ✔ $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $1"; }
ck_exit() { if [ "$2" = "$1" ]; then pass "Exit $2"; else fail "Exit $2 (erwartet $1)"; fi; }
ck_out() { if printf '%s' "$OUT" | grep -Fq -- "$1"; then pass "Ausgabe enthält: $1"; else fail "Ausgabe fehlt: $1"; fi; }
ck_no_out() { if printf '%s' "$OUT" | grep -Fq -- "$1"; then fail "Ausgabe enthält unerwartet: $1"; else pass "Ausgabe ohne: $1"; fi; }
ck_has() { if [ -f "$2" ] && grep -Fq -- "$1" "$2"; then pass "$3"; else fail "$3 (nicht in ${2##*/}: $1)"; fi; }
ck_lacks() { if [ -f "$2" ] && grep -Fq -- "$1" "$2"; then fail "$3 (doch in ${2##*/}: $1)"; else pass "$3"; fi; }
ck_file() { if [ -f "$1" ]; then pass "${2:-Datei vorhanden}"; else fail "${2:-Datei fehlt} ($1)"; fi; }
ck_no_file() { if [ -f "$1" ]; then fail "${2:-Datei unerwartet} ($1)"; else pass "${2:-Datei nicht vorhanden}"; fi; }
ck_dir() { if [ -d "$1" ]; then pass "${2:-Verzeichnis vorhanden}"; else fail "${2:-Verzeichnis fehlt} ($1)"; fi; }
ck_link() { if [ -L "$1" ]; then pass "${2:-Symlink vorhanden}"; else fail "${2:-Symlink fehlt} ($1)"; fi; }
ck_mode() { local m; m=$(stat -c '%a' "$1" 2>/dev/null || true); if [ "$m" = "$2" ]; then pass "Rechte $1 = $2"; else fail "Rechte $1 = ${m:-?} (erwartet $2)"; fi; }
ck_same() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (vorher/nachher verschieden)"; fi; }

# ── Upstream-Fixture (Minimal-Nachbau des Wednesday-Repos) ─────────────────
cat > "$FIX/package.json" <<'EOF'
{
  "name": "wednesday",
  "version": "1.0.1",
  "private": true,
  "scripts": {
    "build": "esbuild src/client/main.ts --bundle --minify --outfile=public/app.js && esbuild src/mcp/stdio.ts --bundle --outfile=public/wednesday-mcp.mjs",
    "start": "npm run build && node --disable-warning=ExperimentalWarning --import tsx src/server/index.ts"
  }
}
EOF
cat > "$FIX/package-lock.json" <<'EOF'
{"name":"wednesday","version":"1.0.1","lockfileVersion":3,"requires":true,"packages":{}}
EOF
cat > "$FIX/.gitignore" <<'EOF'
node_modules/
data/
backups/
*.db
*.db-*
.env
public/app.js
public/wednesday-mcp.mjs
EOF
printf '<!doctype html><title>%%NAME%%</title>\n' > "$FIX/public/index.html"
printf '/* styles */\n' > "$FIX/public/styles.css"
printf '// wednesday server entry\n' > "$FIX/src/server/index.ts"
printf 'HOST=127.0.0.1\nPORT=4000\n' > "$FIX/.env.example"
printf '1.0.1\n' > "$FIX/VERSION"

# Node-Fixture-Tarballs (echtes tar.xz, Fake-node-Skript)
node_stage="$TMP/nodefix"
for v in x64 arm64; do
  mkdir -p "$node_stage/node-v24.24.0-linux-${v}/bin"
  cat > "$node_stage/node-v24.24.0-linux-${v}/bin/node" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-v" ]; then echo "v24.24.0"; exit 0; fi
if [ "${1:-}" = "--version" ]; then echo "v24.24.0"; exit 0; fi
exit 0
EOF
  chmod +x "$node_stage/node-v24.24.0-linux-${v}/bin/node"
  printf 'fixture\n' > "$node_stage/node-v24.24.0-linux-${v}/README"
  tar -cJf "$FIX/node-v24.24.0-linux-${v}.tar.xz" -C "$node_stage" "node-v24.24.0-linux-${v}"
done
( cd "$FIX" && sha256sum node-v24.24.0-linux-x64.tar.xz node-v24.24.0-linux-arm64.tar.xz > SHASUMS256.txt )

# ── Mocks ───────────────────────────────────────────────────────────────────
cat > "$IBIN/apt-get" <<'MOCK'
#!/usr/bin/env bash
echo "apt-get $*" >> "${MOCK_STATE:?}/apt.log"
if [ "${MOCK_APT_FAIL:-0}" = "1" ]; then exit 100; fi
exit 0
MOCK

cat > "$IBIN/id" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ] && [ "${2:-}" = "wednesday" ]; then
  if [ -f "${MOCK_STATE:?}/user-created" ]; then echo 999; exit 0; else exit 1; fi
fi
exec /usr/bin/id "$@"
MOCK

cat > "$IBIN/useradd" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
echo "useradd $*" >> "$STATE/useradd.log"
touch "$STATE/user-created"
exit 0
MOCK

cat > "$IBIN/chown" <<'MOCK'
#!/usr/bin/env bash
echo "chown $*" >> "${MOCK_STATE:?}/chown.log"
exit 0
MOCK

cat > "$IBIN/runuser" <<'MOCK'
#!/usr/bin/env bash
echo "runuser $*" >> "${MOCK_STATE:?}/runuser.log"
while (( $# > 0 )); do
  case "$1" in
    -u) shift 2 ;;
    --) shift; break ;;
    *) break ;;
  esac
done
exec "$@"
MOCK

cat > "$IBIN/systemctl" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
echo "systemctl $*" >> "$STATE/systemctl.log"
if [ -n "${MOCK_SYSTEMCTL_FAIL:-}" ] && [[ "$*" == *"$MOCK_SYSTEMCTL_FAIL"* ]]; then
  echo "mock systemctl failure" >&2
  exit 1
fi
exit 0
MOCK

cat > "$IBIN/timedatectl" <<'MOCK'
#!/usr/bin/env bash
echo "timedatectl $*" >> "${MOCK_STATE:?}/timedatectl.log"
exit 0
MOCK

cat > "$IBIN/dpkg" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "--print-architecture" ]; then echo "${MOCK_ARCH:-amd64}"; exit 0; fi
exit 0
MOCK

cat > "$IBIN/getent" <<'MOCK'
#!/usr/bin/env bash
if [ "${MOCK_NO_NET:-0}" = "1" ]; then exit 2; fi
exit 0
MOCK

cat > "$IBIN/openssl" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "rand" ]; then echo "${MOCK_SECRET:-innergen12345678}"; exit 0; fi
exit 0
MOCK

cat > "$IBIN/curl" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"; FIX="${MOCK_FIXTURE:?}"
out=""; url=""; args=("$@"); i=0; n=0
while (( i < ${#args[@]} )); do
  a="${args[$i]}"; n=$((i + 1))
  case "$a" in
    -o) out="${args[$n]:-}"; i=$((i+2)) ;;
    --max-time|--retry) i=$((i+2)) ;;
    http://*|https://*) url="$a"; i=$((i+1)) ;;
    *) i=$((i+1)) ;;
  esac
done
echo "curl ${url} -> ${out}" >> "$STATE/curl.log"
case "$url" in
  *SHASUMS256.txt)
    if [ "${MOCK_SUMS_FAIL:-0}" = "1" ]; then exit 22; fi
    if [ "${MOCK_BAD_SUM:-0}" = "1" ]; then
      sed 's/^[0-9a-f]\{64\}/0000000000000000000000000000000000000000000000000000000000000000/' \
        "$FIX/SHASUMS256.txt" > "$out"
    else
      cp "$FIX/SHASUMS256.txt" "$out"
    fi
    exit 0 ;;
  *.tar.xz)
    if [ "${MOCK_TAR_FAIL:-0}" = "1" ]; then exit 22; fi
    base="${url##*/}"
    if [ -f "$FIX/$base" ]; then cp "$FIX/$base" "$out"; exit 0; fi
    exit 22 ;;
esac
exit 22
MOCK

cat > "$IBIN/git" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"; FIX="${MOCK_FIXTURE:?}"
echo "git $*" >> "$STATE/git.log"
args=("$@"); i=0; sub=""; repo=""; j=0
while (( i < ${#args[@]} )); do
  a="${args[$i]}"; j=$((i + 1))
  case "$a" in
    -c) i=$((i+2)) ;;
    -C) repo="${args[$j]:-}"; i=$((i+2)) ;;
    *) sub="$a"; break ;;
  esac
done
case "$sub" in
  clone)
    if [ "${MOCK_GIT_FAIL:-}" = "clone" ]; then exit 128; fi
    last=$(( ${#args[@]} - 1 ))
    dest="${args[$last]:-}"
    mkdir -p "$dest"
    cp -a "$FIX/." "$dest/"
    mkdir -p "$dest/.git"; echo "fixture" > "$dest/.git/HEAD"
    exit 0 ;;
  fetch)
    if [ "${MOCK_GIT_FAIL:-}" = "fetch" ]; then exit 128; fi
    exit 0 ;;
  reset)
    if [ "${MOCK_GIT_FAIL:-}" = "reset" ]; then exit 128; fi
    [ -n "$repo" ] || repo="$PWD"
    cp "$FIX/package.json" "$repo/package.json"
    printf '%s\n' "${MOCK_RESET_VERSION:-1.0.2}" > "$repo/VERSION"
    exit 0 ;;
  clean) exit 0 ;;
  *) exit 0 ;;
esac
MOCK

cat > "$IBIN/npm" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
echo "npm(${PWD}) $*" >> "$STATE/npm.log"
case " $* " in
  *" ci "*)
    if [ "${MOCK_NPM_CI_FAIL:-0}" = "1" ]; then exit 1; fi
    mkdir -p "$PWD/node_modules/.bin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$PWD/node_modules/.bin/esbuild"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$PWD/node_modules/.bin/tsx"
    chmod +x "$PWD/node_modules/.bin/esbuild" "$PWD/node_modules/.bin/tsx"
    exit 0 ;;
  *" run build "*)
    if [ "${MOCK_BUILD_FAIL:-0}" = "1" ]; then exit 1; fi
    printf '// bundled app\n' > "$PWD/public/app.js"
    if [ "${MOCK_BUILD_INCOMPLETE:-0}" != "1" ]; then
      printf '// mcp bundle\n' > "$PWD/public/wednesday-mcp.mjs"
    fi
    exit 0 ;;
esac
exit 0
MOCK

chmod +x "$IBIN"/*
export PATH="$IBIN:$PATH"
export MOCK_FIXTURE="$FIX"
export MOCK_SECRET="innergen12345678"

# Inner-Skript mit Mock-PATH testen
sed "s|^export PATH=.*|export PATH=\"${IBIN}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\"|" \
  "$INNER" > "$TMP/inner-under-test.sh"
grep -Fq "WEDNESDAY-INNER-VERSION" "$TMP/inner-under-test.sh" || { echo "Marker fehlt"; exit 1; }

# run_inner <name> [VAR=VAL ...]  – KEEP_WORK=1, PRE_NODE=good|old, PRE_APP_DIRTY=1 als Shell-Variablen davor setzen
run_inner() {
  local name=$1; shift
  local work="$RUNS/$name"
  if [ "${KEEP_WORK:-0}" != "1" ]; then rm -rf "$work"; fi
  mkdir -p "$work/state" "$work/systemd" "$work/binlink"
  I_STATE="$work/state"; I_APP="$work/app"; I_SYSTEMD="$work/systemd"; I_NODE="$work/node"; I_BINLINK="$work/binlink"
  if [ "${PRE_NODE:-}" = "good" ]; then
    mkdir -p "$I_NODE/bin"
    printf '#!/usr/bin/env bash\necho v24.24.0\n' > "$I_NODE/bin/node"; chmod +x "$I_NODE/bin/node"
  elif [ "${PRE_NODE:-}" = "old" ]; then
    mkdir -p "$I_NODE/bin"
    printf '#!/usr/bin/env bash\necho v20.10.0\n' > "$I_NODE/bin/node"; chmod +x "$I_NODE/bin/node"
  fi
  if [ "${PRE_APP_DIRTY:-0}" = "1" ]; then
    mkdir -p "$I_APP"; echo "junk" > "$I_APP/junk.txt"
  fi
  if [ "${PRE_APP_SKEL:-0}" = "1" ]; then
    mkdir -p "$I_APP"
    printf '# skel\n' > "$I_APP/.bashrc"
    printf '# skel\n' > "$I_APP/.profile"
    printf '# skel\n' > "$I_APP/.bash_logout"
  fi
  local -a vars=(
    "MOCK_STATE=$I_STATE"
    "APP_DIR=$I_APP"
    "SYSTEMD_DIR=$I_SYSTEMD"
    "NODE_DIR=$I_NODE"
    "BIN_LINK_DIR=$I_BINLINK"
    "APP_USER=wednesday"
    "APP_PORT=4000"
    "REF=v1.0.1"
    "SETUP_CODE=abc123def4567890"
    "PUBLIC_URL="
    "TZ_NAME=Europe/Berlin"
    "UPDATE=0"
    "NODE_MAJOR=24"
    "NODE_DIST_BASE=https://nodejs.org/dist"
    "NETWORK_TRIES=2"
    "NETWORK_SLEEP=0"
    "APT_RETRY_SLEEP=0"
    "DEBUG=0"
  )
  vars+=("$@")
  OUT=$(cd "$work" && timeout 40 env "${vars[@]}" bash "$TMP/inner-under-test.sh" 2>&1); RC=$?
  return 0
}

# ═════════════════════════════════════════════════════════════════════════
begin "1) Frischer Install (Standard)"
run_inner fresh SETUP_CODE=abc123def4567890
ck_exit 0 "$RC"
ck_out "SHA256 geprüft: node-v24.24.0-linux-x64.tar.xz"
ck_out "Node.js v24.24.0 installiert"
ck_out ".env erstellt"
ck_out "Build abgeschlossen"
ck_out "Unit geschrieben"
ck_out "Service wednesday aktiviert und gestartet"
ck_out "Wednesday (v1.0.1) ist eingerichtet"

ck_file "$I_NODE/bin/node" "Node-Binary installiert"
ck_link "$I_BINLINK/node" "Symlink /usr/local/bin/node"
ck_file "$I_APP/.env" ".env vorhanden"
ck_mode "$I_APP/.env" 600
ck_has "HOST=0.0.0.0" "$I_APP/.env" ".env HOST=0.0.0.0"
ck_has "PORT=4000" "$I_APP/.env" ".env PORT=4000"
ck_has "TZ=Europe/Berlin" "$I_APP/.env" ".env TZ"
ck_has "DB_FILE=data/wednesday.db" "$I_APP/.env" ".env DB_FILE"
ck_has "UPLOAD_DIR=data/uploads" "$I_APP/.env" ".env UPLOAD_DIR"
ck_has "SETUP_CODE=abc123def4567890" "$I_APP/.env" ".env SETUP_CODE"
ck_lacks "PUBLIC_URL" "$I_APP/.env" ".env ohne PUBLIC_URL"
ck_lacks "TRUST_PROXY" "$I_APP/.env" ".env ohne TRUST_PROXY"
ck_dir "$I_APP/data/uploads" "data/uploads angelegt"
ck_dir "$I_APP/backups" "backups angelegt"
ck_file "$I_APP/public/app.js" "Build: public/app.js"
ck_file "$I_APP/public/wednesday-mcp.mjs" "Build: public/wednesday-mcp.mjs"
ck_file "$I_APP/node_modules/.bin/esbuild" "node_modules vorhanden"

ck_has "apt-get install" "$I_STATE/apt.log" "apt-get install aufgerufen"
ck_has "ca-certificates" "$I_STATE/apt.log" "apt: ca-certificates"
ck_has "curl" "$I_STATE/apt.log" "apt: curl"
ck_has "git" "$I_STATE/apt.log" "apt: git"
ck_has "xz-utils" "$I_STATE/apt.log" "apt: xz-utils"
ck_has "timedatectl set-timezone Europe/Berlin" "$I_STATE/timedatectl.log" "Zeitzone gesetzt"
ck_has "useradd --system" "$I_STATE/useradd.log" "Systemuser angelegt"
ck_lacks "--create-home" "$I_STATE/useradd.log" "useradd ohne --create-home (keine skel-Dateien)"
ck_has "--shell /usr/sbin/nologin" "$I_STATE/useradd.log" "User ohne Login-Shell"
ck_has "chown -R wednesday:wednesday $I_APP" "$I_STATE/chown.log" "App-Dir übergeben"
ck_has "chown wednesday:wednesday $I_APP/.env" "$I_STATE/chown.log" ".env übergeben"
ck_has "https://nodejs.org/dist/latest-v24.x/SHASUMS256.txt" "$I_STATE/curl.log" "Node SHASUMS geladen"
ck_has "node-v24.24.0-linux-x64.tar.xz" "$I_STATE/curl.log" "Node-Tarball x64 geladen"
ck_has "clone --depth 1 --branch v1.0.1 https://github.com/InaGavazova/wednesday.git" "$I_STATE/git.log" "git clone mit Release-Tag"
ck_has "npm($I_APP) ci --omit=dev --no-audit --no-fund" "$I_STATE/npm.log" "npm ci --omit=dev im App-Dir"
ck_has "npm($I_APP) run build" "$I_STATE/npm.log" "npm run build im App-Dir"
ck_has "runuser -u wednesday --" "$I_STATE/runuser.log" "npm lief als Dienstuser"
ck_has "systemctl daemon-reload" "$I_STATE/systemctl.log" "systemctl daemon-reload"
ck_has "systemctl enable wednesday" "$I_STATE/systemctl.log" "systemctl enable"
ck_has "systemctl restart wednesday" "$I_STATE/systemctl.log" "systemctl restart"

UNIT="$I_SYSTEMD/wednesday.service"
ck_file "$UNIT" "systemd-Unit geschrieben"
ck_has "After=network-online.target" "$UNIT" "Unit: After"
ck_has "Wants=network-online.target" "$UNIT" "Unit: Wants"
ck_has "User=wednesday" "$UNIT" "Unit: User"
ck_has "Group=wednesday" "$UNIT" "Unit: Group"
ck_has "WorkingDirectory=$I_APP" "$UNIT" "Unit: WorkingDirectory"
ck_has "ExecStart=$I_NODE/bin/node --disable-warning=ExperimentalWarning --import tsx src/server/index.ts" "$UNIT" "Unit: ExecStart"
ck_has "Restart=always" "$UNIT" "Unit: Restart=always"
ck_has "RestartSec=3" "$UNIT" "Unit: RestartSec"
ck_has "NoNewPrivileges=true" "$UNIT" "Unit: NoNewPrivileges"
ck_has "PrivateTmp=true" "$UNIT" "Unit: PrivateTmp"
ck_has "ProtectSystem=strict" "$UNIT" "Unit: ProtectSystem=strict"
ck_has "ProtectHome=true" "$UNIT" "Unit: ProtectHome"
ck_has "ReadWritePaths=$I_APP/data $I_APP/backups" "$UNIT" "Unit: ReadWritePaths"
ck_has "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX" "$UNIT" "Unit: RestrictAddressFamilies"
ck_has "WantedBy=multi-user.target" "$UNIT" "Unit: WantedBy"

# ═════════════════════════════════════════════════════════════════════════
begin "2) .env mit PUBLIC_URL, eigenem Port, ohne trailing slash"
run_inner pub APP_PORT=4100 PUBLIC_URL="https://w.example.com/" SETUP_CODE=abc123def4567890
ck_exit 0 "$RC"
ck_has "PORT=4100" "$I_APP/.env" ".env PORT=4100"
ck_has "PUBLIC_URL=https://w.example.com" "$I_APP/.env" "PUBLIC_URL ohne Slash"
ck_lacks "https://w.example.com/" "$I_APP/.env" "kein trailing slash in .env"
ck_has "TRUST_PROXY=1" "$I_APP/.env" "TRUST_PROXY=1 bei PUBLIC_URL"

# ═════════════════════════════════════════════════════════════════════════
begin "3) Setup-Code wird generiert, wenn leer"
run_inner gencode SETUP_CODE=""
ck_exit 0 "$RC"
ck_has "SETUP_CODE=innergen12345678" "$I_APP/.env" "generierter SETUP_CODE in .env"

# ═════════════════════════════════════════════════════════════════════════
begin "4) Node: bereits vorhanden / zu alt / arm64 / Fehler"
PRE_NODE=good run_inner nodegood
ck_exit 0 "$RC"
ck_no_file "$I_STATE/curl.log" "kein Node-Download bei passender Version"
ck_out "bereits vorhanden (>= 22.13)"
ck_link "$I_BINLINK/node" "Symlink trotzdem gesetzt"

PRE_NODE=old run_inner nodeold
ck_exit 0 "$RC"
ck_out "Node.js v24.24.0 installiert"
ck_has "node-v24.24.0-linux-x64.tar.xz" "$I_STATE/curl.log" "zu altes Node ersetzt"

run_inner nodearm MOCK_ARCH=arm64
ck_exit 0 "$RC"
ck_has "node-v24.24.0-linux-arm64.tar.xz" "$I_STATE/curl.log" "arm64-Tarball geladen"

run_inner nodenoarch MOCK_ARCH=riscv64
ck_exit 1 "$RC"
ck_out "Nicht unterstützte Architektur: riscv64"

run_inner nodesumfail MOCK_SUMS_FAIL=1
ck_exit 1 "$RC"
ck_out "SHASUMS256.txt konnte nicht geladen werden"

run_inner nodetarfail MOCK_TAR_FAIL=1
ck_exit 1 "$RC"
ck_out "konnte nicht geladen werden"

run_inner nodesum MOCK_BAD_SUM=1
ck_exit 1 "$RC"
ck_out "SHA256-Prüfung des Node-Tarballs fehlgeschlagen"
ck_no_file "$I_NODE/bin/node" "kein Node bei SHA-Mismatch installiert"

# ═════════════════════════════════════════════════════════════════════════
begin "5) Update erhält .env, data/ und backups/"
run_inner upd SETUP_CODE=abc123def4567890
ck_exit 0 "$RC"
printf 'HOST=127.0.0.1\nPORT=4005\nCUSTOM=keepme\nSETUP_CODE=keepsetupcode1234\n' > "$I_APP/.env"
chmod 600 "$I_APP/.env"
printf 'DBDATA\n' > "$I_APP/data/wednesday.db"
printf 'upload-1\n' > "$I_APP/data/uploads/abc123"
printf 'backup-1\n' > "$I_APP/backups/b1"
env_hash_before=$(sha256sum "$I_APP/.env" | awk '{print $1}')
db_hash_before=$(sha256sum "$I_APP/data/wednesday.db" | awk '{print $1}')
: > "$I_STATE/git.log"; : > "$I_STATE/npm.log"; : > "$I_STATE/systemctl.log"

KEEP_WORK=1 PRE_NODE=good run_inner upd UPDATE=1 REF=v1.0.2 SETUP_CODE=""
ck_exit 0 "$RC"
ck_out "Bestehender Checkout"
ck_out "bleibt unverändert (Konfiguration erhalten)"
ck_has "fetch --depth 1 origin v1.0.2" "$I_STATE/git.log" "git fetch auf v1.0.2"
ck_has "reset --hard FETCH_HEAD" "$I_STATE/git.log" "git reset --hard FETCH_HEAD"
ck_has "clean -fd" "$I_STATE/git.log" "git clean -fd"
ck_has "npm($I_APP) ci --omit=dev" "$I_STATE/npm.log" "Update: npm ci"
ck_has "npm($I_APP) run build" "$I_STATE/npm.log" "Update: npm run build"
ck_has "systemctl restart wednesday" "$I_STATE/systemctl.log" "Update: Service-Restart"
ck_has "1.0.2" "$I_APP/VERSION" "Code auf v1.0.2 aktualisiert"
env_hash_after=$(sha256sum "$I_APP/.env" | awk '{print $1}')
db_hash_after=$(sha256sum "$I_APP/data/wednesday.db" | awk '{print $1}')
ck_same "$env_hash_before" "$env_hash_after" ".env unverändert (Hash)"
ck_same "$db_hash_before" "$db_hash_after" "SQLite-DB unverändert (Hash)"
ck_has "CUSTOM=keepme" "$I_APP/.env" ".env-Konfiguration erhalten"
ck_file "$I_APP/data/uploads/abc123" "Uploads erhalten"
ck_file "$I_APP/backups/b1" "Backups erhalten"
ck_has "SETUP_CODE=keepsetupcode1234" "$I_APP/.env" "SETUP_CODE erhalten"

# Update ohne Checkout
run_inner updnocheckout UPDATE=1
ck_exit 1 "$RC"
ck_out "kein Git-Checkout"

# Frischer Lauf auf nicht-leerem, fremdem Verzeichnis
PRE_APP_DIRTY=1 run_inner dirty
ck_exit 1 "$RC"
ck_out "ist nicht leer und kein Git-Checkout"

# Skeleton-Dateien aus früherer useradd --create-home-Anlage werden toleriert
PRE_APP_SKEL=1 run_inner skel
ck_exit 0 "$RC"
ck_out "ist eingerichtet"
ck_file "$I_APP/package.json" "Clone trotz skel-Dateien erfolgreich"
ck_no_file "$I_APP/.bashrc" "skel-Dateien entfernt"

# Zweiter Lauf (ohne UPDATE-Flag) auf bestehendem Checkout erhält .env
run_inner rerun SETUP_CODE=abc123def4567890
ck_exit 0 "$RC"
printf 'PORT=4000\nSETUP_CODE=oldsetsupcode1234\n' > "$I_APP/.env"
KEEP_WORK=1 PRE_NODE=good run_inner rerun SETUP_CODE=newsetupcode98765 APP_PORT=4999
ck_exit 0 "$RC"
ck_has "SETUP_CODE=oldsetsupcode1234" "$I_APP/.env" "Rerun überschreibt .env nicht"
ck_has "PORT=4000" "$I_APP/.env" "Rerun ändert PORT nicht"

# ═════════════════════════════════════════════════════════════════════════
begin "6) Git-/npm-/Build-/Service-Fehler"
run_inner clonfail MOCK_GIT_FAIL=clone
ck_exit 1 "$RC"
ck_out "git clone von https://github.com/InaGavazova/wednesday.git (v1.0.1) fehlgeschlagen"

run_inner npmcifail MOCK_NPM_CI_FAIL=1
ck_exit 1 "$RC"
ck_out "npm ci fehlgeschlagen"

run_inner buildfail MOCK_BUILD_FAIL=1
ck_exit 1 "$RC"
ck_out "npm run build fehlgeschlagen"

run_inner buildincomplete MOCK_BUILD_INCOMPLETE=1
ck_exit 1 "$RC"
ck_out "Build unvollständig"
ck_out "public/wednesday-mcp.mjs fehlt"

run_inner restartfail MOCK_SYSTEMCTL_FAIL=restart
ck_exit 1 "$RC"
ck_out "systemctl restart wednesday fehlgeschlagen"

run_inner enablefail MOCK_SYSTEMCTL_FAIL=enable
ck_exit 1 "$RC"
ck_out "systemctl enable wednesday fehlgeschlagen"

# ═════════════════════════════════════════════════════════════════════════
begin "7) Netzwerk / apt"
run_inner nonet MOCK_NO_NET=1
ck_exit 1 "$RC"
ck_out "Kein DNS/Netzwerk im Container"

run_inner aptfail MOCK_APT_FAIL=1
ck_exit 1 "$RC"
ck_out "apt-Installation (ca-certificates, curl, git, xz-utils) nach 5 Versuchen fehlgeschlagen"
attempts=$(grep -c 'apt-get update' "$I_STATE/apt.log" 2>/dev/null || echo 0)
ck_same "5" "$attempts" "5 apt-Versuche vor Abbruch"

# ═════════════════════════════════════════════════════════════════════════
begin "8) Eingabe-Validierung"
run_inner badport APP_PORT=80
ck_exit 1 "$RC"; ck_out "APP_PORT muss zwischen 1024 und 65535"
run_inner badport2 APP_PORT=abc
ck_exit 1 "$RC"; ck_out "Ungültiger APP_PORT"
run_inner badurl PUBLIC_URL=kein-url
ck_exit 1 "$RC"; ck_out "Ungültige PUBLIC_URL"
run_inner badcode SETUP_CODE=ab
ck_exit 1 "$RC"; ck_out "Ungültiger SETUP_CODE"
run_inner badref 'REF=bad ref'
ck_exit 1 "$RC"; ck_out "Ungültige REF"
run_inner badupdate UPDATE=2
ck_exit 1 "$RC"; ck_out "UPDATE muss 0 oder 1 sein"
run_inner badtz 'TZ_NAME=bad tz'
ck_exit 1 "$RC"; ck_out "Ungültige TZ_NAME"
run_inner badnode NODE_MAJOR=20
ck_exit 1 "$RC"; ck_out "Ungültige NODE_MAJOR: 20"
run_inner badappdir APP_DIR=/
ck_exit 1 "$RC"; ck_out "Ungültiges APP_DIR"

# ═════════════════════════════════════════════════════════════════════════
echo
echo "═══ Inner-Harness: ${PASSED} bestanden, ${FAILED} fehlgeschlagen ═══"
[ "$FAILED" -eq 0 ]
