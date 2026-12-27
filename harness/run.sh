#!/usr/bin/env bash
# =============================================================================
#  WednesdayServer – Mock-Harness (Host-Installer)
#  Testet install/wednesday.sh gegen gemockte Proxmox-Umgebung (pct, pvesm,
#  pveam, pvesh, qm, curl, wget, git, dpkg, openssl) ohne echten PVE-Host.
#  Aufruf: bash harness/run.sh
# =============================================================================
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/wednesday.sh"
INNER="$ROOT/install/wednesday-inner.sh"
[[ -f "$SCRIPT" && -f "$INNER" ]] || { echo "Installer-Dateien fehlen" >&2; exit 1; }

TMP=$(mktemp -d /tmp/wednesday-harness.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"; STATE="$TMP/state"
mkdir -p "$BIN" "$STATE"

PASSED=0; FAILED=0
OUT=""; RC=0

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

run_case() { # <name> <expected_exit> <cmd...>
  local name="$1" expected="$2"; shift 2
  local out rc
  out=$(timeout 60 "$@" 2>&1); rc=$?
  OUT="$out"; RC=$rc
  if [ "$rc" -eq "$expected" ]; then
    pass "$name (Exit $rc)"
  else
    fail "$name (Exit $rc, erwartet $expected)"
    printf '%s\n' "$out" | tail -n 25 | sed 's/^/      /'
  fi
  return 0
}

reset_state() { rm -f "$STATE"/* 2>/dev/null || true; }

# ── Mocks ───────────────────────────────────────────────────────────────────
cat > "$BIN/pct" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
cmd="${1:-}"; shift || true
echo "pct ${cmd} $*" >> "$STATE/pct.log"
case "$cmd" in
  list)
    echo "VMID       Status     Lock         Name"
    for f in "$STATE"/ct-existing-*; do
      [ -e "$f" ] || continue
      id="${f##*/ct-existing-}"
      [[ "$id" =~ ^[0-9]+$ ]] || continue
      st="running"; [ -f "$STATE/ct-$id-stopped" ] && st="stopped"
      name=$(cat "$f" 2>/dev/null || echo wednesday)
      printf '%s        %s                 %s\n' "$id" "$st" "$name"
    done ;;
  status)
    id="${1:-}"
    if [ -f "$STATE/ct-existing-$id" ]; then
      if [ -f "$STATE/ct-$id-stopped" ]; then echo "status: stopped"; else echo "status: running"; fi
      exit 0
    fi
    echo "Configuration file does not exist" >&2; exit 1 ;;
  create)
    id="$1"; shift
    printf '%s\n' "$*" > "$STATE/ct-$id-create.log"
    host="wednesday"; prev=""
    for w in "$@"; do
      [ "$prev" = "--hostname" ] && host="$w"
      prev="$w"
    done
    printf '%s' "$host" > "$STATE/ct-existing-$id"
    rm -f "$STATE/ct-$id-stopped"
    exit 0 ;;
  set)
    id="${1:-}"; shift || true
    echo "${id} $*" >> "$STATE/set.log"
    exit 0 ;;
  config)
    id="${1:-}"; host="wednesday"
    [ -f "$STATE/ct-existing-$id" ] && host=$(cat "$STATE/ct-existing-$id")
    echo "hostname: $host"
    echo "cores: 2"
    echo "memory: 2048"
    echo "onboot: ${MOCK_ONBOOT:-1}"
    echo "unprivileged: 1"
    echo "rootfs: ${MOCK_ROOTFS_STORAGE:-local-lvm}:vm-${id}-disk-0,size=6G"
    exit 0 ;;
  push)
    id="$1"; src="$2"; dst="$3"; shift 3
    echo "pct push ${id} ${src} ${dst} $*" >> "$STATE/pct-push.log"
    cp "$src" "$STATE/pushed-inner-${id}" 2>/dev/null || true
    exit 0 ;;
  start)
    id="${1:-}"; rm -f "$STATE/ct-$id-stopped"; echo "start ${id}" >> "$STATE/start.log"; exit 0 ;;
  stop)
    id="${1:-}"; echo "stop $*" >> "$STATE/stop.log"
    if [ "${MOCK_STOP_FAIL:-0}" = "1" ]; then exit 0; fi
    touch "$STATE/ct-$id-stopped"; exit 0 ;;
  destroy)
    id="${1:-}"; echo "destroy $*" >> "$STATE/destroy.log"; rm -f "$STATE/ct-existing-$id"; exit 0 ;;
  exec)
    id="${1:-}"; shift || true
    [ "${1:-}" = "--" ] && shift
    cmdline="$*"
    printf 'pct exec %s %s\n' "$id" "$cmdline" >> "$STATE/pct-exec.log"
    if [[ "$cmdline" == *"ip -4 -o addr show dev eth0"* ]]; then
      echo "2: eth0    inet ${MOCK_CT_IP:-10.120.1.88}/24 scope global eth0"; exit 0
    fi
    if [[ "$cmdline" == *"hostname -I"* ]]; then
      echo "${MOCK_CT_IP:-10.120.1.88}"; exit 0
    fi
    if [[ "$cmdline" == *"systemctl is-active"* ]]; then
      if [ "${MOCK_SVC_INACTIVE:-0}" = "1" ]; then echo "inactive"; exit 3; fi
      echo "active"; exit 0
    fi
    if [[ "$cmdline" == *"/opt/wednesday/.env"* ]]; then
      key=""
      if [[ "$cmdline" =~ \^([A-Za-z_][A-Za-z0-9_]*)= ]]; then key="${BASH_REMATCH[1]}"; fi
      if [ -n "$key" ] && [ -f "$STATE/env-$id" ]; then
        val=$(sed -n "s/^${key}=//p" "$STATE/env-$id" 2>/dev/null | head -n1)
        [ -n "$val" ] && printf '%s\n' "$val"
      fi
      exit 0
    fi
    if [[ "$cmdline" == *"describe --tags"* ]]; then
      echo "${MOCK_CT_VERSION:-v1.0.1}"; exit 0
    fi
    if [[ "$cmdline" == *"tail -n 30 /var/log/wednesday-setup.log"* ]]; then
      echo "mock setup log tail"; exit 0
    fi
    if [[ "$cmdline" == *"systemctl status"* || "$cmdline" == *"journalctl"* || "$cmdline" == *"ss -ltnp"* ]]; then
      echo "mock diag: ${cmdline:0:80}"; exit 0
    fi
    if [[ "$cmdline" == *"bash /root/wednesday-inner.sh"* ]]; then
      printf '%s\n' "$cmdline" >> "$STATE/inner-exec.log"
      if [ "${MOCK_INNER_FAIL:-0}" = "1" ]; then echo "mock inner failure" >&2; exit 1; fi
      sc=""; upd=""; ref=""
      if [[ "$cmdline" =~ SETUP_CODE=([A-Za-z0-9_-]+) ]]; then sc="${BASH_REMATCH[1]}"; fi
      if [[ "$cmdline" =~ UPDATE=([01]) ]]; then upd="${BASH_REMATCH[1]}"; fi
      if [[ "$cmdline" =~ REF=([A-Za-z0-9._-]+) ]]; then ref="${BASH_REMATCH[1]}"; fi
      [ -f "$STATE/env-$id" ] || : > "$STATE/env-$id"
      if [ -n "$sc" ]; then
        grep -v '^SETUP_CODE=' "$STATE/env-$id" > "$STATE/env-$id.tmp" 2>/dev/null || true
        echo "SETUP_CODE=${sc}" >> "$STATE/env-$id.tmp"
        mv "$STATE/env-$id.tmp" "$STATE/env-$id"
      fi
      printf 'UPDATE=%s REF=%s\n' "${upd:-0}" "$ref" >> "$STATE/inner-env.log"
      exit 0
    fi
    exit 0 ;;
  *) exit 0 ;;
