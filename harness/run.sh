#!/usr/bin/env bash
# =============================================================================
#  🎨 OpenPencil-Proxmox – Mock-Harness
#  Testet install/openpencil.sh gegen eine gemockte Proxmox- und
#  Container-Umgebung (unshare -r, Fake-Binaries für Host + CT).
#  Prüft zusätzlich, dass die eingebetteten Vorlagen mit deploy/ übereinstimmen.
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/openpencil.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }

MK=$(mktemp -d /tmp/openpencil-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi
}
trap cleanup EXIT

HS="$MK/state"
HOSTBIN="$MK/bin-host"
MOCKS="$MK/mocks-inner"
CASES="$MK/cases"
CT_IP="10.120.5.42"
VERBOSE="${HARNESS_VERBOSE:-0}"
mkdir -p "$HS/templates" "$HOSTBIN" "$MOCKS" "$CASES" "$MK/etc" "$MK/opt" \
         "$MK/var/log" "$MK/root" "$MK/tmp" "$MK/usr/bin" "$MK/usr/local/bin" \
         "$MK/etc/systemd/system"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""; CASE_N=0
pass() { PASSED=$((PASSED + 1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t()    { CASE_N=$((CASE_N + 1)); CUR_NAME="$1"; CUR_DIR="$CASES/case.$(printf %02d "$CASE_N")"; mkdir -p "$CUR_DIR"; }

assert_exit() {
  local want="$1" got="$2"
  if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
  else fail "exit=$got, erwartet $want"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_nonzero() {
  local got="$1"
  if [[ "$got" != "0" ]]; then pass "exit=$got (≠0, erwartet)"
  else fail "exit=0, Fehler erwartet"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
  else fail "Ausgabe enthält NICHT: $1"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_no_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
  else pass "Ausgabe enthält nicht: $1"; fi
}
assert_out_re() {
  if /bin/grep -qE -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe matcht: $1"
  else fail "Ausgabe matcht NICHT: $1"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_file() {
  if [[ -f "$1" ]]; then pass "Datei: ${1#"$MK"}"
  else fail "Datei fehlt: ${1#"$MK"}"; fi
}
assert_no_file() {
  if [[ ! -e "$1" ]]; then pass "Datei fehlt (korrekt): ${1#"$MK"}"
  else fail "Datei existiert (sollte nicht): ${1#"$MK"}"; fi
}
assert_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
  else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_no_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
  else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_same_file() {
  if [[ -f "$1" && -f "$2" ]] && cmp -s "$1" "$2"; then pass "$(basename "$1") identisch mit $(basename "$2")"
  else fail "$(basename "$1") weicht von $(basename "$2") ab"; fi
}
assert_calls() {
  local want="$1" needle="$2" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
  else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
  local needle="$1" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -eq 0 ]]; then pass "Calls 0: $needle"
  else fail "Calls >0 (unerwartet): $needle (ist $got)"; fi
}
dump_case() {
  echo "---- out.log ($CUR_NAME) ----"; tail -n 100 "$CUR_DIR/out.log" 2>/dev/null
  echo "---- calls.log ----"; tail -n 60 "$HS/calls.log" 2>/dev/null
}

# ── Host-Mocks ──────────────────────────────────────────────────────────────
cat > "$HOSTBIN/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$HOSTBIN/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
  printf '"%s"\n' "$(cat "$HS/nextid" 2>/dev/null || echo 150)"
  exit 0
fi
exit 0
EOF

cat > "$HOSTBIN/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
case "${1:-}" in
  list) printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'; cat "$HS/qm_list" 2>/dev/null; exit 0 ;;
  status) if /bin/grep -qE "^[[:space:]]*${2:-}[[:space:]]" "$HS/qm_list" 2>/dev/null; then exit 0; else exit 2; fi ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
cat "$HS/pvesm_rows"
EOF

cat > "$HOSTBIN/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
case "${1:-}" in
  update) exit 0 ;;
  available) cat "$HS/pveam_available"; exit 0 ;;
  list)
    for f in "$HS/templates"/*; do
      [[ -e "$f" ]] || continue
      printf 'local:vztmpl/%s  123.93MB\n' "$(basename "$f")"
    done
    exit 0 ;;
  download)
    [[ -f "$HS/download_fail" ]] && exit 1
    touch "$HS/templates/$(basename "${*: -1}")"
    exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-dpkg" <<'EOF'
#!/usr/bin/env bash
set -u
if [[ "${1:-}" == "--print-architecture" ]]; then
  cat "$HARNESS_STATE/arch" 2>/dev/null || echo amd64
fi
exit 0
EOF

cat > "$HOSTBIN/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
shift || true; shift || true

case "$cmd" in
  list)
    printf 'VMID       Status     Lock Name\n'
    cat "$HS/ct_list" 2>/dev/null
    exit 0 ;;
  status)
    f="$HS/ct_${id}.status"
    [[ -f "$f" ]] || exit 2
    echo "status: $(cat "$f")"; exit 0 ;;
  config)
    [[ -f "$HS/ct_${id}.status" ]] || exit 2
    echo "hostname: $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)"
    echo "cores: $(cat "$HS/ct_${id}.cores" 2>/dev/null || echo 2)"
    echo "memory: $(cat "$HS/ct_${id}.memory" 2>/dev/null || echo 4096)"
    echo "swap: $(cat "$HS/ct_${id}.swap" 2>/dev/null || echo 2048)"
    echo "onboot: $(cat "$HS/ct_${id}.onboot" 2>/dev/null || echo 0)"
    echo "unprivileged: $(cat "$HS/ct_${id}.unpriv" 2>/dev/null || echo 1)"
    echo "features: $(cat "$HS/ct_${id}.features" 2>/dev/null || echo nesting=1,keyctl=1)"
    echo "rootfs: $(cat "$HS/ct_${id}.rootfs" 2>/dev/null || echo local-lvm:vm-$id-disk-0,size=16G)"
    echo "description: $(cat "$HS/ct_${id}.description" 2>/dev/null || echo openpencil)"
    exit 0 ;;
  set)
    prev=""
    for a in "$@"; do
      case "$a" in
        --onboot) prev="onboot" ;;
        --memory) prev="memory" ;;
        --cores) prev="cores" ;;
        *)
          case "$prev" in
            onboot) echo "$a" > "$HS/ct_${id}.onboot" ;;
            memory) echo "$a" > "$HS/ct_${id}.memory" ;;
            cores) echo "$a" > "$HS/ct_${id}.cores" ;;
          esac
          prev=""
          ;;
      esac
    done
    exit 0 ;;
  create)
    if [[ -f "$HS/create_fail" ]]; then echo "mock: pct create fehlgeschlagen" >&2; exit 255; fi
    tmpl="$1"; shift
    tmpl_base="${tmpl##*/}"
    if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
      echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
    fi
    hostname="ct-$id"; rootfs="local-lvm:vm-$id-disk-0,size=16G"; cores=2; memory=4096
    swap=2048; net0=""; unpriv=1; features=""; desc=""; startflag=0
    prev=""
    for a in "$@"; do
      case "$prev" in
        --hostname) hostname="$a" ;;
        --cores) cores="$a" ;;
        --memory) memory="$a" ;;
        --swap) swap="$a" ;;
        --rootfs) st="${a%%:*}"; sz="${a##*:}"; rootfs="${st}:vm-${id}-disk-0,size=${sz}G" ;;
        --net0) net0="$a" ;;
        --unprivileged) unpriv="$a" ;;
        --features) features="$a" ;;
        --description) desc="$a" ;;
        --start) startflag="$a" ;;
      esac
      prev="$a"
    done
    { echo "TEMPLATE=$tmpl"; printf 'ARGS=%s\n' "$*"; } > "$HS/ct_${id}.create"
    echo "$hostname" > "$HS/ct_${id}.hostname"
    echo "$cores" > "$HS/ct_${id}.cores"
    echo "$memory" > "$HS/ct_${id}.memory"
    echo "$swap" > "$HS/ct_${id}.swap"
    echo "$rootfs" > "$HS/ct_${id}.rootfs"
    echo "$net0" > "$HS/ct_${id}.net0"
    echo "$unpriv" > "$HS/ct_${id}.unpriv"
    echo "$features" > "$HS/ct_${id}.features"
    echo "$desc" > "$HS/ct_${id}.description"
    echo "0" > "$HS/ct_${id}.onboot"
    if [[ "$startflag" == "1" ]]; then
      echo "running" > "$HS/ct_${id}.status"
      echo "$id running $hostname" >> "$HS/ct_list"
    else
      echo "stopped" > "$HS/ct_${id}.status"
      echo "$id stopped $hostname" >> "$HS/ct_list"
    fi
    if [[ "$net0" =~ ip=([0-9.]+)/([0-9]+) ]]; then
      echo "${BASH_REMATCH[1]}" > "$HS/ct_ip"
    fi
    c=$(cat "$HS/create_count" 2>/dev/null || echo 0); echo $((c + 1)) > "$HS/create_count"
    exit 0 ;;
  start)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    echo "running" > "$HS/ct_${id}.status"
    /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  stop)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    echo "stopped" > "$HS/ct_${id}.status"
    /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  destroy)
    /bin/sed -i "/^$id /d" "$HS/ct_list"
    rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}".hostname \
          "$HS/ct_${id}".onboot "$HS/ct_${id}".cores "$HS/ct_${id}".memory \
          "$HS/ct_${id}".swap "$HS/ct_${id}".rootfs "$HS/ct_${id}".net0 \
          "$HS/ct_${id}".unpriv "$HS/ct_${id}".features "$HS/ct_${id}".description
    exit 0 ;;
  exec)
    [[ "${1:-}" == "--" ]] && shift
    if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
      echo "mock: CT $id läuft nicht" >&2
      echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
      exit 255
    fi
    if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
    rewrite_path() {
      local a="$1"
      case "$a" in "$MK"/*|"$MK") printf '%s' "$a"; return ;; esac
      a="${a//\/tmp\//$MK/tmp/}"
      a="${a//\/opt\/openpencil/$MK/opt/openpencil}"
      a="${a//\/etc\//$MK/etc/}"
      a="${a//\/var\/log\//$MK/var/log/}"
      a="${a//\/root\//$MK/root/}"
      a="${a//\/usr\/local\//$MK/usr/local/}"
      a="${a//\/usr\/bin\//$MK/usr/bin/}"
      printf '%s' "$a"
    }
    newargs=()
    for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
    exec env -i PATH="$MK/mocks-inner:$MK/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" MKROOT="$MK" HOME=/root TERM=dumb LANG=C.UTF-8 "${newargs[@]}"
    ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
orig="$*"
url=""; outfile=""; writefmt=""; data=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output) outfile="${2:-}"; shift 2 ;;
    -w|--write-out) writefmt="${2:-}"; shift 2 ;;
    --max-time|-m|--connect-timeout|--retry|--retry-delay|-H|--header|-X|--request)
      shift 2 ;;
    --data-binary|--data|--data-raw|-d) data="${2:-}"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "curl $orig" >> "$HS/calls.log" 2>/dev/null || true
emit_body() {
  if [[ -n "$outfile" ]]; then
    [[ "$outfile" != "/dev/null" ]] && printf '%s' "$1" > "$outfile"
  else
    printf '%s' "$1"
  fi
}
emit_code() { if [[ "$writefmt" == *http_code* ]]; then printf '%s' "$1"; fi; }

case "$url" in
  https://api.github.com/repos/open-pencil/open-pencil/releases/latest)
    if [[ -f "$HS/release_fail" ]]; then emit_code 000; exit 22; fi
    tag=$(cat "$HS/latest_tag" 2>/dev/null || echo 0.19.0)
    emit_body "{\"tag_name\":\"v${tag}\"}"
    emit_code 200
    exit 0 ;;
esac
if [[ "$url" =~ ^https://10\.120\.[0-9]+\.[0-9]+/ready$ ]]; then
  if [[ -f "$HS/ready_fail" || ! -f "$HS/stack_running" ]]; then emit_code 000; exit 7; fi
  emit_body '{"status":"ready"}'; emit_code 200; exit 0
fi
if [[ "$url" =~ ^https://10\.120\.[0-9]+\.[0-9]+/$ ]]; then
  if [[ -f "$HS/root_fail" || ! -f "$HS/stack_running" ]]; then emit_code 000; exit 7; fi
  emit_body '<!doctype html><html><head><title>OpenPencil</title></head><body>Welcome to OpenPencil</body></html>'
  emit_code 200; exit 0
fi
if [[ "$url" =~ ^https://10\.120\.[0-9]+\.[0-9]+/manifest\.webmanifest$ ]]; then
  if [[ -f "$HS/manifest_fail" || ! -f "$HS/stack_running" ]]; then emit_code 000; exit 7; fi
  emit_body '{"name":"OpenPencil","short_name":"OpenPencil","display":"standalone"}'
  emit_code 200; exit 0
fi
if [[ "$url" =~ ^https://10\.120\.[0-9]+\.[0-9]+:8333/$ ]]; then
  if [[ -f "$HS/s3_fail" || ! -f "$HS/stack_running" ]]; then emit_code 000; exit 7; fi
  emit_code 403; exit 0
fi
echo "curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF

# ── Inner-Container-Mocks ───────────────────────────────────────────────────
cat > "$MOCKS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MOCKS/apt-get" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "apt-get $*" >> "$HS/calls.log"
while [[ "${1:-}" == "-o" || "${1:-}" == "-q" ]]; do
  if [[ "$1" == "-o" ]]; then shift 2; else shift; fi
done
if [[ "${1:-}" == "update" ]]; then
  [[ -f "$HS/apt_fail" ]] && exit 100
  exit 0
fi
if [[ "${1:-}" == "install" ]]; then
  for a in "$@"; do
    case "$a" in
      docker-ce|docker-ce-cli|containerd.io|docker-buildx-plugin|docker-compose-plugin)
        echo "$a" >> "$HS/installed_pkgs"
        ln -sf "$MK/mock-docker" "$MK/mocks-inner/docker"
        ln -sf "$MK/mock-docker" "$MK/usr/bin/docker"
        ;;
    esac
  done
  exit 0
fi
exit 0
EOF
cat > "$MOCKS/dpkg" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "--print-architecture" ]]; then
  echo amd64
  exit 0
fi
if [[ "${1:-}" == "-s" ]]; then
  /bin/grep -qx -- "${2:-}" "$HS/installed_pkgs" 2>/dev/null && exit 0
  exit 1
fi
exit 0
EOF
cat > "$MOCKS/curl" <<'EOF'
#!/usr/bin/env bash
set -u
outfile=""; url=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output) outfile="${2:-}"; shift 2 ;;
    --retry|--retry-delay|--max-time|-m|-H|--header) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  https://download.docker.com/linux/debian/gpg)
    body="-----BEGIN PGP PUBLIC KEY BLOCK-----
MOCK
-----END PGP PUBLIC KEY BLOCK-----"
    if [[ -n "$outfile" ]]; then printf '%s\n' "$body" > "$outfile"; else printf '%s\n' "$body"; fi
    exit 0 ;;
esac
echo "inner-curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF
cat > "$MOCKS/timedatectl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MOCKS/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "-- mock journalctl --"
exit 0
EOF
cat > "$MOCKS/ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
ipaddr=$(cat "$HS/ct_ip" 2>/dev/null || echo 10.120.5.42)
if [[ "${1:-}" == "-4" ]]; then
  echo "2: eth0    inet ${ipaddr}/24 brd 10.120.5.255 scope global eth0"
  exit 0
fi
echo "1: lo: <LOOPBACK,UP> inet 127.0.0.1/8"
echo "2: eth0: <BROADCAST,MULTICAST,UP> inet ${ipaddr}/24"
exit 0
EOF
cat > "$MOCKS/hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-I" ]]; then cat "$HS/ct_ip" 2>/dev/null || echo 10.120.5.42; else echo openpencil; fi
exit 0
EOF
cat > "$MOCKS/systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "systemctl $*" >> "$HS/calls.log"
sub="${1:-}"; shift || true
quiet=0; svc=""
for a in "$@"; do
  case "$a" in
    --quiet|-q|--now|--no-pager|-l) [[ "$a" == "--quiet" || "$a" == "-q" ]] && quiet=1 ;;
    -*) ;;
    *) [[ -z "$svc" ]] && svc="$a" ;;
  esac
done
svc="${svc%.service}"
start_unit() {
  [[ -n "$svc" ]] || return 0
  if [[ "$svc" == "openpencil" ]]; then
    if [[ -f "$HS/systemctl_fail" ]]; then echo "mock: systemctl start openpencil fehlgeschlagen" >&2; return 1; fi
    touch "$HS/stack_running"
  fi
  touch "$HS/svc_${svc}.active"
}
stop_unit() {
  [[ -n "$svc" ]] || return 0
  rm -f "$HS/svc_${svc}.active"
  if [[ "$svc" == "openpencil" ]]; then rm -f "$HS/stack_running"; fi
}
case "$sub" in
  daemon-reload) exit 0 ;;
  enable) echo "$svc" >> "$HS/enabled_units"; exit 0 ;;
  start) start_unit; exit $? ;;
  stop) stop_unit; exit 0 ;;
  restart) stop_unit; start_unit; echo "restart $svc" >> "$HS/restarts.log"; exit $? ;;
  is-active)
    if [[ -f "$HS/svc_${svc}.active" ]]; then (( quiet )) || echo "active"; exit 0; fi
    (( quiet )) || echo "inactive"; exit 3 ;;
  is-enabled) exit 0 ;;
  status) echo "mock: ${svc:-unknown} active (mock)"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/calls.log"
sub="${1:-}"
case "$sub" in
  --version|-v) echo "Docker version 28.5.1, build mock"; exit 0 ;;
  info) exit 0 ;;
  volume|network) exit 0 ;;
  compose)
    shift
    cwd="$PWD"
    while (( $# > 0 )); do
      case "$1" in
        -f|--file|--env-file|--project-name|-p) shift 2 ;;
        --project-directory) cwd="${2:-$PWD}"; shift 2 ;;
        -*) shift ;;
        *) break ;;
      esac
    done
    csub="${1:-}"; shift || true
    case "$csub" in
      version) echo "Docker Compose version v2.40.3"; exit 0 ;;
      config)
        [[ -f "$HS/compose_config_fail" ]] && { echo "mock: compose config fehlgeschlagen" >&2; exit 15; }
        [[ -f "$cwd/docker-compose.yml" ]] || { echo "docker-compose.yml fehlt" >&2; exit 15; }
        [[ -f "$cwd/.env" ]] || { echo ".env fehlt" >&2; exit 15; }
        /bin/grep -q 'ghcr.io/open-pencil/cloud:' "$cwd/docker-compose.yml" || exit 15
        /bin/grep -q 'postgres:17-alpine' "$cwd/docker-compose.yml" || exit 15
        /bin/grep -q 'seaweedfs' "$cwd/docker-compose.yml" || exit 15
        /bin/grep -q 'caddy:2' "$cwd/docker-compose.yml" || exit 15
        [[ -f "$cwd/Caddyfile" ]] || { echo "Caddyfile fehlt" >&2; exit 15; }
        [[ -f "$cwd/tls/server.crt" ]] || { echo "tls/server.crt fehlt" >&2; exit 15; }
        exit 0 ;;
      pull)
        if [[ -f "$HS/pull_fail" ]]; then
          if [[ "$(cat "$HS/pull_fail")" == "once" ]]; then rm -f "$HS/pull_fail"; fi
          echo "mock: docker compose pull fehlgeschlagen" >&2
          exit 1
        fi
        /bin/grep -E '^[[:space:]]*image:' "$cwd/docker-compose.yml" > "$HS/images_pulled"
        echo "pulled $(cat "$HS/images_pulled" | tr '\n' ' ')"
        exit 0 ;;
      up)
        [[ -f "$HS/up_fail" ]] && { echo "mock: compose up fehlgeschlagen" >&2; exit 1; }
        touch "$HS/stack_running"
        echo "up $cwd" >> "$HS/stack_up.log"
        exit 0 ;;
      down) rm -f "$HS/stack_running"; exit 0 ;;
      ps)
        if [[ "$*" == *"--services"* ]]; then
          if [[ -f "$HS/stack_running" ]]; then printf 'openpencil\npostgres\nseaweedfs\nmailpit\nbucket\n'; fi
        else
          echo "NAME                    STATUS"
          if [[ -f "$HS/stack_running" ]]; then
            echo "openpencil-cloud-openpencil-1 running"
            echo "openpencil-cloud-postgres-1   running"
            echo "openpencil-cloud-seaweedfs-1  running"
            echo "openpencil-cloud-mailpit-1    running"
            echo "openpencil-cloud-bucket-1     exited (0)"
          fi
        fi
        exit 0 ;;
      logs) echo "mock compose logs (openpencil/postgres/seaweedfs/mailpit)"; exit 0 ;;
      exec) exit 0 ;;
      run) exit 0 ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$HOSTBIN"/mock-* "$MOCKS"/* "$MK/mock-docker"
ln -sf "$HOSTBIN/mock-curl"  "$HOSTBIN/curl"
ln -sf "$HOSTBIN/mock-pct"   "$HOSTBIN/pct"
ln -sf "$HOSTBIN/mock-qm"    "$HOSTBIN/qm"
ln -sf "$HOSTBIN/mock-pvesh" "$HOSTBIN/pvesh"
ln -sf "$HOSTBIN/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$HOSTBIN/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$HOSTBIN/mock-dpkg"  "$HOSTBIN/dpkg"
ln -sf "$HOSTBIN/mock-sleep" "$HOSTBIN/sleep"

# ── State-Reset ─────────────────────────────────────────────────────────────
reset_state() {
  rm -rf "$HS" "${MK:?}/opt" "${MK:?}/etc/systemd/system" "${MK:?}/var/log" "${MK:?}/root" \
         "${MK:?}/tmp" "${MK:?}/usr/bin" "${MK:?}/usr/local"
  mkdir -p "$HS/templates" "$MK/opt" "$MK/etc/systemd/system" "$MK/var/log" \
           "$MK/root" "$MK/tmp" "$MK/usr/bin" "$MK/usr/local/bin"
  rm -f "$MOCKS/docker"
  echo "$CT_IP" > "$HS/ct_ip"
  echo "150" > "$HS/nextid"
  echo "0.19.0" > "$HS/latest_tag"
  echo "amd64" > "$HS/arch"
  : > "$HS/ct_list"
  : > "$HS/qm_list"
  : > "$HS/calls.log"
  : > "$HS/installed_pkgs"
  touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
  touch "$HS/templates/debian-12-standard_12.12-1_amd64.tar.zst"
  cat > "$MK/etc/os-release" <<'OSR'
ID=debian
VERSION_CODENAME=trixie
OSR
  cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        47526168        23600000   66.80%
local-lvm     lvmthin     active       165195776        20000000       145195776   12.11%
ROWS
  cat > "$HS/pveam_available" <<'AVAIL'
system          debian-13-standard_13.6-1_amd64.tar.zst
system          debian-13-standard_13.6-1_arm64.tar.zst
system          debian-12-standard_12.12-1_amd64.tar.zst
AVAIL
}

run_installer() {
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      OPENPENCIL_LOG_FILE="$CUR_DIR/installer.log" \
      bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15   # tee-Prozess des Installers auslaufen lassen (Log-Race)
  echo "$ec"
}
run_installer_env() {
  local envs="$1"; shift
  local -a ev=()
  read -r -a ev <<< "$envs"
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      OPENPENCIL_LOG_FILE="$CUR_DIR/installer.log" "${ev[@]}" \
      bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15
  echo "$ec"
}
run_installer_bash_c() {
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      OPENPENCIL_LOG_FILE="$CUR_DIR/installer.log" \
      bash -c "$(cat "$SCRIPT")" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15
  echo "$ec"
}

ENV_MOCK="$MK/opt/openpencil/.env"
COMPOSE_MOCK="$MK/opt/openpencil/docker-compose.yml"
TOML_MOCK="$MK/opt/openpencil/openpencil-cloud.toml"
S3_MOCK="$MK/opt/openpencil/seaweedfs/s3.json"
UNIT_MOCK="$MK/etc/systemd/system/openpencil.service"
ADMIN_MOCK="$MK/usr/local/bin/openpencil-admin"
BACKUP_MOCK="$MK/usr/local/bin/openpencil-backup"

exec > >(tee "$MK/harness.log") 2>&1
echo "════════════════════════════════════════════════════════════"
echo " 🎨 OpenPencil-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Validierung ════════════════
t "--help"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "--update"; assert_out "--enrollment"; assert_out "--smtp-host"; assert_out "--non-interactive"

t "unbekannte Option"
reset_state
ec=$(run_installer --bogus); assert_exit 1 "$ec"; assert_out "Unbekannte Option"

t "--id ungültig / belegt (CT)"
reset_state
ec=$(run_installer --id abc --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"
reset_state
ec=$(run_installer --id 50 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"
reset_state
echo "150 stopped admidio" >> "$HS/ct_list"; echo "stopped" > "$HS/ct_150.status"; echo "admidio" > "$HS/ct_150.hostname"
ec=$(run_installer --id 150 --non-interactive); assert_exit 1 "$ec"; assert_out "bereits belegt"

t "--id belegt (VM)"
reset_state
echo "150 VerkaufBareInstanz stopped 4096 32.00 0" >> "$HS/qm_list"
ec=$(run_installer --id 150 --non-interactive); assert_exit 1 "$ec"; assert_out "bereits belegt"

t "--cores / --memory / --disk / --ct-password ungültig"
reset_state
ec=$(run_installer --cores abc --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige CPU-Anzahl"
reset_state
ec=$(run_installer --memory 512 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige RAM-Größe"
reset_state
ec=$(run_installer --disk 2 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Disk-Größe"
reset_state
ec=$(run_installer --ct-password short --non-interactive); assert_exit 1 "$ec"; assert_out "mindestens 12 Zeichen"

t "--ip / --gateway ungültig"
reset_state
ec=$(run_installer --ip 10.0.0.5 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige statische IP"
reset_state
ec=$(run_installer --gateway 10.0.0.1 --non-interactive); assert_exit 1 "$ec"; assert_out "braucht --ip"
reset_state
ec=$(run_installer --ip 10.0.0.5/24 --gateway nope --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiges Gateway"

t "--version / --enrollment / --public-url ungültig"
reset_state
ec=$(run_installer --version 'bad/tag' --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige App-Version"
reset_state
ec=$(run_installer --enrollment everybody --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiger --enrollment-Wert"
reset_state
ec=$(run_installer --public-url ftp://x --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige --public-url"

t "--smtp-* ungültig / unvollständig"
reset_state
ec=$(run_installer --smtp-host smtp.example.de --non-interactive); assert_exit 1 "$ec"; assert_out "braucht --smtp-host und --smtp-from"
reset_state
ec=$(run_installer --smtp-host smtp.example.de --smtp-from "A <a@b.de>" --smtp-port 99999 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiger SMTP-Port"
reset_state
ec=$(run_installer --smtp-host smtp.example.de --smtp-from nope --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiger SMTP-Absender"
reset_state
ec=$(run_installer --smtp-host 'bad host' --smtp-from "A <a@b.de>" --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiger SMTP-Host"
reset_state
ec=$(run_installer --smtp-host smtp.example.de --smtp-from "A <a@b.de>" --non-interactive --smtp-secure=maybe); assert_nonzero "$ec"

t "--debug zeigt bash-Trace"
reset_state
ec=$(run_installer --debug --disk 2 --non-interactive); assert_exit 1 "$ec"
assert_out_re '^\+ msg_err'

# ════════════════ B. Frische Installation (Defaults) ════════════════
t "Standard-Installation (non-interactive, Defaults)"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "erfolgreich installiert"
assert_out "https://10.120.5.42/"
assert_out "Mailfänger: http://10.120.5.42:8025/"
assert_out "S3-Speicher: https://10.120.5.42:8333"
assert_out "TLS       : selbstsigniert"
assert_out "CTID      : 150"
assert_out "enrollment=approval"
assert_out "2 vCPU, 4096 MB RAM, 16 GB Disk"
assert_out "local-lvm (Thin-Pool"
assert_out "-- --update --id 150"
assert_out "-- --status --id 150"
assert_out "-- --uninstall --id 150 --yes"
assert_out "Update    : bash -c"
assert_out "/usr/local/bin/openpencil-admin approve DEINE@MAIL.DE"
assert_out "/usr/local/bin/openpencil-admin grant DEINE@MAIL.DE"
assert_out "Hinweis:"; assert_out "Mailpit"
assert_fcontains "$HS/ct_150.create" "--hostname openpencil"
assert_fcontains "$HS/ct_150.create" "--unprivileged 1"
assert_fcontains "$HS/ct_150.create" "--features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_150.create" "--rootfs local-lvm:16"
assert_fcontains "$HS/ct_150.create" "--memory 4096"
assert_fcontains "$HS/ct_150.create" "--cores 2"
assert_fcontains "$HS/ct_150.create" "--swap 2048"
assert_fcontains "$HS/ct_150.create" "--start 0"
assert_fcontains "$HS/ct_150.create" "debian-13-standard_13.6-1_amd64.tar.zst"
assert_fcontains "$HS/ct_150.create" "ip=dhcp"
if [[ "$(cat "$HS/ct_150.onboot" 2>/dev/null)" == "1" ]]; then pass "onboot=1 nach pct set"; else fail "onboot nicht 1"; fi
assert_file "$ENV_MOCK"
assert_no_file "$MK/opt/openpencil/smtp.env"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_CLOUD_VERSION=0.19.0"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_ENROLLMENT=approval"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_PUBLIC_URL=https://10.120.5.42"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_SMTP_HOST="
assert_no_fcontains "$ENV_MOCK" "replace-with"
if /bin/grep -qE '^BETTER_AUTH_SECRET=[0-9a-f]{64}$' "$ENV_MOCK"; then pass "BETTER_AUTH_SECRET 64 hex generiert"; else fail "BETTER_AUTH_SECRET fehlt/falsch"; fi
if /bin/grep -qE '^POSTGRES_PASSWORD=.{20,}$' "$ENV_MOCK"; then pass "DB-Passwort generiert"; else fail "DB-Passwort fehlt/zu kurz"; fi
if /bin/grep -qE '^S3_ACCESS_KEY_ID=op.{16,}$' "$ENV_MOCK"; then pass "S3-Access-Key generiert"; else fail "S3-Access-Key fehlt"; fi
if /bin/grep -qE '^S3_SECRET_ACCESS_KEY=.{30,}$' "$ENV_MOCK"; then pass "S3-Secret generiert"; else fail "S3-Secret fehlt"; fi
if [[ "$(stat -c '%a' "$ENV_MOCK" 2>/dev/null)" == "600" ]]; then pass ".env Rechte 600"; else fail ".env Rechte nicht 600"; fi
assert_same_file "$COMPOSE_MOCK" "$ROOT/deploy/docker-compose.yml"
assert_fcontains "$COMPOSE_MOCK" "-master.volumeSizeLimitMB=128"
assert_same_file "$MK/opt/openpencil/Caddyfile" "$ROOT/deploy/Caddyfile"
assert_file "$MK/opt/openpencil/tls/server.crt"
assert_file "$MK/opt/openpencil/tls/server.key"
assert_file "$MK/opt/openpencil/tls/ca.crt"
assert_fcontains "$MK/opt/openpencil/tls/.marker" "10.120.5.42|openpencil"
if openssl x509 -in "$MK/opt/openpencil/tls/server.crt" -noout -text 2>/dev/null | grep -q 'IP Address:10.120.5.42'; then pass "Zertifikat SAN IP 10.120.5.42"; else fail "Zertifikat SAN fehlt"; fi
if openssl verify -CAfile "$MK/opt/openpencil/tls/ca.crt" "$MK/opt/openpencil/tls/server.crt" >/dev/null 2>&1; then pass "Server-Zertifikat von lokaler CA signiert"; else fail "Zertifikatskette ungültig"; fi
assert_file "$TOML_MOCK"
assert_fcontains "$TOML_MOCK" 'schema_version = 2'
assert_fcontains "$TOML_MOCK" 'public_url = "https://10.120.5.42"'
assert_fcontains "$TOML_MOCK" 'endpoint = "https://10.120.5.42:8333"'
assert_fcontains "$TOML_MOCK" 'mode = "approval"'
assert_fcontains "$TOML_MOCK" 'transport = "smtp"'
assert_fcontains "$TOML_MOCK" 'from = "OpenPencil Cloud <cloud@localhost>"'
assert_fcontains "$TOML_MOCK" 'host = "mailpit"'
assert_fcontains "$TOML_MOCK" 'port = 1025'
assert_fcontains "$TOML_MOCK" 'secure = false'
sed -e 's|%%PUBLIC_URL%%|https://10.120.5.42|g' \
    -e 's|%%S3_ENDPOINT%%|https://10.120.5.42:8333|g' \
    -e 's|%%ENROLLMENT%%|approval|g' \
    -e 's|%%EMAIL_FROM%%|OpenPencil Cloud <cloud@localhost>|g' \
    -e 's|%%SMTP_HOST%%|mailpit|g' \
    -e 's|%%SMTP_PORT%%|1025|g' \
    -e 's|%%SMTP_SECURE%%|false|g' \
    "$ROOT/deploy/openpencil-cloud.toml.tpl" > "$CUR_DIR/expected.toml"
assert_same_file "$TOML_MOCK" "$CUR_DIR/expected.toml"
assert_fcontains "$S3_MOCK" '"accessKey":'
assert_fcontains "$S3_MOCK" '"actions": ["Admin", "Read", "List", "Write"]'
assert_fcontains "$S3_MOCK" "$(sed -n 's/^S3_ACCESS_KEY_ID=//p' "$ENV_MOCK")"
assert_fcontains "$S3_MOCK" "$(sed -n 's/^S3_SECRET_ACCESS_KEY=//p' "$ENV_MOCK")"
assert_file "$UNIT_MOCK"
assert_same_file "$UNIT_MOCK" "$ROOT/deploy/openpencil.service"
assert_file "$ADMIN_MOCK"
assert_same_file "$ADMIN_MOCK" "$ROOT/deploy/openpencil-admin.sh"
assert_file "$BACKUP_MOCK"
assert_same_file "$BACKUP_MOCK" "$ROOT/deploy/openpencil-backup.sh"
if [[ "$(stat -c '%a' "$ADMIN_MOCK" 2>/dev/null)" == "755" ]]; then pass "openpencil-admin 755"; else fail "openpencil-admin nicht 755"; fi
assert_calls 1 "install -y -qq docker-ce"
assert_calls 1 "docker-ce"
assert_calls 1 "systemctl restart openpencil"
assert_calls 1 "docker compose pull"
assert_file "$HS/stack_running"
if [[ "$(cat "$HS/ct_150.status" 2>/dev/null)" == "running" ]]; then pass "CT 150 running"; else fail "CT 150 nicht running"; fi
assert_out "Health-Check: https://10.120.5.42/ready → HTTP 200"
assert_out "Oberfläche: https://10.120.5.42/ → HTTP 200"
assert_out "PWA-Manifest: https://10.120.5.42/manifest.webmanifest → HTTP 200"
assert_out "S3-Endpoint: https://10.120.5.42:8333/ → HTTP 403"

# ════════════════ C. Optionen ════════════════
t "Installation mit allen Optionen"
reset_state
ec=$(run_installer --non-interactive --id 151 --cores 4 --memory 3072 --disk 20 \
  --ip 10.120.5.43/24 --gateway 10.120.5.1 --ct-password rootpw123456789 \
  --enrollment open --public-url https://design.example.de \
  --smtp-host smtp.example.de --smtp-port 465 --smtp-user mailer --smtp-password SmTpPass123 \
  --smtp-from "OpenPencil <design@example.de>" --smtp-secure \
  --version 0.18.0); assert_exit 0 "$ec"
assert_out "https://design.example.de/"
assert_out "eigener SMTP smtp.example.de:465"
assert_out "enrollment=open"
assert_out "openpencil-admin grant DEINE@MAIL.DE"
assert_no_out "openpencil-admin approve DEINE@MAIL.DE"
assert_fcontains "$HS/ct_151.create" "--cores 4"
assert_fcontains "$HS/ct_151.create" "--memory 3072"
assert_fcontains "$HS/ct_151.create" "--rootfs local-lvm:20"
assert_fcontains "$HS/ct_151.create" "ip=10.120.5.43/24"
assert_fcontains "$HS/ct_151.create" "gw=10.120.5.1"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_ENROLLMENT=open"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_PUBLIC_URL=https://design.example.de"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_SMTP_HOST=smtp.example.de"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_SMTP_PORT=465"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_SMTP_FROM=OpenPencil <design@example.de>"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_SMTP_SECURE=true"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_CLOUD_SMTP_USER=mailer"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_CLOUD_SMTP_PASSWORD=SmTpPass123"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_CLOUD_VERSION=0.18.0"
assert_fcontains "$TOML_MOCK" 'public_url = "https://design.example.de"'
assert_fcontains "$TOML_MOCK" 'endpoint = "https://10.120.5.43:8333"'
assert_fcontains "$TOML_MOCK" 'mode = "open"'
assert_fcontains "$TOML_MOCK" 'from = "OpenPencil <design@example.de>"'
assert_fcontains "$TOML_MOCK" 'host = "smtp.example.de"'
assert_fcontains "$TOML_MOCK" 'port = 465'
assert_fcontains "$TOML_MOCK" 'secure = true'
assert_file "$MK/opt/openpencil/smtp.env"
assert_fcontains "$MK/opt/openpencil/smtp.env" "OPENPENCIL_CLOUD_SMTP_USER=mailer"
assert_fcontains "$MK/opt/openpencil/smtp.env" "OPENPENCIL_CLOUD_SMTP_PASSWORD=SmTpPass123"
if [[ "$(stat -c '%a' "$MK/opt/openpencil/smtp.env" 2>/dev/null)" == "600" ]]; then pass "smtp.env Rechte 600"; else fail "smtp.env Rechte nicht 600"; fi
assert_no_calls "OPENPENCIL_CLOUD_SMTP_USER: \${"
assert_no_fcontains "$TOML_MOCK" "%%PUBLIC_URL%%"
assert_no_fcontains "$TOML_MOCK" "%%S3_ENDPOINT%%"
assert_no_fcontains "$TOML_MOCK" "%%SMTP_HOST%%"
assert_no_out "Hinweis:"
if [[ "$(stat -c '%a' "$ENV_MOCK" 2>/dev/null)" == "600" ]]; then pass ".env Rechte 600"; else fail ".env Rechte nicht 600"; fi

t "enrollment closed"
reset_state
ec=$(run_installer --non-interactive --id 150 --enrollment closed); assert_exit 0 "$ec"
assert_fcontains "$TOML_MOCK" 'mode = "closed"'
assert_fcontains "$ENV_MOCK" "OPENPENCIL_ENROLLMENT=closed"

# ════════════════ D. Storage & Template ════════════════
t "Storage: Thin-Pool fast voll → Fallback auf dir"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        46306168        24820000   65.10%
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local ("
assert_fcontains "$HS/ct_150.create" "--rootfs local:16"

t "Storage: alles zu voll → Abbruch vor pct create"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        68000000         3126168   95.60%
local-lvm     lvmthin     active       165195776       162000000         3195776   98.10%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Kein Storage hat genug freien Platz"
assert_no_file "$HS/ct_150.create"

t "Storage: explizit vorgegeben trotz Reserve-Verletzung"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150 --storage local-lvm --disk 12); assert_exit 0 "$ec"
assert_out "Reserve-Regel"
assert_fcontains "$HS/ct_150.create" "--rootfs local-lvm:12"

t "Storage: explizit zu groß / unbekannt"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150 --storage local-lvm --disk 30); assert_exit 1 "$ec"
assert_out "hat nur"
reset_state
ec=$(run_installer --non-interactive --id 150 --storage foo); assert_exit 1 "$ec"
assert_out "existiert nicht"

t "Storage: inaktive Storage wird übersprungen"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
FujiBackUp         pbs   inactive               0                0                0    0.00%
local             dir     active        71126168        47526168        23600000   66.80%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (22.5 GB frei)"

t "Storage: Bytes-Format (alte PVE-Version)"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status            Total (B)         Used (B)    Available (B)        %
local             dir     active      76304646144      50000000000      26304646144   65.50%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (24.5 GB frei)"

t "Template: nur arm64 → Fehler"
reset_state
cat > "$HS/pveam_available" <<'AVAIL'
system          debian-13-standard_13.6-1_arm64.tar.zst
AVAIL
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Kein Template"; assert_no_file "$HS/ct_150.create"

t "Template: Fallback Debian 12"
reset_state
cat > "$HS/pveam_available" <<'AVAIL'
system          debian-12-standard_12.12-1_amd64.tar.zst
AVAIL
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "debian-12-standard_12.12-1_amd64.tar.zst"

# ════════════════ E. One-Liner-Formen ════════════════
t "One-Liner mit --"
reset_state
ec=$(run_installer_bash_c -- --non-interactive --id 150); assert_exit 0 "$ec"

t "One-Liner ohne Trenner (\$0=--non-interactive)"
reset_state
ec=$(run_installer_bash_c --non-interactive --id 150); assert_exit 0 "$ec"

t "One-Liner mit überzähligen Anführungszeichen"
reset_state
ec=$(run_installer_bash_c -- --non-interactive --id 150 '"' "'"); assert_exit 0 "$ec"

t "Update über One-Liner"
ec=$(run_installer_bash_c -- --update --id 150); assert_exit 0 "$ec"
assert_out "Update abgeschlossen"

# ════════════════ F. Update ════════════════
t "Update: neue Version, Konfiguration bleibt erhalten"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
printf 'CUSTOM_SETTING=keepme\n' >> "$ENV_MOCK"
dbpw_before=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$ENV_MOCK")
secret_before=$(sed -n 's/^BETTER_AUTH_SECRET=//p' "$ENV_MOCK")
s3key_before=$(sed -n 's/^S3_ACCESS_KEY_ID=//p' "$ENV_MOCK")
echo "0.20.0" > "$HS/latest_tag"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Version: 0.19.0 → 0.20.0"
assert_out "Update abgeschlossen"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_CLOUD_VERSION=0.20.0"
assert_fcontains "$ENV_MOCK" "CUSTOM_SETTING=keepme"
assert_fcontains "$ENV_MOCK" "POSTGRES_PASSWORD=$dbpw_before"
assert_fcontains "$ENV_MOCK" "BETTER_AUTH_SECRET=$secret_before"
assert_fcontains "$ENV_MOCK" "S3_ACCESS_KEY_ID=$s3key_before"
assert_file "$MK/opt/openpencil/.env.bak"
assert_file "$MK/opt/openpencil/docker-compose.yml.bak"
assert_file "$MK/opt/openpencil/openpencil-cloud.toml.bak"
assert_file "$HS/stack_running"
assert_calls 1 "systemctl restart openpencil"

t "Update: Enrollment und SMTP nachrüsten"
ec=$(run_installer --non-interactive --update --id 150 --enrollment open \
  --smtp-host mail.example.de --smtp-port 587 --smtp-user u1 --smtp-password p1 \
  --smtp-from "Design Team <design@example.de>"); assert_exit 0 "$ec"
assert_fcontains "$TOML_MOCK" 'mode = "open"'
assert_fcontains "$TOML_MOCK" 'from = "Design Team <design@example.de>"'
assert_fcontains "$TOML_MOCK" 'host = "mail.example.de"'
assert_fcontains "$TOML_MOCK" 'port = 587'
assert_fcontains "$TOML_MOCK" 'secure = false'
assert_fcontains "$ENV_MOCK" "OPENPENCIL_ENROLLMENT=open"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_SMTP_HOST=mail.example.de"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_CLOUD_SMTP_USER=u1"
assert_fcontains "$ENV_MOCK" "CUSTOM_SETTING=keepme"
assert_file "$MK/opt/openpencil/smtp.env"
assert_fcontains "$MK/opt/openpencil/smtp.env" "OPENPENCIL_CLOUD_SMTP_USER=u1"
assert_fcontains "$MK/opt/openpencil/smtp.env" "OPENPENCIL_CLOUD_SMTP_PASSWORD=p1"

t "Update mit --public-url und gepinnter Version"
ec=$(run_installer --non-interactive --update --id 150 --public-url https://pencil.example.de --version 0.19.0); assert_exit 0 "$ec"
assert_fcontains "$TOML_MOCK" 'public_url = "https://pencil.example.de"'
assert_fcontains "$ENV_MOCK" "OPENPENCIL_PUBLIC_URL=https://pencil.example.de"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_CLOUD_VERSION=0.19.0"

t "Update: IP-Wechsel zieht public_url + S3-Endpoint nach"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "10.120.5.99" > "$HS/ct_ip"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_fcontains "$TOML_MOCK" 'public_url = "https://10.120.5.99"'
assert_fcontains "$TOML_MOCK" 'endpoint = "https://10.120.5.99:8333"'
assert_fcontains "$ENV_MOCK" "OPENPENCIL_PUBLIC_URL=https://10.120.5.99"
assert_out "https://10.120.5.99/"
if openssl x509 -in "$MK/opt/openpencil/tls/server.crt" -noout -text 2>/dev/null | grep -q 'IP Address:10.120.5.99'; then pass "Zertifikat nach IP-Wechsel neu (SAN 10.120.5.99)"; else fail "Zertifikat nicht aktualisiert"; fi

t "Update: Release-API nicht erreichbar → Fallback"
reset_state
echo "0.20.0" > "$HS/latest_tag"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
touch "$HS/release_fail"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Version: 0.20.0 → 0.19.0"
assert_fcontains "$ENV_MOCK" "OPENPENCIL_CLOUD_VERSION=0.19.0"

t "Update startet gestoppten CT"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "stopped" > "$HS/ct_150.status"
rm -f "$HS/stack_running" "$HS/svc_openpencil.active"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Starte gestoppten Container"
if [[ "$(cat "$HS/ct_150.status")" == "running" ]]; then pass "CT wieder running"; else fail "CT nicht gestartet"; fi

t "Update: pull schlägt fehl → Fehlerkette"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "always" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 1 "$ec"
assert_out "docker compose pull fehlgeschlagen"
assert_out "Diagnose aus Container 150"
assert_calls 4 "docker compose pull"

t "Update: fehlender CT / fehlende Installation"
reset_state
ec=$(run_installer --non-interactive --update --id 999); assert_exit 1 "$ec"; assert_out "existiert nicht"
reset_state
echo "150 stopped fremdapp" >> "$HS/ct_list"; echo "stopped" > "$HS/ct_150.status"; echo "fremdapp" > "$HS/ct_150.hostname"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 1 "$ec"; assert_out "Keine OpenPencil-Installation"

t "Update: SMTP nur halb angegeben → Fehler"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --non-interactive --update --id 150 --smtp-host nurhost.example.de); assert_exit 1 "$ec"; assert_out "zusammen angeben"

# ════════════════ G. Status ════════════════
t "Status: laufend, gesund"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --status --id 150); assert_exit 0 "$ec"
assert_out "Zustand   : running"
assert_out "Service   : active"
assert_out "HTTP      : 200"
assert_out "Version   : 0.19.0"
assert_out "enrollment=approval"
assert_out "URL       : https://10.120.5.42"
assert_out "HTTP      : 200 → https://10.120.5.42/ready"

t "Status: CT gestoppt → exit 1"
echo "stopped" > "$HS/ct_150.status"
ec=$(run_installer --status --id 150); assert_exit 1 "$ec"
assert_out "Zustand   : stopped"

t "Status: Health kaputt → exit 1"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
rm -f "$HS/stack_running"
ec=$(run_installer --status --id 150); assert_exit 1 "$ec"
assert_out "HTTP      : 000"

t "Status: automatisch per Hostname gefunden"
touch "$HS/stack_running"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container : 150"

t "Status: unbekannter CT"
ec=$(run_installer --status --id 999); assert_exit 1 "$ec"
assert_out "existiert nicht"

# ════════════════ H. Uninstall ════════════════
t "Uninstall: Schutz ohne --yes"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --uninstall --id 150 --non-interactive); assert_exit 1 "$ec"
assert_out "benötigt --yes"
assert_file "$HS/ct_150.status"

t "Uninstall mit --yes"
ec=$(run_installer --uninstall --id 150 --yes); assert_exit 0 "$ec"
assert_out "entfernt"
assert_no_file "$HS/ct_150.status"
assert_calls 1 "pct destroy 150 --purge"
assert_no_calls "pct stop 150 --timeout"

t "Uninstall: unbekannter CT"
ec=$(run_installer --uninstall --id 150 --yes); assert_exit 1 "$ec"
assert_out "existiert nicht"

# ════════════════ I. Idempotenz & --force ════════════════
t "Erneuter Lauf auf bestehendem CT → Update"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "existiert bereits"
assert_out "Update abgeschlossen"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "1" ]]; then pass "kein zweites pct create"; else fail "pct create mehrfach"; fi

t "Installation ohne --id findet eigenen CT per Hostname"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Bestehende Installations-Container 150"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "1" ]]; then pass "kein zweites pct create"; else fail "pct create mehrfach"; fi

t "--force non-interactive ohne --yes → Fehler"
ec=$(run_installer --non-interactive --force --id 150); assert_exit 1 "$ec"
assert_out "benötigt --yes"

t "--force mit --yes → neu installieren"
ec=$(run_installer --non-interactive --force --yes --id 150); assert_exit 0 "$ec"
assert_out "entfernt – Neuinstallation folgt"
assert_no_calls "pct stop 150 --timeout"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "2" ]]; then pass "pct create erneut (count=2)"; else fail "create_count=$(cat "$HS/create_count" 2>/dev/null)"; fi
assert_file "$HS/ct_150.create"

t "nächste freie ID überspringt belegten CT"
reset_state
echo "130 running belegt" >> "$HS/ct_list"; echo "running" > "$HS/ct_130.status"; echo "belegt" > "$HS/ct_130.hostname"
echo "130" > "$HS/nextid"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_file "$HS/ct_131.create"
assert_out "CTID      : 131"

# ════════════════ J. Fehlerkette ════════════════
t "pct create schlägt fehl → vollständige Fehlerkette"
reset_state
touch "$HS/create_fail"
ec=$(run_installer --non-interactive --id 150); assert_nonzero "$ec"
assert_out "FEHLER"
assert_out "Phase     : Container-Erstellung"
assert_out "Befehl    :"
assert_out "CTID      : 150"
assert_out "Logzeilen"

t "docker compose config schlägt fehl → Diagnose"
reset_state
touch "$HS/compose_config_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "docker compose config meldet Fehler"
assert_out "Diagnose aus Container 150"
assert_out "docker compose ps -a"

t "systemd-Start schlägt fehl → Diagnose"
reset_state
touch "$HS/systemctl_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Installation unvollständig"
assert_out "Health-Check antwortet nach 180 s nicht"

t "pull schlägt bei frischer Installation 3× fehl"
reset_state
echo "always" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Versuch 3/3"
assert_calls 3 "docker compose pull"

t "pull: einmaliger Fehler → Retry klappt"
reset_state
echo "once" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Versuch 1/3"
assert_calls 2 "docker compose pull"

t "Health-Check kaputt → Fehler"
reset_state
touch "$HS/ready_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Health-Check antwortet nach 180 s nicht"

t "Oberfläche 404 → Warnung beim Manifest, Fehler beim Root"
reset_state
touch "$HS/root_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Oberfläche antwortet mit HTTP"

t "Manifest 404 → nur Warnung, Installation ok"
reset_state
touch "$HS/manifest_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "PWA-Manifest antwortet mit HTTP"
assert_out "erfolgreich installiert"

echo
echo "════════════════════════════════════════════════════════════"
if [[ "${FAILED:-0}" -gt 0 ]]; then
  echo "ERGEBNIS: FEHLGESCHLAGEN ($FAILED Fehler, $PASSED grün)"
  exit 1
fi
echo "ERGEBNIS: ALLE CASES GRÜN ($PASSED Assertions)"
exit 0