esac
MOCK

cat > "$BIN/pvesm" <<'MOCK'
#!/usr/bin/env bash
case "${MOCK_PVESM:-host}" in
  thin)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        47526180        23599988   66.82%"
    echo "local-lvm     lvmthin     active       165195776        20000000       145195776   12.11%" ;;
  full)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        70000000         1126168   98.42%"
    echo "local-lvm     lvmthin     active       165195776       164000000         1195776   99.28%" ;;
  bytes)
    echo "Name             Type     Status     Total (bytes)      Used (bytes) Available (bytes)        %"
    echo "local             dir     active      75000000000      50000000000      25000000000   66.67%"
    echo "local-lvm     lvmthin     active      40000000000      30000000000      10000000000   75.00%" ;;
  inactive)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "empty             zfs  inactive       900000000               0       900000000    0.00%"
    echo "local             dir     active        71126168        70000000         1126168   98.42%"
    echo "local-lvm     lvmthin     active       165195776        20000000       145195776   12.11%" ;;
  tiny)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local-lvm     lvmthin     active        20971520         10485760         10485760   50.00%"
    echo "local             dir     active        71126168        45126180        26000000   63.44%" ;;
  explicit)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        45126180        26000000   63.44%"
    echo "empty             zfs  inactive       900000000               0       900000000    0.00%" ;;
  *)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        47526180        23599988   66.82%"
    echo "local-lvm     lvmthin     active       165195776       152508740        12687035   92.32%" ;;
esac
MOCK

cat > "$BIN/pveam" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
case "${1:-}" in
  update) exit 0 ;;
  available)
    if [ "${MOCK_NO_TEMPLATES:-0}" = "1" ]; then
      echo "system          alpine-3.20-default_20240912_amd64.tar.xz"
      exit 0
    fi
    if [ "${MOCK_ONLY_DEBIAN12:-0}" = "1" ]; then
      echo "system          debian-12-standard_12.12-1_amd64.tar.zst"
      echo "system          debian-12-standard_12.12-1_arm64.tar.zst"
    else
      echo "system          debian-12-standard_12.12-1_amd64.tar.zst"
      echo "system          debian-13-standard_13.6-1_amd64.tar.zst"
      echo "system          debian-12-standard_12.12-1_arm64.tar.zst"
      echo "system          debian-13-standard_13.6-1_arm64.tar.zst"
    fi ;;
  download)
    storage="${2:-local}"; tpl="${3:-}"
    echo "$tpl" >> "$STATE/pveam-${storage}" ;;
  list)
    storage="${2:-local}"
    echo "NAME                                                         SIZE"
    if [ -f "$STATE/pveam-${storage}" ]; then
      while IFS= read -r t; do
        [ -n "$t" ] && echo "${storage}:vztmpl/${t}    118.00MB"
      done < "$STATE/pveam-${storage}"
    fi ;;
  *) exit 0 ;;
esac
MOCK

cat > "$BIN/pvesh" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "get /cluster/nextid" ]]; then
  echo "\"${MOCK_NEXTID:-128}\""
  exit 0
fi
exit 0
MOCK

cat > "$BIN/qm" <<'MOCK'
#!/usr/bin/env bash
cmd="${1:-}"; shift || true
case "$cmd" in
  status)
    id="${1:-}"
    if [ -n "${MOCK_VM_CONFLICT:-}" ] && [ "$id" = "$MOCK_VM_CONFLICT" ]; then
      echo "status: running"; exit 0
    fi
    echo "Configuration file does not exist" >&2; exit 1 ;;
  list) echo "VMID       Status     Lock         Name" ;;
  *) exit 0 ;;
esac
MOCK

cat > "$BIN/curl" <<'MOCK'
#!/usr/bin/env bash
out=""; url=""; wfmt=""
args=("$@"); i=0; n=0
while (( i < ${#args[@]} )); do
  a="${args[$i]}"; n=$((i + 1))
  case "$a" in
    -o) out="${args[$n]:-}"; i=$((i+2)) ;;
    -w) wfmt="${args[$n]:-}"; i=$((i+2)) ;;
    --max-time|--retry) i=$((i+2)) ;;
    http://*|https://*) url="$a"; i=$((i+1)) ;;
    *) i=$((i+1)) ;;
  esac
done
emit() {
  if [ -n "$out" ] && [ "$out" != "/dev/null" ]; then printf '%s' "$1" > "$out"; else printf '%s' "$1"; fi
}
case "$url" in
  *api.github.com*)
    if [ "${MOCK_CURL_FAIL:-0}" = "1" ]; then exit 22; fi
    if [ "${MOCK_API_FAIL:-0}" = "1" ]; then exit 22; fi
    tag="${MOCK_LATEST_TAG:-v1.0.1}"
    if [ -n "$out" ] && [ "$out" != "/dev/null" ]; then
      printf '{"tag_name":"%s"}' "$tag" > "$out"
    else
      printf '{"tag_name":"%s"}' "$tag"
    fi
    exit 0 ;;
  *wednesday-inner.sh*)
    if [ "${MOCK_CURL_FAIL:-0}" = "1" ]; then exit 22; fi
    if [ -n "${MOCK_INNER_SRC:-}" ] && [ -f "$MOCK_INNER_SRC" ]; then
      if [ -n "$out" ] && [ "$out" != "/dev/null" ]; then cp "$MOCK_INNER_SRC" "$out"; else cat "$MOCK_INNER_SRC"; fi
      exit 0
    fi
    exit 22 ;;
  *"/api/health"*)
    if [ -n "$wfmt" ]; then
      printf '%s' "${MOCK_HEALTH_CODE:-200}"
    elif [ "${MOCK_HEALTH_CODE:-200}" = "200" ]; then
      body="${MOCK_HEALTH_BODY:-}"
      [ -n "$body" ] || body='{"ok":true,"schema":3}'
      emit "$body"
    else
      exit 22
    fi
    exit 0 ;;
esac
if [[ "$url" == */ ]]; then
  if [ -n "$wfmt" ]; then
    printf '%s' "${MOCK_ROOT_CODE:-200}"
  else
    if [ "${MOCK_SETUP_DONE:-0}" = "1" ]; then
      emit '<html><script>window.WEDNESDAY={"brand":{},"setup":false}</script></html>'
    else
      emit '<html><script>window.WEDNESDAY={"brand":{},"setup":true}</script></html>'
    fi
  fi
  exit 0
fi
if [ -n "$wfmt" ]; then printf '%s' "${MOCK_HTTP_CODE:-200}"; fi
exit 0
MOCK

cat > "$BIN/wget" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
out=""; url=""
while (( $# > 0 )); do
  case "$1" in
    -O|-qLO|-qO) out="${2:-}"; shift 2 ;;
    -q|-L|--no-cache|--no-cookies) shift ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
echo "wget ${url}" >> "$STATE/wget.log"
if [ "${MOCK_WGET_FAIL:-0}" = "1" ]; then exit 1; fi
if [[ "$url" == *wednesday-inner.sh* ]]; then
  if [ -n "$out" ] && [ -n "${MOCK_INNER_SRC:-}" ] && [ -f "$MOCK_INNER_SRC" ]; then
    cp "$MOCK_INNER_SRC" "$out"; exit 0
  fi
  exit 1
fi
exit 0
MOCK

cat > "$BIN/git" <<'MOCK'
#!/usr/bin/env bash
if [[ "$*" == *"ls-remote --tags"* ]]; then
  if [ "${MOCK_LSREMOTE_FAIL:-0}" = "1" ]; then exit 128; fi
  printf '%064d\trefs/tags/v1.0.0\n' 1
  printf '%064d\trefs/tags/v1.0.1\n' 2
  printf '%064d\trefs/tags/v1.0.10\n' 3
  exit 0
fi
exit 0
MOCK

cat > "$BIN/dpkg" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "--print-architecture" ]; then
  echo "${MOCK_ARCH:-amd64}"
  exit 0
fi
exit 0
MOCK

cat > "$BIN/openssl" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "rand" ]; then
  echo "${MOCK_SECRET:-abcdef1234567890}"
  exit 0
fi
exit 0
MOCK

chmod +x "$BIN"/*
export PATH="$BIN:$PATH"
export MOCK_STATE="$STATE" MOCK_INNER_SRC="$INNER"

# INNER_SHA256 im Host-Skript muss zum Inner-Skript passen (Sync-Schutz).
inner_sha=$(sha256sum "$INNER" | awk '{print $1}')
if grep -Fq "INNER_SHA256=\"$inner_sha\"" "$SCRIPT"; then
  pass "INNER_SHA256 im Host-Skript passt zum Inner-Skript"
else
  fail "INNER_SHA256 im Host-Skript veraltet (erwartet $inner_sha)"
fi

# Root-Check im Test überspringen; lokaler Checkout mit Inner-Skript simulieren.
mkdir -p "$TMP/localroot/install"
sed 's/^require_root() {$/require_root() { return 0  # MOCK/' "$SCRIPT" > "$TMP/localroot/install/wednesday.sh"
cp "$INNER" "$TMP/localroot/install/wednesday-inner.sh"
UNDER_TEST="$TMP/localroot/install/wednesday.sh"
mkdir -p "$TMP/remote"
cp "$UNDER_TEST" "$TMP/remote/wednesday.sh"
UNDER_TEST_REMOTE="$TMP/remote/wednesday.sh"

# ═════════════════════════════════════════════════════════════════════════
begin "1) --help / unbekannte Optionen / fehlende Werte"
run_case "help" 0 bash "$UNDER_TEST" --help
ck_out "--non-interactive"
ck_out "--setup-code"
ck_out "--public-url"
run_case "unbekannte Option" 1 bash "$UNDER_TEST" --gibtsnicht
ck_out "Unbekannte Option: --gibtsnicht"
run_case "fehlender Wert" 1 bash "$UNDER_TEST" --id
ck_out "benötigt einen Wert"

# ═════════════════════════════════════════════════════════════════════════
begin "2) Standard-Install (DHCP, Thin-Pool ohne Reserve -> local)"
reset_state
run_case "install default" 0 env CTID=128 CT_PASSWORD=rootpw123 bash "$UNDER_TEST" --non-interactive
ck_out "Storage automatisch gewählt: local (22.5 GB frei)"
ck_out "Thin-Pool hatte nicht genug Platz/Reserve"
ck_out "Template: local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
ck_out "Container-IP: 10.120.1.88"
ck_out "systemd-Unit wednesday ist aktiv"
ck_out "Healthcheck antwortet: HTTP 200 auf /api/health"
ck_out "Web-UI antwortet: HTTP 200 auf /"
ck_out "http://10.120.1.88:4000/"
ck_out "#setup=abcdef1234567890"
ck_out "Container     : 128 (wednesday), 2 vCPU, 2048 MB RAM, 6G Disk (local)"
ck_out "Root-PW (CT)  : rootpw123"
ck_out "Update        : CTID=128 bash -c"
ck_out "raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh"
ck_has "--hostname wednesday" "$STATE/ct-128-create.log" "pct create hostname"
ck_has "--unprivileged 1" "$STATE/ct-128-create.log" "pct create unprivileged"
ck_has "--features nesting=1,keyctl=1" "$STATE/ct-128-create.log" "pct create features"
ck_has "--onboot 1" "$STATE/ct-128-create.log" "pct create onboot"
ck_has "--start 1" "$STATE/ct-128-create.log" "pct create start"
ck_has "--cores 2" "$STATE/ct-128-create.log" "pct create Default-CPU 2"
ck_has "--memory 2048" "$STATE/ct-128-create.log" "pct create Default-RAM 2048"
ck_has "--swap 1024" "$STATE/ct-128-create.log" "pct create Default-Swap 1024"
ck_has "--rootfs local:6" "$STATE/ct-128-create.log" "pct create rootfs local:6"
ck_has "--net0 name=eth0,bridge=vmbr0,ip=dhcp" "$STATE/ct-128-create.log" "pct create DHCP-Netz"
ck_has "--password rootpw123" "$STATE/ct-128-create.log" "pct create Root-Passwort"
ck_lacks "–" "$STATE/ct-128-create.log" "pct create description ASCII-only"
ck_has "128 --onboot 1" "$STATE/set.log" "onboot explizit gesetzt"
ck_has "/root/wednesday-inner.sh" "$STATE/pct-push.log" "Inner-Skript gepusht"
ck_has "APP_DIR=/opt/wednesday" "$STATE/inner-exec.log" "Inner: APP_DIR"
ck_has "APP_PORT=4000" "$STATE/inner-exec.log" "Inner: APP_PORT"
ck_has "REF=v1.0.1" "$STATE/inner-exec.log" "Inner: REF=v1.0.1"
ck_has "UPDATE=0" "$STATE/inner-exec.log" "Inner: UPDATE=0"
ck_has "SETUP_CODE=abcdef1234567890" "$STATE/inner-exec.log" "Inner: SETUP_CODE"

# ═════════════════════════════════════════════════════════════════════════
begin "3) Storage-Auswahl: Thin-Pool frei, bytes-Format, inaktiv, Reserve-Regel, alles voll"
reset_state
run_case "thin frei" 0 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive
ck_out "Storage automatisch gewählt: local-lvm (Thin-Pool, 138.5 GB frei)"
ck_has "--rootfs local-lvm:6" "$STATE/ct-128-create.log" "rootfs auf local-lvm"

reset_state
run_case "bytes-Format" 0 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=bytes bash "$UNDER_TEST" --non-interactive
ck_out "Storage automatisch gewählt: local (23.3 GB frei)"
ck_has "--rootfs local:6" "$STATE/ct-128-create.log" "rootfs local (bytes-Format erkannt)"

reset_state
run_case "inaktive Storage überspringen" 0 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=inactive bash "$UNDER_TEST" --non-interactive
ck_out "Storage automatisch gewählt: local-lvm (Thin-Pool, 138.5 GB frei)"
ck_lacks "empty" "$STATE/ct-128-create.log" "kein pct create auf inaktive Storage"

reset_state
run_case "Thin-Reserve unterschritten" 0 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=tiny bash "$UNDER_TEST" --non-interactive
ck_out "Storage automatisch gewählt: local (24.8 GB frei)"
ck_has "--rootfs local:6" "$STATE/ct-128-create.log" "trotz Thin-Pool -> dir-Storage"

reset_state
run_case "alles voll -> Abbruch" 1 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=full bash "$UNDER_TEST" --non-interactive
ck_out "Kein Storage hat genug freien Platz"
ck_no_file "$STATE/ct-128-create.log" "kein pct create bei vollem Storage"

reset_state
run_case "Storage explizit" 0 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=explicit bash "$UNDER_TEST" --non-interactive --storage local
ck_out "Storage 'local' explizit vorgegeben"
ck_has "--rootfs local:6" "$STATE/ct-128-create.log" "rootfs auf explizitem Storage"

reset_state
run_case "Storage unbekannt" 1 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=explicit bash "$UNDER_TEST" --non-interactive --storage gibtsnicht
ck_out "existiert nicht oder unterstützt kein rootdir"

reset_state
run_case "Storage inaktiv" 1 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=explicit bash "$UNDER_TEST" --non-interactive --storage empty
ck_out "ist nicht aktiv"

# ═════════════════════════════════════════════════════════════════════════
begin "4) Template: Architektur-Filter, Debian-12-Fallback, eigener Template-Storage"
reset_state
run_case "arm64-Template" 0 env CTID=128 CT_PASSWORD=pw MOCK_ARCH=arm64 MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive
ck_has "debian-13-standard_13.6-1_arm64.tar.zst" "$STATE/pveam-local" "arm64-Template geladen"
ck_has "local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst" "$STATE/ct-128-create.log" "arm64-Template als Vol-ID"

reset_state
run_case "nur Debian 12 verfügbar" 0 env CTID=128 CT_PASSWORD=pw MOCK_ONLY_DEBIAN12=1 MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive
ck_out "Template: local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst"

reset_state
run_case "kein passendes Template" 1 env CTID=128 CT_PASSWORD=pw MOCK_NO_TEMPLATES=1 bash "$UNDER_TEST" --non-interactive
ck_out "Kein Template debian-13/debian-12 (amd64)"

reset_state
run_case "Template-Storage != Rootfs-Storage" 0 env CTID=128 CT_PASSWORD=pw TEMPLATE_STORAGE=templates MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive
ck_has "debian-13-standard_13.6-1_amd64.tar.zst" "$STATE/pveam-templates" "Template nach templates geladen"
ck_has "templates:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst" "$STATE/ct-128-create.log" "Vol-ID aus pveam list templates"
ck_has "--rootfs local-lvm:6" "$STATE/ct-128-create.log" "Rootfs bleibt auf lvmthin"

# ═════════════════════════════════════════════════════════════════════════
begin "5) CTID: VM-Kollision, Auto-NextID, fremder Container"
reset_state
run_case "ID kollidiert mit VM" 1 env CT_PASSWORD=pw MOCK_VM_CONFLICT=128 bash "$UNDER_TEST" --non-interactive --id 128
ck_out "ID 128 ist bereits belegt (CT oder VM)"
ck_no_file "$STATE/ct-128-create.log" "kein pct create bei VM-Kollision"

reset_state
mkdir -p "$STATE"; echo "anderer" > "$STATE/ct-existing-128"
run_case "Auto-NextID überspringt belegte ID" 0 env CT_PASSWORD=pw MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive
ck_out "Erstelle Container 129"
ck_file "$STATE/ct-129-create.log" "Container 129 angelegt"
ck_no_file "$STATE/ct-128-create.log" "kein pct create auf belegte 128"

reset_state
echo "anderer" > "$STATE/ct-existing-128"
run_case "explizite belegte ID (fremder CT)" 1 env CT_PASSWORD=pw bash "$UNDER_TEST" --non-interactive --id 128
ck_out "existiert bereits (Hostname: 'anderer') – andere --id wählen"

# ═════════════════════════════════════════════════════════════════════════
begin "6) Idempotenz: bestehender Wednesday-CT -> Update, --force, gestoppter CT"
reset_state
echo "wednesday" > "$STATE/ct-existing-128"
printf 'PORT=4000\nSETUP_CODE=keepcode12345678\n' > "$STATE/env-128"
run_case "bestehender CT -> Update" 0 env CT_PASSWORD=pw bash "$UNDER_TEST" --non-interactive --id 128
ck_out "existiert bereits (128) – Update-Modus"
ck_out "erfolgreich aktualisiert"
ck_has "UPDATE=1" "$STATE/inner-exec.log" "Inner: UPDATE=1"
ck_out "Setup-Link    : http://10.120.1.88:4000/#setup=keepcode12345678"
ck_no_file "$STATE/ct-128-create.log" "kein neues pct create"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"
run_case "--force ohne --yes non-interactive" 1 env CT_PASSWORD=pw bash "$UNDER_TEST" --non-interactive --force --id 128
ck_out "--force im non-interactive Modus benötigt --yes"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"
run_case "--force stoppt nicht -> Abbruch vor destroy" 1 env CT_PASSWORD=pw MOCK_STOP_FAIL=1 STOP_TRIES=2 STOP_SLEEP=0 bash "$UNDER_TEST" --non-interactive --force --yes --id 128
ck_out "stoppt nicht"
ck_no_file "$STATE/destroy.log" "kein destroy, wenn CT noch läuft"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"
run_case "--force --yes legt neu an" 0 env CT_PASSWORD=pw bash "$UNDER_TEST" --non-interactive --force --yes --id 128
ck_has "destroy 128 --purge" "$STATE/destroy.log" "bestehender CT zerstört"
ck_file "$STATE/ct-128-create.log" "CT neu angelegt"
ck_has "UPDATE=0" "$STATE/inner-exec.log" "Neuinstallation statt Update"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"; touch "$STATE/ct-128-stopped"
run_case "Update startet gestoppten CT" 0 env CT_PASSWORD=pw bash "$UNDER_TEST" --update --id 128
ck_has "start 128" "$STATE/start.log" "gestoppter CT gestartet"
ck_out "erfolgreich aktualisiert"

reset_state
run_case "Update ohne Container" 1 bash "$UNDER_TEST" --update --non-interactive
ck_out "Kein Container für 'wednesday' gefunden"

reset_state
echo "wednesday" > "$STATE/ct-existing-130"
run_case "Update findet CT per Hostname" 0 bash "$UNDER_TEST" --update --non-interactive
ck_out "Container 130 (wednesday) automatisch gefunden"
ck_has "UPDATE=1" "$STATE/inner-exec.log" "Update lief auf CT 130"

# ═════════════════════════════════════════════════════════════════════════
begin "7) One-Liner-Aufrufformen"
code=$(cat "$UNDER_TEST")
reset_state
run_case "one-liner mit --" 0 env CT_PASSWORD=pw bash -c "$code" -- --non-interactive --id 128
ck_out "erfolgreich installiert"
reset_state
run_case "one-liner ohne Trenner (\$0=--non-interactive)" 0 env CT_PASSWORD=pw bash -c "$code" --non-interactive --id 128
ck_out "erfolgreich installiert"
reset_state
run_case "one-liner mit überzähligem Anführungszeichen" 0 env CT_PASSWORD=pw bash -c "$code" -- --non-interactive --id 128 '"'
ck_out "erfolgreich installiert"
reset_state
run_case "one-liner update (\$0=--update, kein CT)" 1 bash -c "$code" --update --id 128
ck_out "Container 128 existiert nicht"
reset_state
echo "wednesday" > "$STATE/ct-existing-128"
run_case "one-liner update (\$0=--update, CT da)" 0 bash -c "$code" --update --id 128
ck_out "erfolgreich aktualisiert"

# ═════════════════════════════════════════════════════════════════════════
begin "8) Version: API, API-Ausfall (git ls-remote), Fallback, Pin"
reset_state
run_case "Version von Release-API" 0 env CTID=128 CT_PASSWORD=pw MOCK_LATEST_TAG=v1.0.2 bash "$UNDER_TEST" --non-interactive
ck_has "REF=v1.0.2" "$STATE/inner-exec.log" "REF=v1.0.2 von API"

reset_state
run_case "API kaputt -> git ls-remote (sort -V)" 0 env CTID=128 CT_PASSWORD=pw MOCK_API_FAIL=1 bash "$UNDER_TEST" --non-interactive
ck_out "Upstream-Version: v1.0.10"
ck_has "REF=v1.0.10" "$STATE/inner-exec.log" "REF=v1.0.10 via ls-remote"

reset_state
run_case "API + ls-remote kaputt -> Fallback" 0 env CTID=128 CT_PASSWORD=pw MOCK_API_FAIL=1 MOCK_LSREMOTE_FAIL=1 bash "$UNDER_TEST" --non-interactive
ck_out "Fallback v1.0.1"
ck_has "REF=v1.0.1" "$STATE/inner-exec.log" "REF=v1.0.1 Fallback"

reset_state
run_case "Version gepinnt (API egal)" 0 env CTID=128 CT_PASSWORD=pw MOCK_API_FAIL=1 bash "$UNDER_TEST" --non-interactive --version v1.0.0
ck_out "Upstream-Ref vorgegeben: v1.0.0"
ck_has "REF=v1.0.0" "$STATE/inner-exec.log" "REF=v1.0.0 gepinnt"

# ═════════════════════════════════════════════════════════════════════════
begin "9) Status"
reset_state
echo "wednesday" > "$STATE/ct-existing-128"
printf 'PORT=4000\nSETUP_CODE=code1234567890ab\n' > "$STATE/env-128"
run_case "status running" 0 bash "$UNDER_TEST" --status --id 128
ck_out "Zustand   : running"
ck_out "Service   : active (wednesday)"
ck_out "IP        : 10.120.1.88"
ck_out "Version   : v1.0.1"
ck_out "Health    : 200 -> http://10.120.1.88:4000/api/health"
ck_out "Web-UI    : 200 -> http://10.120.1.88:4000/"
ck_out "Setup-URL : http://10.120.1.88:4000/#setup=code1234567890ab"
ck_out "Daten     : /opt/wednesday/data"
ck_has "describe --tags --always" "$STATE/pct-exec.log" "git describe für Version"
ck_has "safe.directory='/opt/wednesday'" "$STATE/pct-exec.log" "git describe mit safe.directory (kein dubious ownership)"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"; touch "$STATE/ct-128-stopped"
run_case "status stopped" 1 bash "$UNDER_TEST" --status --id 128
ck_out "Zustand   : stopped"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"
run_case "status Service inaktiv" 1 env MOCK_SVC_INACTIVE=1 bash "$UNDER_TEST" --status --id 128
ck_out "Service   : inactive (wednesday)"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"
run_case "status Health 503" 1 env MOCK_HEALTH_CODE=503 bash "$UNDER_TEST" --status --id 128
ck_out "Health    : 503"

reset_state
echo "wednesday" > "$STATE/ct-existing-130"
run_case "status findet CT per Hostname" 0 bash "$UNDER_TEST" --status --non-interactive
ck_out "Container : 130 (wednesday)"

reset_state
run_case "status ohne Container" 1 bash "$UNDER_TEST" --status --non-interactive
ck_out "Kein Container für 'wednesday' gefunden"

# ═════════════════════════════════════════════════════════════════════════
begin "10) Uninstall"
reset_state
echo "wednesday" > "$STATE/ct-existing-128"
run_case "uninstall non-interactive ohne --yes" 1 bash "$UNDER_TEST" --uninstall --id 128 --non-interactive
ck_out "benötigt --yes"
ck_no_file "$STATE/destroy.log" "kein destroy ohne --yes"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"
run_case "uninstall mit --yes" 0 bash "$UNDER_TEST" --uninstall --id 128 --yes
ck_has "destroy 128 --purge" "$STATE/destroy.log" "destroy --purge aufgerufen"
ck_has "stop 128" "$STATE/stop.log" "laufender CT vorher gestoppt"

reset_state
echo "wednesday" > "$STATE/ct-existing-131"
run_case "uninstall findet CT per Hostname" 0 bash "$UNDER_TEST" --uninstall --yes --non-interactive
ck_has "destroy 131 --purge" "$STATE/destroy.log" "destroy per Hostname gefunden"

# ═════════════════════════════════════════════════════════════════════════
begin "11) Argumente & Validierung"
reset_state
run_case "statische IP + Gateway" 0 env CTID=128 CT_PASSWORD=pw bash "$UNDER_TEST" --non-interactive --ip 10.120.1.50/24 --gateway 10.120.1.1
ck_has "--net0 name=eth0,bridge=vmbr0,ip=10.120.1.50/24,gw=10.120.1.1" "$STATE/ct-128-create.log" "net0 mit statischer IP"
run_case "ungültige IP" 1 bash "$UNDER_TEST" --non-interactive --ip 10.0.0.300/24
ck_out "Ungültige IP"
run_case "ungültiges Präfix" 1 bash "$UNDER_TEST" --non-interactive --ip 10.0.0.2/33
ck_out "Ungültiges Präfix"
run_case "ungültiges Gateway" 1 bash "$UNDER_TEST" --non-interactive --ip 10.0.0.2/24 --gateway 10.0.0
ck_out "Ungültige Gateway"
run_case "CPU 0" 1 bash "$UNDER_TEST" --non-interactive --cpu 0
ck_out "CPU-Kerne müssen"
run_case "RAM zu klein" 1 bash "$UNDER_TEST" --non-interactive --ram 100
ck_out "RAM muss"
run_case "Disk zu klein" 1 bash "$UNDER_TEST" --non-interactive --disk 1
ck_out "Disk muss"
run_case "Port 80" 1 bash "$UNDER_TEST" --non-interactive --port 80
ck_out "Port muss"
run_case "Port nicht numerisch" 1 bash "$UNDER_TEST" --non-interactive --port abc
ck_out "Ungültiger Port"
run_case "ungültiger Setup-Code" 1 bash "$UNDER_TEST" --non-interactive --setup-code ab
ck_out "Ungültiger Setup-Code"
run_case "ungültige Version" 1 bash "$UNDER_TEST" --non-interactive --version 'a b'
ck_out "Ungültige Version/Ref"
run_case "ungültige Public-URL" 1 bash "$UNDER_TEST" --non-interactive --public-url ftp://x
ck_out "Ungültige Public-URL"
run_case "ungültige Bridge" 1 bash "$UNDER_TEST" --non-interactive --bridge 'vm br0'
ck_out "Ungültige Bridge"

reset_state
run_case "custom Ressourcen + Port + Public-URL + Setup-Code" 0 env CTID=128 CT_PASSWORD=pw MOCK_PVESM=thin bash "$UNDER_TEST" --non-interactive --cpu 4 --ram 4096 --swap 2048 --disk 10 --port 4100 --public-url https://wednesday.example.com/ --setup-code meineop12345678
ck_has "--cores 4" "$STATE/ct-128-create.log" "CPU 4"
ck_has "--memory 4096" "$STATE/ct-128-create.log" "RAM 4096"
ck_has "--swap 2048" "$STATE/ct-128-create.log" "Swap 2048"
ck_has "--rootfs local-lvm:10" "$STATE/ct-128-create.log" "Disk 10"
ck_has "APP_PORT=4100" "$STATE/inner-exec.log" "Inner: APP_PORT=4100"
ck_has "PUBLIC_URL=https://wednesday.example.com" "$STATE/inner-exec.log" "Inner: PUBLIC_URL ohne Slash"
ck_has "SETUP_CODE=meineop12345678" "$STATE/inner-exec.log" "Inner: eigener Setup-Code"
ck_out "http://10.120.1.88:4100/#setup=meineop12345678"

reset_state
run_case "Root-Passwort wird generiert" 0 env CTID=128 MOCK_SECRET=deadbeefcafebabe bash "$UNDER_TEST" --non-interactive
ck_has "--password deadbeefcafebabe" "$STATE/ct-128-create.log" "generiertes Root-PW übergeben"
ck_out "Root-PW (CT)  : deadbeefcafebabe"

reset_state
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5 test@host\n' > "$TMP/testkey.pub"
run_case "SSH-Key Datei" 0 env CTID=128 CT_PASSWORD=pw bash "$UNDER_TEST" --non-interactive --sshkey "$TMP/testkey.pub"
ck_has "--ssh-public-keys $TMP/testkey.pub" "$STATE/ct-128-create.log" "SSH-Key an pct create"
reset_state
run_case "SSH-Key fehlt" 1 bash "$UNDER_TEST" --non-interactive --sshkey "$TMP/nope.pub"
ck_out "SSH-Key-Datei nicht gefunden"

# ═════════════════════════════════════════════════════════════════════════
begin "12) Fehlerketten & Verifikationsfehler"
reset_state
run_case "Inner-Skript schlägt fehl" 1 env CTID=128 CT_PASSWORD=pw MOCK_INNER_FAIL=1 bash "$UNDER_TEST" --non-interactive
ck_out "==================== FEHLER ===================="
ck_out "Phase     : App-Installation"
ck_out "CTID      : 128"
ck_out "In-Container-Setup fehlgeschlagen"
ck_out "mock inner failure"
ck_out "mock setup log tail"

reset_state
run_case "Healthcheck 503" 1 env CTID=128 CT_PASSWORD=pw MOCK_HEALTH_CODE=503 HEALTH_TRIES=1 HEALTH_SLEEP=0 ROOT_TRIES=1 SERVICE_TRIES=1 SERVICE_SLEEP=0 bash "$UNDER_TEST" --non-interactive
ck_out "Healthcheck antwortet nicht korrekt (HTTP 503 auf /api/health)"
ck_out "Verifikation fehlgeschlagen"
ck_out "==================== FEHLER ===================="
ck_out "Phase     : Verifikation"
ck_out "mock diag: systemctl status wednesday"

reset_state
run_case "Service inaktiv" 1 env CTID=128 CT_PASSWORD=pw MOCK_SVC_INACTIVE=1 HEALTH_TRIES=1 HEALTH_SLEEP=0 ROOT_TRIES=1 SERVICE_TRIES=1 SERVICE_SLEEP=0 bash "$UNDER_TEST" --non-interactive
ck_out "systemd-Unit wednesday ist NICHT aktiv"
ck_out "Verifikation fehlgeschlagen"

reset_state
run_case "Web-UI 500" 1 env CTID=128 CT_PASSWORD=pw MOCK_ROOT_CODE=500 HEALTH_TRIES=1 HEALTH_SLEEP=0 ROOT_TRIES=1 SERVICE_TRIES=1 SERVICE_SLEEP=0 bash "$UNDER_TEST" --non-interactive
ck_out "Web-UI antwortet nicht korrekt (HTTP 500 auf /)"

reset_state
run_case "Inner-Skript nicht ladbar (download mode)" 1 env WEDNESDAY_FORCE_DOWNLOAD=1 MOCK_WGET_FAIL=1 MOCK_CURL_FAIL=1 CTID=128 CT_PASSWORD=pw MOCK_PVESM=thin bash "$UNDER_TEST_REMOTE" --non-interactive
ck_out "Konnte install/wednesday-inner.sh nicht von GitHub/CDN laden"

reset_state
printf '# stale\nWEDNESDAY-INNER-VERSION 0\n' > "$TMP/stale-inner.sh"
run_case "Veraltetes CDN-Inner wird per SHA256 abgelehnt" 1 env WEDNESDAY_FORCE_DOWNLOAD=1 MOCK_INNER_SRC="$TMP/stale-inner.sh" CTID=128 CT_PASSWORD=pw MOCK_PVESM=thin bash "$UNDER_TEST_REMOTE" --non-interactive
ck_out "oder SHA256 passt nicht"
ck_no_file "$STATE/inner-exec.log" "kein Inner-Lauf mit stale Skript"

reset_state
run_case "Remote-Download des Inner-Skripts (wget)" 0 env WEDNESDAY_FORCE_DOWNLOAD=1 CTID=128 CT_PASSWORD=pw MOCK_PVESM=thin bash "$UNDER_TEST_REMOTE" --non-interactive
ck_no_out "Nutze lokale Projektdateien"
ck_has "wget https://cdn.jsdelivr.net/gh/HatchetMan111/WednesdayServer@main/install/wednesday-inner.sh" "$STATE/wget.log" "Inner von jsDelivr geladen (bevorzugt)"
ck_has "UPDATE=0" "$STATE/inner-exec.log" "Install mit geladenem Inner"

reset_state
echo "wednesday" > "$STATE/ct-existing-128"
printf 'PORT=4000\nSETUP_CODE=code1234567890ab\n' > "$STATE/env-128"
run_case "Debug-Trace" 0 bash "$UNDER_TEST" --status --id 128 --debug
if printf '%s' "$OUT" | grep -Fq '+ '; then pass "bash -x Trace sichtbar"; else fail "bash -x Trace fehlt"; fi

# ═════════════════════════════════════════════════════════════════════════
begin "13) Interaktive Installation"
reset_state
OUT=$(printf '128\n1\n1024\n512\n5\ny\n\n4001\nrootpw\n' | timeout 60 bash "$UNDER_TEST" 2>&1); RC=$?
ck_exit 0 "$RC"
ck_has "--cores 1" "$STATE/ct-128-create.log" "interaktiv CPU 1"
ck_has "--memory 1024" "$STATE/ct-128-create.log" "interaktiv RAM 1024"
ck_has "--swap 512" "$STATE/ct-128-create.log" "interaktiv Swap 512"
ck_has "--rootfs local:5" "$STATE/ct-128-create.log" "interaktiv Disk 5"
ck_has "--password rootpw" "$STATE/ct-128-create.log" "interaktiv Root-PW"
ck_has "APP_PORT=4001" "$STATE/inner-exec.log" "interaktiv Port 4001"

# ═════════════════════════════════════════════════════════════════════════
echo
echo "═══ Host-Harness: ${PASSED} bestanden, ${FAILED} fehlgeschlagen ═══"
[ "$FAILED" -eq 0 ]
