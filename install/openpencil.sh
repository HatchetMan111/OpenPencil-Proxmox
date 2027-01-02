#!/usr/bin/env bash
# =============================================================================
#  🎨 OpenPencil – Proxmox VE One-Click-Installer (LXC, Docker Compose)
#  Repo:     https://github.com/HatchetMan111/OpenPencil-Proxmox
#  Upstream: https://github.com/open-pencil/open-pencil (MIT; Cloud Apache-2.0)
#
#  Erstellt einen unprivilegierten Debian-13-LXC und installiert darin
#  OpenPencil Cloud: den selbsthostbaren Betreiber-Teil der quelloffenen
#  Figma-Alternative (Editor, Konten, Workspaces, Dokument-Revisionen in
#  S3-kompatiblem Speicher, Teilen, Live-Zusammenarbeit, Admin-Seiten).
#  Stack: Docker CE + Compose mit dem offiziellen Image
#  ghcr.io/open-pencil/cloud:<version> (gepinnt auf das letzte stabile Release,
#  Fallback 0.19.0), PostgreSQL 17, SeaweedFS (S3), Mailpit (Mailfänger, UI
#  Port 8025), aws-cli (legt den Bucket an) und Caddy als TLS-Proxy. HTTPS auf
#  Port 443 (Editor/Portal) und 8333 (S3-Endpoint) mit selbstsigniertem
#  Zertifikat (CA: /opt/openpencil/tls/ca.crt) – der Editor verbindet sich nur
#  mit HTTPS-Servern. Der Server migriert die DB beim Start; Health: GET /ready.
#
#  Aufruf (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh)"
#
#  Optionen (hinter dem schließenden Anführungszeichen bzw. mit --):
#    --id 150 --memory 4096 --disk 16 --enrollment approval|open|closed
#    --public-url https://design.example.com --smtp-host … --smtp-port 587 --smtp-from …
#    --update | --status | --uninstall [--yes] | --force | --debug | --non-interactive
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen in Kommentaren/Ausgaben sind Absicht
set -Eeuo pipefail

# ── Konstanten ──────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="OpenPencil"
APP_SLUG="openpencil"
UPSTREAM_URL="https://github.com/open-pencil/open-pencil"
REPO_URL="https://github.com/HatchetMan111/OpenPencil-Proxmox"
RAW_URL="https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh"
RELEASES_URL="https://api.github.com/repos/open-pencil/open-pencil/releases/latest"
FALLBACK_VERSION="0.19.0"
APP_DIR="/opt/openpencil"
SERVICE_NAME="openpencil"
APP_PORT=8787
HTTPS_PORT=443
S3_PORT=8333
MAILPIT_PORT=8025
HEALTH_PATH="/ready"
DEFAULT_OS="debian"
DEFAULT_OS_MAJOR="13"          # Fallback 12, falls 13 nicht verfügbar
DEFAULT_TEMPLATE_STORAGE="local"
ONE_LINER='bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh)"'

# ── Optionen (per Umgebungsvariable vorbelegbar, per Flag überschreibbar) ───
OPT_ID="${CTID:-}"
OPT_CORES="${CPU:-}"
OPT_MEMORY="${RAM:-${MEMORY:-}}"
OPT_DISK="${DISK:-}"
OPT_SWAP="${SWAP:-}"
OPT_BRIDGE="${BRIDGE:-}"
OPT_UNPRIV="${UNPRIV:-}"
OPT_STORAGE="${STORAGE:-}"
OPT_TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
OPT_IP="${STATIC_IP:-}"
OPT_GATEWAY="${GATEWAY:-}"
OPT_CT_PASSWORD="${CT_PASSWORD:-}"
OPT_ENROLLMENT="${ENROLLMENT:-}"
OPT_SMTP_HOST="${SMTP_HOST:-}"
OPT_SMTP_PORT="${SMTP_PORT:-}"
OPT_SMTP_USER="${SMTP_USER:-}"
OPT_SMTP_PASSWORD="${SMTP_PASSWORD:-}"
OPT_SMTP_FROM="${SMTP_FROM:-}"
OPT_SMTP_SECURE="${SMTP_SECURE:-}"
OPT_PUBLIC_URL="${PUBLIC_URL:-}"
OPT_VERSION="${APP_VERSION:-}"

# ── Zustand ─────────────────────────────────────────────────────────────────
ACTION="install"
FORCE=0
ASSUME_YES=0
NON_INTERACTIVE=0
DEBUG=0
CURRENT_STAGE="Initialisierung"
LOG_FILE="${OPENPENCIL_LOG_FILE:-/tmp/openpencil-install-$(date +%Y%m%d-%H%M%S).log}"
TMP_DIR=""
TEMPLATE_VOLID=""
CT_IP=""
CTID=""
CPU=2
RAM=4096
DISK=16
SWAP=2048
BRIDGE="vmbr0"
UNPRIV=1
STATIC_IP=""
GATEWAY=""
CT_PASSWORD=""
STORAGE=""
TEMPLATE_STORAGE="local"
ENROLLMENT="approval"
SMTP_HOST=""
SMTP_PORT="587"
SMTP_USER=""
SMTP_PASSWORD=""
SMTP_FROM=""
SMTP_SECURE="false"
PUBLIC_URL=""
S3_ENDPOINT=""
TARGET_VERSION=""
DB_PASSWORD=""
BETTER_AUTH_SECRET=""
S3_ACCESS_KEY_ID=""
S3_SECRET_ACCESS_KEY=""
ENV_CONTENT=""

# ── Ausgabe ─────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*"; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
die()      { msg_err "$*"; exit 1; }

cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
on_error() {
  local ec=$1 line=$2 cmd=$3
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$ec"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CTID:-<noch nicht gesetzt>}"
    printf '================================================\n'
  } >&2
  if [[ -f "$LOG_FILE" ]]; then
    printf 'Letzte Logzeilen (%s):\n' "$LOG_FILE" >&2
    tail -n 25 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' >&2 || true
  fi
  if [[ -n "${CTID:-}" ]] && pct status "$CTID" &>/dev/null; then
    printf 'Diagnose aus Container %s:\n' "$CTID" >&2
    pct exec "$CTID" -- bash -c '
      systemctl status openpencil --no-pager -l 2>/dev/null | tail -n 15
      echo "--- journalctl -u openpencil (letzte 20) ---"
      journalctl -u openpencil -n 20 --no-pager 2>/dev/null | tail -n 20
      echo "--- docker compose ps -a ---"
      cd /opt/openpencil 2>/dev/null && docker compose ps -a 2>/dev/null || true
      echo "--- docker compose logs (letzte 40) ---"
      cd /opt/openpencil 2>/dev/null && docker compose logs --tail 40 2>/dev/null || true
    ' 2>/dev/null | sed 's/^/    /' >&2 || true
    printf 'Container %s wurde NICHT gelöscht. Inspektion: pct enter %s\n' "$CTID" "$CTID" >&2
  fi
  printf 'Vollständiges Log: %s\n' "$LOG_FILE" >&2
  printf 'Für vollen bash-Trace erneut mit --debug starten.\n' >&2
}

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE (LXC + Docker Compose)

Aufruf:
  bash -c "\$(wget --no-cache --no-cookies -qLO - ${RAW_URL})"
  ... gefolgt von Optionen (mit -- davor), z. B.:
  ... " -- --non-interactive --id 150

Aktionen:
  --update             App-Image auf letztes stabiles Release aktualisieren, Konfiguration/Daten erhalten
  --status             CT, Dienst, HTTP-Health, Version, URLs anzeigen
  --uninstall          Container inkl. Daten entfernen (mit --yes ohne Rückfrage)
  --force              bestehenden eigenen CT löschen und neu installieren (braucht --yes bzw. Rückfrage)
  --yes, -y            Rückfragen automatisch mit ja beantworten
  --debug, -x          Bash-Trace (set -x)
  --non-interactive    keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  -h, --help           diese Hilfe

Ressourcen / Container:
  --id ID              Container-ID (Default: nächste freie ID)
  --cores N            vCPUs (Default: 2)
  --memory MB          RAM in MB (Default: 4096)
  --disk GB            Root-Disk in GB (Default: 16)
  --swap MB            Swap in MB (Default: 2048)
  --storage NAME       Storage für rootfs (Default: automatisch, Thin-Pool mit Reserve zuerst)
  --template-storage S Template-Storage (Default: local)
  --bridge BR          Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR            statische IP statt DHCP (z. B. 192.168.1.50/24)
  --gateway IP         Gateway (bei statischer IP)
  --ct-password PW     Root-Passwort des Containers (mind. 12 Zeichen, leer = generieren)
  --privileged         privilegierten Container statt unprivileged (nicht empfohlen)

OpenPencil-Konfiguration:
  --enrollment MODE    Wer ein Konto bekommt: approval (Default, Admin gibt frei), open, closed
  --public-url URL     Externe Adresse des Servers (Default: https://<CT-IP>)
  --smtp-host HOST     Eigener SMTP-Versand statt Mailpit (zusammen mit --smtp-from)
  --smtp-port PORT     SMTP-Port (Default: 587)
  --smtp-user USER     SMTP-Benutzer (optional)
  --smtp-password PW   SMTP-Passwort (optional)
  --smtp-from ADRESSE  Absender, z. B. "OpenPencil <design@example.de>"
  --smtp-secure        implizites TLS (meist Port 465); sonst STARTTLS wenn der Server es anbietet
  --version TAG        App-Image-Tag (Default: letztes stabiles GitHub-Release, Fallback ${FALLBACK_VERSION})

Umgebungsvariablen: CTID CPU RAM MEMORY DISK SWAP STORAGE TEMPLATE_STORAGE BRIDGE UNPRIV
  STATIC_IP GATEWAY CT_PASSWORD ENROLLMENT PUBLIC_URL SMTP_HOST SMTP_PORT SMTP_USER
  SMTP_PASSWORD SMTP_FROM SMTP_SECURE APP_VERSION

Ablauf nach dem Paste: Storage-/Template-Wahl → unprivilegierter Debian-13-LXC
(nesting=1,keyctl=1,onboot=1) → Docker CE aus dem offiziellen Debian-Repo →
TLS-Zertifikat (lokale CA) → Compose-Stack in ${APP_DIR} (OpenPencil Cloud,
PostgreSQL, SeaweedFS, Mailpit, Caddy auf 443/8333) → systemd-Unit ${SERVICE_NAME} →
Verifikation (HTTPS: ${HEALTH_PATH} + Oberfläche + Manifest + S3-Endpoint).
Erstes Konto: im Browser registrieren, Mail über Mailpit bestätigen, dann auf dem
Host per "pct exec <ID> -- /usr/local/bin/openpencil-admin approve|grant <E-Mail>" freischalten.

Beispiele:
  ${ONE_LINER} -- --non-interactive --id 150
  ${ONE_LINER} -- --update --id 150
  ${ONE_LINER} -- --status --id 150
  ${ONE_LINER} -- --uninstall --id 150 --yes
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
parse_args() {
  if [[ "$0" == -* && "$0" != "--" ]]; then
    set -- "$0" "$@"
  fi
  local arg val
  while (( $# > 0 )); do
    arg="$1"; shift
    case "$arg" in
      ""|"--"|"\""|"'") continue ;;
      --update) ACTION="update" ;;
      --status) ACTION="status" ;;
      --uninstall) ACTION="uninstall" ;;
      --force) FORCE=1 ;;
      --yes|-y) ASSUME_YES=1 ;;
      --debug|-x) DEBUG=1 ;;
      --non-interactive) NON_INTERACTIVE=1 ;;
      --privileged) OPT_UNPRIV="0" ;;
      --smtp-secure) OPT_SMTP_SECURE="true" ;;
      -h|--help) usage; exit 0 ;;
      --id|--cores|--cpu|--memory|--disk|--swap|--storage|--template-storage|--bridge|--ip|--gateway|--ct-password|--password|--enrollment|--public-url|--smtp-host|--smtp-port|--smtp-user|--smtp-password|--smtp-from|--version)
        if (( $# < 1 )); then
          msg_err "Option $arg braucht einen Wert."; usage; exit 1
        fi
        val="$1"; shift
        case "$arg" in
          --id) OPT_ID="$val" ;;
          --cores|--cpu) OPT_CORES="$val" ;;
          --memory) OPT_MEMORY="$val" ;;
          --disk) OPT_DISK="$val" ;;
          --swap) OPT_SWAP="$val" ;;
          --storage) OPT_STORAGE="$val" ;;
          --template-storage) OPT_TEMPLATE_STORAGE="$val" ;;
          --bridge) OPT_BRIDGE="$val" ;;
          --ip) OPT_IP="$val" ;;
          --gateway) OPT_GATEWAY="$val" ;;
          --ct-password|--password) OPT_CT_PASSWORD="$val" ;;
          --enrollment) OPT_ENROLLMENT="$val" ;;
          --public-url) OPT_PUBLIC_URL="$val" ;;
          --smtp-host) OPT_SMTP_HOST="$val" ;;
          --smtp-port) OPT_SMTP_PORT="$val" ;;
          --smtp-user) OPT_SMTP_USER="$val" ;;
          --smtp-password) OPT_SMTP_PASSWORD="$val" ;;
          --smtp-from) OPT_SMTP_FROM="$val" ;;
          --version) OPT_VERSION="$val" ;;
        esac
        ;;
      *)
        msg_err "Unbekannte Option: $arg"
        usage
        exit 1
        ;;
    esac
  done
}

# ── Prüfungen ───────────────────────────────────────────────────────────────
require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
}
require_pve() {
  local c
  for c in pct qm pvesh pvesm pveam; do
    command -v "$c" >/dev/null 2>&1 || die "$c nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
  done
}

validate_id_format() {
  local id=$1
  [[ "$id" =~ ^[1-9][0-9]*$ ]] || { msg_err "Ungültige Container-ID: '$id' (numerisch erwartet)."; return 1; }
  (( id >= 100 && id <= 999999999 )) || { msg_err "Ungültige Container-ID: $id (100–999999999)."; return 1; }
  return 0
}

validate_ipv4_cidr() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
  local ip=${1%/*} o
  local IFS=.
  # shellcheck disable=SC2086
  for o in $ip; do
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}
validate_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local o
  local IFS=.
  # shellcheck disable=SC2086
  for o in $1; do
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}
no_whitespace() { [[ ! "$1" =~ [[:space:]] ]]; }
no_env_unsafe() { [[ ! "$1" =~ [[:space:]\"\'\\\$\`\#] ]]; }
no_toml_unsafe() { [[ ! "$1" =~ [[:cntrl:]\"\\] ]]; }

smtp_opts_given() {
  [[ -n "$OPT_SMTP_HOST" || -n "$OPT_SMTP_PORT" || -n "$OPT_SMTP_USER" || -n "$OPT_SMTP_PASSWORD" || -n "$OPT_SMTP_FROM" || -n "$OPT_SMTP_SECURE" ]]
}

validate_options() {
  local mode=$1   # install|update
  if [[ -n "$OPT_ID" ]]; then
    validate_id_format "$OPT_ID" || return 1
  elif [[ "$mode" == "update" || "$ACTION" == "status" || "$ACTION" == "uninstall" ]]; then
    : # wird später per Hostname aufgelöst
  fi

  if [[ "$mode" == "install" ]]; then
    [[ -z "$OPT_CORES" || "$OPT_CORES" =~ ^[0-9]+$ ]] || { msg_err "Ungültige CPU-Anzahl: $OPT_CORES"; return 1; }
    [[ -z "$OPT_CORES" ]] || { (( OPT_CORES >= 1 && OPT_CORES <= 64 )); } || { msg_err "Ungültige CPU-Anzahl: $OPT_CORES (1–64)"; return 1; }
    [[ -z "$OPT_MEMORY" || "$OPT_MEMORY" =~ ^[0-9]+$ ]] || { msg_err "Ungültige RAM-Größe: $OPT_MEMORY"; return 1; }
    [[ -z "$OPT_MEMORY" ]] || { (( OPT_MEMORY >= 1024 && OPT_MEMORY <= 131072 )); } || { msg_err "Ungültige RAM-Größe: $OPT_MEMORY (1024–131072 MB)"; return 1; }
    [[ -z "$OPT_DISK" || "$OPT_DISK" =~ ^[0-9]+$ ]] || { msg_err "Ungültige Disk-Größe: $OPT_DISK"; return 1; }
    [[ -z "$OPT_DISK" ]] || { (( OPT_DISK >= 8 && OPT_DISK <= 1024 )); } || { msg_err "Ungültige Disk-Größe: $OPT_DISK (8–1024 GB)"; return 1; }
    [[ -z "$OPT_SWAP" || "$OPT_SWAP" =~ ^[0-9]+$ ]] || { msg_err "Ungültige Swap-Größe: $OPT_SWAP"; return 1; }
    [[ -z "$OPT_SWAP" ]] || { (( OPT_SWAP >= 0 && OPT_SWAP <= 65536 )); } || { msg_err "Ungültige Swap-Größe: $OPT_SWAP (0–65536 MB)"; return 1; }
    if [[ -n "$OPT_BRIDGE" ]]; then
      [[ "$OPT_BRIDGE" =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || { msg_err "Ungültige Bridge: $OPT_BRIDGE"; return 1; }
    fi
    if [[ -n "$OPT_UNPRIV" ]]; then
      [[ "$OPT_UNPRIV" == "0" || "$OPT_UNPRIV" == "1" ]] || { msg_err "UNPRIV muss 0 oder 1 sein."; return 1; }
    fi
    if [[ -n "$OPT_IP" ]]; then
      validate_ipv4_cidr "$OPT_IP" || { msg_err "Ungültige statische IP (CIDR erwartet, z. B. 192.168.1.50/24): $OPT_IP"; return 1; }
      if [[ -n "$OPT_GATEWAY" ]]; then
        validate_ipv4 "$OPT_GATEWAY" || { msg_err "Ungültiges Gateway: $OPT_GATEWAY"; return 1; }
      fi
    elif [[ -n "$OPT_GATEWAY" ]]; then
      msg_err "--gateway braucht --ip."; return 1
    fi
    if [[ -n "$OPT_STORAGE" ]]; then
      [[ "$OPT_STORAGE" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || { msg_err "Ungültiger Storage-Name: $OPT_STORAGE"; return 1; }
    fi
    if [[ -n "$OPT_TEMPLATE_STORAGE" ]]; then
      [[ "$OPT_TEMPLATE_STORAGE" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || { msg_err "Ungültiger Template-Storage: $OPT_TEMPLATE_STORAGE"; return 1; }
    fi
    if [[ -n "$OPT_CT_PASSWORD" ]]; then
      (( ${#OPT_CT_PASSWORD} >= 12 )) || { msg_err "Root-Passwort des Containers muss mindestens 12 Zeichen haben."; return 1; }
      case "$OPT_CT_PASSWORD" in
        *[[:space:]]*) msg_err "Root-Passwort darf keine Leerzeichen enthalten."; return 1 ;;
      esac
    fi
  fi

  if [[ -n "$OPT_ENROLLMENT" ]]; then
    case "$OPT_ENROLLMENT" in
      approval|open|closed) ;;
      *) msg_err "Ungültiger --enrollment-Wert: $OPT_ENROLLMENT (approval|open|closed)"; return 1 ;;
    esac
  fi
  if [[ -n "$OPT_PUBLIC_URL" ]]; then
    [[ "$OPT_PUBLIC_URL" =~ ^https?://[^[:space:]\"\\]+$ ]] || { msg_err "Ungültige --public-url (http:// oder https:// erwartet): $OPT_PUBLIC_URL"; return 1; }
  fi
  if smtp_opts_given; then
    if [[ "$mode" == "install" ]]; then
      [[ -n "$OPT_SMTP_HOST" && -n "$OPT_SMTP_FROM" ]] || { msg_err "Eigener SMTP-Versand braucht --smtp-host und --smtp-from."; return 1; }
    elif [[ -n "$OPT_SMTP_HOST" && -z "$OPT_SMTP_FROM" ]] || [[ -z "$OPT_SMTP_HOST" && -n "$OPT_SMTP_FROM" ]]; then
      msg_err "--smtp-host und --smtp-from bitte zusammen angeben."; return 1
    fi
  fi
  if [[ -n "$OPT_SMTP_HOST" ]]; then
    [[ "$OPT_SMTP_HOST" =~ ^[A-Za-z0-9_.:-]{1,253}$ ]] || { msg_err "Ungültiger SMTP-Host: $OPT_SMTP_HOST"; return 1; }
  fi
  if [[ -n "$OPT_SMTP_PORT" ]]; then
    [[ "$OPT_SMTP_PORT" =~ ^[0-9]+$ ]] || { msg_err "Ungültiger SMTP-Port: $OPT_SMTP_PORT"; return 1; }
    (( OPT_SMTP_PORT >= 1 && OPT_SMTP_PORT <= 65535 )) || { msg_err "Ungültiger SMTP-Port: $OPT_SMTP_PORT (1–65535)"; return 1; }
  fi
  if [[ -n "$OPT_SMTP_FROM" ]]; then
    no_toml_unsafe "$OPT_SMTP_FROM" || { msg_err "SMTP-Absender enthält unzulässige Zeichen."; return 1; }
    [[ "$OPT_SMTP_FROM" == *@* && "$OPT_SMTP_FROM" != *[[:cntrl:]]* ]] || { msg_err "Ungültiger SMTP-Absender (E-Mail mit @ erwartet): $OPT_SMTP_FROM"; return 1; }
  fi
  if [[ -n "$OPT_SMTP_USER" ]]; then
    [[ "$OPT_SMTP_USER" != *[[:cntrl:]]* ]] || { msg_err "SMTP-Benutzer enthält unzulässige Zeichen."; return 1; }
  fi
  if [[ -n "$OPT_SMTP_PASSWORD" ]]; then
    [[ "$OPT_SMTP_PASSWORD" != *[[:cntrl:]]* ]] || { msg_err "SMTP-Passwort enthält unzulässige Zeichen."; return 1; }
  fi
  if [[ -n "$OPT_SMTP_SECURE" ]]; then
    case "$OPT_SMTP_SECURE" in
      true|false|1|0) ;;
      *) msg_err "SMTP_SECURE muss true oder false sein."; return 1 ;;
    esac
  fi
  if [[ -n "$OPT_VERSION" ]]; then
    local v="${OPT_VERSION#v}"
    [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || { msg_err "Ungültige App-Version: $OPT_VERSION"; return 1; }
  fi
  return 0
}

apply_runtime_defaults() {
  CTID="${OPT_ID:-}"
  CPU="${OPT_CORES:-2}"
  RAM="${OPT_MEMORY:-4096}"
  DISK="${OPT_DISK:-16}"
  SWAP="${OPT_SWAP:-2048}"
  BRIDGE="${OPT_BRIDGE:-vmbr0}"
  UNPRIV="${OPT_UNPRIV:-1}"
  STORAGE="${OPT_STORAGE:-}"
  TEMPLATE_STORAGE="${OPT_TEMPLATE_STORAGE:-$DEFAULT_TEMPLATE_STORAGE}"
  STATIC_IP="${OPT_IP:-}"
  GATEWAY="${OPT_GATEWAY:-}"
  CT_PASSWORD="${OPT_CT_PASSWORD:-}"
  ENROLLMENT="${OPT_ENROLLMENT:-approval}"
  SMTP_HOST="${OPT_SMTP_HOST:-}"
  SMTP_PORT="${OPT_SMTP_PORT:-587}"
  SMTP_USER="${OPT_SMTP_USER:-}"
  SMTP_PASSWORD="${OPT_SMTP_PASSWORD:-}"
  SMTP_FROM="${OPT_SMTP_FROM:-}"
  SMTP_SECURE="${OPT_SMTP_SECURE:-false}"
  case "$SMTP_SECURE" in 1) SMTP_SECURE="true" ;; 0) SMTP_SECURE="false" ;; esac
  TARGET_VERSION="${OPT_VERSION:-}"
}

gen_secret() { # $1 = Länge (alnum)
  openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-"$1"
}

# ── Proxmox-Helfer ──────────────────────────────────────────────────────────
ct_exists() { pct status "$1" &>/dev/null; }
qm_exists() { qm status "$1" &>/dev/null; }
container_running() {
  local st
  st=$(pct status "$CTID" 2>/dev/null) || return 1
  [[ "$st" == *running* ]]
}
pct_hostname() {
  pct config "$1" 2>/dev/null | LC_ALL=C awk -F': ' '/^hostname:/ {print $2; exit}' || true
}
find_ct_by_hostname() {
  pct list 2>/dev/null | LC_ALL=C awk -v n="$APP_SLUG" '
    NR > 1 && $NF == n { print $1 }' | sed -n '1p' || true
}
next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[1-9][0-9]*$ ]] || id=100
  while ct_exists "$id" || qm_exists "$id"; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}
get_ct_ip() {
  pct exec "$1" -- ip -4 -o addr show dev eth0 2>/dev/null \
    | LC_ALL=C awk '$2 == "eth0" && $3 == "inet" && !found { split($4, a, "/"); print a[1]; found = 1 }' || true
}
wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for (( i = 1; i <= 60; i++ )); do
    container_running && break
    sleep 1
  done
  if ! container_running; then
    msg_err "Container ${CTID} läuft nach 60 s nicht."
    pct status "$CTID" || true
    exit 1
  fi
  CT_IP=""
  for (( i = 1; i <= 90; i++ )); do
    CT_IP=$(get_ct_ip "$CTID")
    [[ -n "$CT_IP" ]] && break
    sleep 1
  done
  if [[ -z "$CT_IP" ]]; then
    msg_err "Container ${CTID} hat keine IPv4-Adresse erhalten."
    pct exec "$CTID" -- ip addr || true
    exit 1
  fi
  msg_ok "Container-IP: ${CT_IP}"
}

# Führt ein Skript (von stdin) im Container aus; Argumente als $1…$n.
ct_run() {
  local script
  script=$(cat)
  pct exec "$CTID" -- bash -c "$script" -- "$@"
}

ct_stop_hard() {
  # pct stop kennt kein --timeout (nur pct shutdown); stoppen und auf Status warten.
  local i st
  pct stop "$CTID" >/dev/null 2>&1 || true
  for (( i = 1; i <= 30; i++ )); do
    st=$(pct status "$CTID" 2>/dev/null || true)
    [[ "$st" != *running* ]] && return 0
    sleep 1
  done
  msg_err "Container ${CTID} ließ sich nicht stoppen – bitte manuell prüfen (pct status ${CTID})."
  return 1
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
pvesm_rows() {
  pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR == 1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4; avail = $(NF - 1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }'
}
select_storage() {
  CURRENT_STAGE="Storage-Wahl"
  local rows name type total avail reserve fits row
  if [[ -n "$STORAGE" ]]; then
    rows=$(pvesm_rows)
    row=$(printf '%s\n' "$rows" | LC_ALL=C awk -v n="$STORAGE" '$1 == n { print; exit }')
    [[ -n "$row" ]] || {
      msg_err "Storage '${STORAGE}' existiert nicht, ist inaktiv oder unterstützt kein rootdir."
      exit 1
    }
    read -r name type total avail <<< "$row"
    fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
    (( fits )) || {
      msg_err "Storage '${name}' hat nur ${avail} GB frei, ${DISK} GB sind nötig."
      exit 1
    }
    reserve=$(LC_ALL=C awk -v t="$total" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
    fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" -v r="$reserve" 'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
    if (( ! fits )); then
      msg_warn "Storage '${name}' explizit vorgegeben – Reserve-Regel (${reserve} GB) nicht erfüllt: nach ${DISK} GB bleiben nur $(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { printf "%.1f", a - d }') GB frei."
    fi
    msg_info "Storage explizit gewählt: ${STORAGE} (${avail} GB frei)"
    return 0
  fi

  rows=$(pvesm_rows)
  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    read -r name type total avail <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        reserve=$(LC_ALL=C awk -v t="$total" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" -v r="$reserve" 'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if (( fits )) && [[ -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_pick_avail="$avail"
        fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if (( fits )) && [[ -z "$other_pick" ]]; then
          other_pick="$name"; other_pick_avail="$avail"
        fi
        ;;
    esac
  done <<< "$rows"

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleineres --disk wählen oder --storage explizit setzen."
    exit 1
  fi
}

select_template() {
  CURRENT_STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Liste"

  local arch tpl="" ver
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  for ver in "$DEFAULT_OS_MAJOR" 12; do
    tpl=$(pveam available --section system 2>/dev/null \
      | LC_ALL=C awk -v p="^${DEFAULT_OS}-${ver}-standard_" -v a="_${arch}.tar" \
          '$2 ~ p && index($2, a) { print $2 }' | sort -V | tail -n1)
    [[ -n "$tpl" ]] && break
  done
  [[ -n "$tpl" ]] || { msg_err "Kein Template ${DEFAULT_OS}-${DEFAULT_OS_MAJOR}/12-standard (${arch}) verfügbar."; exit 1; }

  local tpl_storage="$TEMPLATE_STORAGE"
  msg_info "Lade Template ${tpl} nach ${tpl_storage}"
  pveam download "$tpl_storage" "$tpl" >/dev/null 2>&1 || true

  TEMPLATE_VOLID=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
    {
      line = $0
      sub(/^.*\//, "", line)
      sub(/[[:space:]].*$/, "", line)
      if (line == b) { print $1; exit }
    }') || true
  [[ -n "$TEMPLATE_VOLID" ]] || {
    msg_err "Template ${tpl} wurde nicht in '${tpl_storage}' gefunden (pveam list ${tpl_storage})."
    exit 1
  }
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [[ -n "$STATIC_IP" ]]; then
    net+=",ip=${STATIC_IP}"
    [[ -n "$GATEWAY" ]] && net+=",gw=${GATEWAY}"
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
    --start 0
    --description "${APP_SLUG} - ${REPO_URL}"
  )
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  msg_info "Erstelle Container ${CTID}: ${CPU} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}"
  pct create "${args[@]}"
  pct set "$CTID" --onboot 1 >/dev/null
  pct start "$CTID"
  local onboot_val
  onboot_val=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^onboot:/ { print $2; exit }' || true)
  if [[ "$onboot_val" != "1" ]]; then
    msg_warn "onboot steht nicht auf 1 – setze erneut."
    pct set "$CTID" --onboot 1 >/dev/null
  fi
  msg_ok "Container ${CTID} erstellt und gestartet"
}

# ── .env-Helfer ─────────────────────────────────────────────────────────────
env_set() { # $1 key, $2 value (global ENV_CONTENT)
  local k=$1 v=$2
  ENV_CONTENT=$(printf '%s\n' "$ENV_CONTENT" | awk -v k="$k" -v v="$v" '
    BEGIN { found = 0 }
    index($0, k "=") == 1 { print k "=" v; found = 1; next }
    { print }
    END { if (!found) print k "=" v }')
}
env_get() { # $1 key → value
  printf '%s\n' "$ENV_CONTENT" | awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { print v }'
}

build_fresh_env() {
  ENV_CONTENT="# OpenPencil Cloud – Konfiguration (Proxmox-Installer ${INSTALLER_VERSION})
# --update erhält diese Datei; Secrets und Einstellungen bleiben stehen.
OPENPENCIL_INSTALLER_VERSION=${INSTALLER_VERSION}
OPENPENCIL_CLOUD_VERSION=${TARGET_VERSION}
OPENPENCIL_ENROLLMENT=${ENROLLMENT}
OPENPENCIL_PUBLIC_URL=${PUBLIC_URL}

# Secrets (generiert – nicht weitergeben)
POSTGRES_PASSWORD=${DB_PASSWORD}
BETTER_AUTH_SECRET=${BETTER_AUTH_SECRET}
S3_ACCESS_KEY_ID=${S3_ACCESS_KEY_ID}
S3_SECRET_ACCESS_KEY=${S3_SECRET_ACCESS_KEY}

# E-Mail: leerer OPENPENCIL_SMTP_HOST = Mailpit-Fänger im Stack (UI auf Port ${MAILPIT_PORT})
OPENPENCIL_SMTP_HOST=${SMTP_HOST}
OPENPENCIL_SMTP_PORT=${SMTP_PORT}
OPENPENCIL_SMTP_FROM=${SMTP_FROM}
OPENPENCIL_SMTP_SECURE=${SMTP_SECURE}
OPENPENCIL_CLOUD_SMTP_USER=${SMTP_USER}
OPENPENCIL_CLOUD_SMTP_PASSWORD=${SMTP_PASSWORD}"
}

# SMTP-Zugangsdaten nur an den Container geben, wenn gesetzt (optionale env_file).
write_smtp_env() {
  if [[ -n "$SMTP_USER" || -n "$SMTP_PASSWORD" ]]; then
    local content
    content="# SMTP-Zugangsdaten für OpenPencil Cloud (nur bei eigenem SMTP mit Login)
OPENPENCIL_CLOUD_SMTP_USER=${SMTP_USER}
OPENPENCIL_CLOUD_SMTP_PASSWORD=${SMTP_PASSWORD}"
    write_ct_file "$APP_DIR/smtp.env" <<< "$content"
    pct exec "$CTID" -- chmod 600 "$APP_DIR/smtp.env"
  else
    pct exec "$CTID" -- rm -f "$APP_DIR/smtp.env"
  fi
}

# ── Eingebettete Deploy-Vorlagen (Quelle: deploy/ im Repo) ──────────────────
compose_template() {
cat <<'YAML'
# OpenPencil Cloud – Docker-Compose-Stack für den Proxmox-Installer.
# Vorlage: packages/cloud/deploy/compose.self-hosted.yml aus
# https://github.com/open-pencil/open-pencil (Apache-2.0, Copyright 2026 Danila Poyarkov
# and OpenPencil contributors). Angepasst: HTTPS über Caddy (443/8333) mit
# selbstsigniertem Zertifikat, eigene Secrets, Mailpit-UI im LAN erreichbar
# (Verifikationsmails), benannte Volumes.
# Version und Secrets kommen aus .env (Rechte 600).
name: openpencil-cloud

services:
  openpencil:
    image: ghcr.io/open-pencil/cloud:${OPENPENCIL_CLOUD_VERSION:?OPENPENCIL_CLOUD_VERSION in .env setzen}
    depends_on:
      postgres:
        condition: service_healthy
    # Nur vorhanden, wenn eigener SMTP mit Benutzer/Passwort konfiguriert ist
    # (leere Werte lehnt OpenPencil Cloud bei der Konfigurationsvalidierung ab).
    env_file:
      - path: ./smtp.env
        required: false
    environment:
      OPENPENCIL_CLOUD_CONFIG: /etc/openpencil/openpencil-cloud.toml
      DATABASE_URL: postgresql://openpencil:${POSTGRES_PASSWORD:?POSTGRES_PASSWORD in .env setzen}@postgres:5432/openpencil
      BETTER_AUTH_SECRET: ${BETTER_AUTH_SECRET:?BETTER_AUTH_SECRET in .env setzen}
      S3_ACCESS_KEY_ID: ${S3_ACCESS_KEY_ID:?S3_ACCESS_KEY_ID in .env setzen}
      S3_SECRET_ACCESS_KEY: ${S3_SECRET_ACCESS_KEY:?S3_SECRET_ACCESS_KEY in .env setzen}
      # Server prüft /ready gegen den eigenen HTTPS-S3-Endpoint (Caddy, lokale CA)
      NODE_EXTRA_CA_CERTS: /etc/openpencil/tls/ca.crt
    volumes:
      - ./openpencil-cloud.toml:/etc/openpencil/openpencil-cloud.toml:ro
      - ./tls/ca.crt:/etc/openpencil/tls/ca.crt:ro
    restart: unless-stopped

  # HTTPS für Editor/Portal (443) und S3-Endpoint (8333): Der Editor verbindet
  # sich nur mit HTTPS-Servern (oder localhost), Browser laden Presigned-URLs
  # nur aus HTTPS-Seiten. Zertifikat siehe ./tls/ (vom Installer erzeugt).
  caddy:
    image: caddy:2.10.2-alpine
    depends_on:
      - openpencil
    ports:
      - '443:443'
      - '8333:8333'
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./tls:/etc/caddy/tls:ro
    restart: unless-stopped

  seaweedfs:
    image: chrislusf/seaweedfs:4.41
    network_mode: service:openpencil
    depends_on:
      - openpencil
    command:
      - server
      - -dir=/data
      - -s3
      - -s3.port=8333
      - -s3.config=/etc/seaweedfs/s3.json
      - -master.telemetry=false
      # 128 MB statt 1 GB pro Volume: auf kleinen Disks bleiben so genug
      # Volume-Slots für Bucket-Collection UND Filer-Metadaten (Default-
      # Collection). Mit 1-GB-Volumes auf 8-GB-Disk waren alle 4 Slots vom
      # Bucket belegt -> Filer-Log-Schreibfehler, S3 und /ready hingen.
      - -master.volumeSizeLimitMB=128
    volumes:
      - openpencil-storage:/data
      - ./seaweedfs/s3.json:/etc/seaweedfs/s3.json:ro
    healthcheck:
      test: ['CMD', 'nc', '-z', '127.0.0.1', '8333']
      interval: 2s
      timeout: 3s
      retries: 30
    restart: unless-stopped

  bucket:
    image: amazon/aws-cli:2.27.49
    network_mode: service:openpencil
    depends_on:
      seaweedfs:
        condition: service_healthy
    environment:
      AWS_ACCESS_KEY_ID: ${S3_ACCESS_KEY_ID:?S3_ACCESS_KEY_ID in .env setzen}
      AWS_SECRET_ACCESS_KEY: ${S3_SECRET_ACCESS_KEY:?S3_SECRET_ACCESS_KEY in .env setzen}
      AWS_DEFAULT_REGION: us-east-1
    entrypoint: ['/bin/sh', '-c']
    command:
      - >-
        aws --endpoint-url http://127.0.0.1:8333 s3api head-bucket --bucket openpencil
        || aws --endpoint-url http://127.0.0.1:8333 s3api create-bucket --bucket openpencil
    restart: 'no'

  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: openpencil
      POSTGRES_USER: openpencil
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD in .env setzen}
    healthcheck:
      test: ['CMD-SHELL', 'pg_isready -U openpencil -d openpencil']
      interval: 2s
      timeout: 3s
      retries: 30
    volumes:
      - openpencil-database:/var/lib/postgresql/data
    restart: unless-stopped

  mailpit:
    image: axllent/mailpit:v1.31.0
    environment:
      MP_DISABLE_VERSION_CHECK: 'true'
      MP_SMTP_DISABLE_RDNS: 'true'
    ports:
      - '8025:8025'
    restart: unless-stopped

volumes:
  openpencil-database:
    name: openpencil-database
  openpencil-storage:
    name: openpencil-storage
YAML
}


caddyfile_template() {
cat <<'CADDY'
# TLS-Terminierung für OpenPencil Cloud (Editor/Portal auf 443) und den
# S3-Endpoint (SeaweedFS auf 8333). Der Editor akzeptiert Cloud-Server nur
# über HTTPS (oder localhost); der Browser braucht für Presigned-Uploads HTTPS
# auf dem S3-Endpoint. Zertifikat: ./tls/server.crt (SAN = CT-IP + Hostname,
# signiert von der lokalen CA ./tls/ca.crt).
{
	admin off
	auto_https disable_redirects
}

https://:443 {
	tls /etc/caddy/tls/server.crt /etc/caddy/tls/server.key
	reverse_proxy openpencil:8787
}

https://:8333 {
	tls /etc/caddy/tls/server.crt /etc/caddy/tls/server.key
	reverse_proxy openpencil:8333
}
CADDY
}

toml_template() {
cat <<'TOML'
# OpenPencil Cloud – Konfiguration (Vorlage des Proxmox-Installers).
# Platzhalter (%%…%%) füllt der Installer: PUBLIC_URL, S3_ENDPOINT, ENROLLMENT,
# EMAIL_FROM, SMTP_HOST, SMTP_PORT, SMTP_SECURE.
# Basis: packages/cloud/deploy/self-hosted/openpencil-cloud.toml aus
# https://github.com/open-pencil/open-pencil (Apache-2.0, Copyright 2026 Danila Poyarkov
# and OpenPencil contributors). Alle Einstellungen dokumentiert:
# packages/cloud/deploy/openpencil-cloud.example.toml und
# https://openpencil.dev/cloud/self-hosting/
schema_version = 2

[deployment]
mode = "self-hosted"
public_url = "%%PUBLIC_URL%%"
indexing = "deny"
local_editor = true

[database]

[authentication.enrollment]
mode = "%%ENROLLMENT%%"
notification_emails = []

[authentication.email_password]
enabled = true
sign_up = true
minimum_password_length = 8
maximum_password_length = 128
verification_link_lifetime_minutes = 60
password_reset_link_lifetime_minutes = 60
compromised_password_check = false

[authentication.mfa]
required_for_admins = false
totp = true
recovery_codes = true
trusted_device_lifetime_days = 14

[authentication.passkeys]
enabled = true
rp_name = "OpenPencil Cloud"

[authentication.trusted_proxies]
headers = []
addresses = []

[object_storage]
endpoint = "%%S3_ENDPOINT%%"
region = "us-east-1"
bucket = "openpencil"
force_path_style = true
checksum_verification = "metadata"
maximum_upload_bytes = 1073741824

[collaboration]
maximum_message_bytes = 1048576
maximum_connections_per_room = 1000

[documents]
retention_days = 30
purge_grace_days = 7

[email]
transport = "smtp"
from = "%%EMAIL_FROM%%"

[email.smtp]
host = "%%SMTP_HOST%%"
port = %%SMTP_PORT%%
secure = %%SMTP_SECURE%%

[workers.email]
batch_size = 50
interval_ms = 5000
lease_ms = 300000
maximum_attempts = 5

[workers.cleanup]
enabled = true
batch_size = 100
interval_ms = 60000
lease_ms = 300000

[entitlements]
source = "static"

[entitlements.documents]
maximum_file_bytes = 1073741824
revision_history = true

[entitlements.storage]
maximum_bytes = 1099511627776

[entitlements.sharing]
links = true
guest_view = true
guest_edit = false
guest_presence = true

[entitlements.collaboration]
enabled = true
maximum_participants = 100
TOML
}

s3_template() {
cat <<'JSON'
{
  "identities": [
    {
      "name": "openpencil-cloud",
      "credentials": [
        {
          "accessKey": "%%S3_ACCESS_KEY_ID%%",
          "secretKey": "%%S3_SECRET_ACCESS_KEY%%"
        }
      ],
      "actions": ["Admin", "Read", "List", "Write"]
    }
  ]
}
JSON
}

unit_template() {
cat <<'UNIT'
[Unit]
Description=OpenPencil Cloud (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/openpencil
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=-/usr/bin/docker compose down
TimeoutStartSec=600

[Install]
WantedBy=multi-user.target
UNIT
}

admin_helper_template() {
cat <<'ADMIN'
#!/bin/sh
# OpenPencil-Operator-Befehl im Container ausführen (liest nur DATABASE_URL):
#   openpencil-admin approve you@example.com   # Konto freigeben (enrollment = approval)
#   openpencil-admin grant you@example.com     # nach dem ersten Login zum Deployment-Admin machen
#   openpencil-admin request you@example.com   # Zugriffsanfrage ohne Mail anlegen
set -eu
cd /opt/openpencil
exec docker compose run --rm --no-deps -T openpencil node server.mjs admin "$@"
ADMIN
}

backup_helper_template() {
cat <<'BACKUP'
#!/bin/sh
# Sichert PostgreSQL und den S3-Objektspeicher (SeaweedFS-Volume) nach
# /root/openpencil-backups/<Zeitstempel>/ – Ausgabe: der Backup-Ordner.
# Datenbank und Storage gehören zusammen (siehe README „Backup & Restore").
set -eu
cd /opt/openpencil
stamp=$(date +%Y%m%d-%H%M%S)
dir="/root/openpencil-backups/$stamp"
umask 077
mkdir -p "$dir"
docker compose exec -T postgres pg_dump -U openpencil -Fc openpencil > "$dir/database.dump"
docker run --rm -v openpencil-storage:/data:ro -v "$dir":/backup postgres:17-alpine \
  tar czf /backup/storage.tar.gz -C /data .
printf '%s\n' "$dir"
BACKUP
}

# ── Rendern: Platzhalter literal ersetzen ───────────────────────────────────
render_toml() { # $1 PUBLIC_URL $2 S3_ENDPOINT $3 ENROLLMENT $4 EMAIL_FROM $5 SMTP_HOST $6 SMTP_PORT $7 SMTP_SECURE
  local t
  t=$(toml_template)
  t=${t//%%PUBLIC_URL%%/$1}
  t=${t//%%S3_ENDPOINT%%/$2}
  t=${t//%%ENROLLMENT%%/$3}
  t=${t//%%EMAIL_FROM%%/$4}
  t=${t//%%SMTP_HOST%%/$5}
  t=${t//%%SMTP_PORT%%/$6}
  t=${t//%%SMTP_SECURE%%/$7}
  printf '%s\n' "$t"
}

render_s3() { # nutzt S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY
  local t
  t=$(s3_template)
  t=${t//%%S3_ACCESS_KEY_ID%%/$S3_ACCESS_KEY_ID}
  t=${t//%%S3_SECRET_ACCESS_KEY%%/$S3_SECRET_ACCESS_KEY}
  printf '%s\n' "$t"
}

# Effektive E-Mail-Werte: eigener SMTP oder Mailpit (Port 1025 im Compose-Netz).
effective_email_from() { if [[ -n "$SMTP_HOST" ]]; then printf '%s' "$SMTP_FROM"; else printf '%s' 'OpenPencil Cloud <cloud@localhost>'; fi; }
effective_smtp_host() { if [[ -n "$SMTP_HOST" ]]; then printf '%s' "$SMTP_HOST"; else printf '%s' 'mailpit'; fi; }
effective_smtp_port() { if [[ -n "$SMTP_HOST" ]]; then printf '%s' "$SMTP_PORT"; else printf '%s' '1025'; fi; }
effective_smtp_secure() { if [[ -n "$SMTP_HOST" ]]; then printf '%s' "$SMTP_SECURE"; else printf '%s' 'false'; fi; }

# ── TOML lesen/patchen (Update erhält eigene Anpassungen) ───────────────────
toml_get_public_url() { # $1 = toml-Inhalt
  printf '%s\n' "$1" | LC_ALL=C sed -n 's/^public_url = "\(.*\)"[[:space:]]*$/\1/p' | sed -n '1p'
}

toml_set_section_line() { # stdin: toml, $1 section (ohne Klammern), $2 key, $3 value (bereits inkl. Quotes soweit nötig)
  awk -v sec="[$1]" -v key="$2" -v val="$3" '
    $0 == sec { insec = 1; print; next }
    /^\[/ { insec = 0 }
    insec && index($0, key " = ") == 1 { print key " = " val; next }
    { print }'
}

write_ct_file() { # $1 = Zielpfad im CT, Inhalt via stdin
  pct exec "$CTID" -- tee "$1" >/dev/null
}

# ── Version ─────────────────────────────────────────────────────────────────
resolve_target_version() {
  if [[ -n "$OPT_VERSION" ]]; then
    printf '%s' "${OPT_VERSION#v}"
    return 0
  fi
  local json tag
  json=$(curl -fsSL --max-time 20 "$RELEASES_URL" 2>/dev/null || true)
  tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  tag="${tag#v}"
  if [[ "$tag" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?(-[A-Za-z0-9.]+)?$ ]]; then
    printf '%s' "$tag"
  else
    printf '%s' "$FALLBACK_VERSION"
  fi
}

# ── In-Container-Setup ──────────────────────────────────────────────────────
install_docker_inner() {
  CURRENT_STAGE="Docker-Installation"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive
APP_DIR="$1"

apt_retry() {
  local n
  for n in 1 2 3 4 5; do
    if apt-get -o Acquire::Retries=3 "$@"; then return 0; fi
    echo "apt-get $* fehlgeschlagen (Versuch ${n}/5, evtl. apt-Lock) – warte 10 s" >&2
    sleep 10
  done
  return 1
}

echo ">>> Paketliste aktualisieren"
apt_retry update -qq
apt_retry install -y -qq ca-certificates curl gnupg

if ! command -v docker >/dev/null 2>&1; then
  echo ">>> Docker CE aus dem offiziellen Debian-Repo installieren"
  mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL --retry 3 --retry-delay 2 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  arch="$(dpkg --print-architecture)"
  # shellcheck disable=SC1091
  . /etc/os-release
  codename="${VERSION_CODENAME:-trixie}"
  echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${codename} stable" > /etc/apt/sources.list.d/docker.list
  apt_retry update -qq
  apt_retry install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
else
  echo ">>> Docker bereits vorhanden: $(docker --version 2>/dev/null || echo unbekannt)"
fi

dpkg -s docker-ce >/dev/null 2>&1 || { echo "docker-ce ist nach der Installation nicht registriert." >&2; exit 1; }
apt-get check >/dev/null
command -v docker >/dev/null 2>&1 || { echo "docker-Binary fehlt nach der Installation." >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "docker compose Plugin fehlt." >&2; exit 1; }

echo ">>> Docker-Daemon aktivieren/starten"
systemctl enable docker >/dev/null 2>&1 || true
systemctl start docker >/dev/null 2>&1 || true
ok=0
for i in $(seq 1 30); do
  if docker info >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
[ "$ok" -eq 1 ] || { echo "Docker-Daemon antwortet nicht (systemctl status docker / journalctl -u docker)." >&2; exit 1; }

mkdir -p "$APP_DIR" "$APP_DIR/seaweedfs"
timedatectl set-timezone Europe/Berlin >/dev/null 2>&1 || true
echo ">>> Docker bereit: $(docker --version 2>/dev/null), $(docker compose version 2>/dev/null)"
SCRIPT
}

compose_pull_inner() {
  CURRENT_STAGE="Images ziehen"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
APP_DIR="$1"
cd "$APP_DIR"
echo ">>> Compose-Datei prüfen (docker compose config -q)"
docker compose config -q || { echo "docker compose config meldet Fehler (docker-compose.yml/.env prüfen)." >&2; exit 1; }
echo ">>> Images ziehen (docker compose pull – OpenPencil Cloud, PostgreSQL, SeaweedFS, Mailpit, aws-cli; kann einige Minuten dauern)"
pulled=0
for n in 1 2 3; do
  if docker compose pull; then pulled=1; break; fi
  echo "docker compose pull fehlgeschlagen (Versuch ${n}/3) – warte 10 s" >&2
  sleep 10
done
[ "$pulled" -eq 1 ] || { echo "docker compose pull fehlgeschlagen – Images nicht erreichbar (GHCR/Docker Hub)." >&2; exit 1; }
echo ">>> Images bereit"
SCRIPT
}

setup_systemd_inner() {
  CURRENT_STAGE="systemd-Unit"
  local unit_content
  unit_content=$(unit_template)
  write_ct_file "/etc/systemd/system/${SERVICE_NAME}.service" <<< "$unit_content"
  ct_run <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
chmod 644 /etc/systemd/system/openpencil.service
systemctl daemon-reload
systemctl enable openpencil >/dev/null 2>&1 || true
systemctl restart openpencil
SCRIPT
}

ensure_tls_inner() {
  CURRENT_STAGE="TLS-Zertifikat"
  ct_run "$APP_DIR" "$CT_IP" "$APP_SLUG" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
APP_DIR="$1"; IP="$2"; SLUG="$3"
dir="$APP_DIR/tls"
mkdir -p "$dir"
chmod 755 "$dir"
marker="$IP|$SLUG"
if [ -s "$dir/server.crt" ] && [ -s "$dir/server.key" ] && [ -s "$dir/ca.crt" ] && [ "$(cat "$dir/.marker" 2>/dev/null || true)" = "$marker" ]; then
  chmod 644 "$dir/ca.crt" "$dir/server.crt" "$dir/server.key" "$dir/.marker"
  echo ">>> TLS-Zertifikat unverändert (${marker})"
else
  cd "$dir"
  rm -f ca.key ca.srl server.csr ext.cnf
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 3650 \
    -subj "/CN=OpenPencil Local CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1
  openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=${IP}" >/dev/null 2>&1
  printf 'subjectAltName=IP:%s,DNS:%s\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' "$IP" "$SLUG" > ext.cnf
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 3650 -extfile ext.cnf >/dev/null 2>&1
  rm -f ca.key ca.srl server.csr ext.cnf
  printf '%s\n' "$marker" > .marker
  chmod 644 ca.crt server.crt server.key .marker
  echo ">>> TLS-Zertifikat für ${IP} erzeugt (CA: ${dir}/ca.crt)"
fi
SCRIPT
}

install_helpers_inner() {
  CURRENT_STAGE="Helfer-Skripte"
  local admin backup
  admin=$(admin_helper_template)
  backup=$(backup_helper_template)
  pct exec "$CTID" -- mkdir -p /usr/local/bin
  write_ct_file "/usr/local/bin/openpencil-admin" <<< "$admin"
  write_ct_file "/usr/local/bin/openpencil-backup" <<< "$backup"
  pct exec "$CTID" -- chmod 755 /usr/local/bin/openpencil-admin /usr/local/bin/openpencil-backup
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify() {
  CURRENT_STAGE="Verifikation"
  local i active=0 health=0 code="000" root_code="000" manifest_code="000" ok=1
  for (( i = 1; i <= 45; i++ )); do
    if pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      active=1; break
    fi
    sleep 2
  done
  if (( active )); then
    msg_ok "Service ${SERVICE_NAME} ist aktiv"
  else
    msg_err "Service ${SERVICE_NAME} ist NICHT aktiv"
    ok=0
  fi

  # TLS ist selbstsigniert (lokale CA) → curl -k für die Installer-Checks.
  for (( i = 1; i <= 90; i++ )); do
    code=$(curl -ks -o /dev/null -w '%{http_code}' --max-time 10 "https://${CT_IP}${HEALTH_PATH}" 2>/dev/null || true)
    [[ "$code" == "200" ]] && { health=1; break; }
    sleep 2
  done
  if (( health )); then
    msg_ok "Health-Check: https://${CT_IP}${HEALTH_PATH} → HTTP 200"
  else
    msg_err "Health-Check antwortet nach 180 s nicht (letzter HTTP-Code: ${code:-000})."
    ok=0
  fi

  if (( health )); then
    # Browser senden Accept: text/html – ohne diesen Header liefert / den API-404 (Editor-Fallback nur für HTML).
    root_code=$(curl -ksL -H "Accept: text/html" -o /dev/null -w '%{http_code}' --max-time 10 "https://${CT_IP}/" 2>/dev/null || true)
    case "$root_code" in
      200) msg_ok "Oberfläche: https://${CT_IP}/ → HTTP 200" ;;
      *) msg_err "Oberfläche antwortet mit HTTP ${root_code:-000} (erwartet 200)."; ok=0 ;;
    esac
    manifest_code=$(curl -ksL -o /dev/null -w '%{http_code}' --max-time 10 "https://${CT_IP}/manifest.webmanifest" 2>/dev/null || true)
    if [[ "$manifest_code" == "200" ]]; then
      msg_ok "PWA-Manifest: https://${CT_IP}/manifest.webmanifest → HTTP 200"
    else
      msg_warn "PWA-Manifest antwortet mit HTTP ${manifest_code:-000} – evtl. Upstream-Änderung, Oberfläche trotzdem prüfen."
    fi
    s3_code=$(curl -ks -o /dev/null -w '%{http_code}' --max-time 10 "https://${CT_IP}:${S3_PORT}/" 2>/dev/null || true)
    case "$s3_code" in
      403|200) msg_ok "S3-Endpoint: https://${CT_IP}:${S3_PORT}/ → HTTP ${s3_code} (ohne Signatur erwartet)" ;;
      *) msg_warn "S3-Endpoint antwortet mit HTTP ${s3_code:-000} (erwartet 403 ohne Signatur) – Uploads prüfen." ;;
    esac
  fi

  if (( ! ok )); then
    msg_info "---- Diagnose ----"
    pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l || true
    pct exec "$CTID" -- bash -c 'cd /opt/openpencil 2>/dev/null && docker compose ps -a && docker compose logs --tail 60' || true
    msg_err "Installation unvollständig – siehe Ausgabe oben."
    exit 1
  fi
}

# ── Summary ─────────────────────────────────────────────────────────────────
summary() {
  local cfg cores mem rootfs size st
  cfg=$(pct config "$CTID" 2>/dev/null || true)
  cores=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^cores:/ { print $2; exit }')
  mem=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^memory:/ { print $2; exit }')
  rootfs=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^rootfs:/ { print $2; exit }')
  size=$(printf '%s' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p')
  st=${rootfs%%:*}

  printf '\n'
  msg_ok "${APP_NAME} wurde erfolgreich installiert."
  printf '  URL       : %s%s/%s\n' "$GN" "${PUBLIC_URL:-https://${CT_IP}}" "$CL"
  printf '  Mailfänger: http://%s:%s/  (Mailpit – Verifikationsmails, kein Login)\n' "$CT_IP" "$MAILPIT_PORT"
  printf '  S3-Speicher: https://%s:%s  (SeaweedFS über Caddy, für Browser-Uploads; nur LAN)\n' "$CT_IP" "$S3_PORT"
  printf '  TLS       : selbstsigniert (CA: %s/tls/ca.crt) – im Browser einmal für Port %s und %s\n' "$APP_DIR" "$HTTPS_PORT" "$S3_PORT"
  printf '              die Zertifikatswarnung akzeptieren oder die CA importieren (dann auch PWA-Install)\n'
  printf '  Version   : %s (Image ghcr.io/open-pencil/cloud:%s, Upstream %s)\n' "$TARGET_VERSION" "$TARGET_VERSION" "$UPSTREAM_URL"
  printf '  Freigabe  : enrollment=%s, local_editor=on (Editor ohne Konto nutzbar)\n' "$ENROLLMENT"
  if [[ -n "$SMTP_HOST" ]]; then
    printf '  E-Mail    : eigener SMTP %s:%s (Absender %s)\n' "$SMTP_HOST" "$SMTP_PORT" "$SMTP_FROM"
  else
    printf '  E-Mail    : Mailpit (Mails werden nur lokal gefangen – für echten Versand SMTP konfigurieren)\n'
  fi
  printf '  Hostname  : %s\n' "$APP_SLUG"
  printf '  CTID      : %s\n' "$CTID"
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s Disk' "${cores:-$CPU}" "${mem:-$RAM}" "${size:-${DISK}G}"
  [[ -n "$st" ]] && printf ' (%s)' "$st"
  printf '\n'
  if [[ -n "$CT_PASSWORD" ]]; then
    printf '  Root-PW   : %s (wird im Klartext angezeigt – danach ändern!)\n' "$CT_PASSWORD"
  fi
  printf '  Update    : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --update --id %s\n' "$RAW_URL" "$CTID"
  printf '  Status    : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --status --id %s\n' "$RAW_URL" "$CTID"
  printf '  Entfernen : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --uninstall --id %s --yes\n' "$RAW_URL" "$CTID"
  printf '  Konsole   : pct enter %s\n' "$CTID"
  printf '\n'
  printf '%sErstes Konto:%s Im Browser unter der URL registrieren, den Bestätigungslink über den\n' "$YW" "$CL"
  printf '  Mailfänger öffnen/anklicken, dann auf dem Proxmox-Host:\n'
  if [[ "$ENROLLMENT" == "approval" ]]; then
    printf '    pct exec %s -- /usr/local/bin/openpencil-admin approve DEINE@MAIL.DE   # Konto freigeben\n' "$CTID"
    printf '    pct exec %s -- /usr/local/bin/openpencil-admin grant DEINE@MAIL.DE     # nach dem ersten Login: Deployment-Admin\n' "$CTID"
  else
    printf '    pct exec %s -- /usr/local/bin/openpencil-admin grant DEINE@MAIL.DE     # nach Registrierung/Login: Deployment-Admin\n' "$CTID"
  fi
  if [[ -z "$SMTP_HOST" ]]; then
    printf '\n%sHinweis:%s Ohne eigenen SMTP landen Einladungs- und Bestätigungsmails nur im Mailpit\n' "$YW" "$CL"
    printf '  (http://%s:%s/). Für echten Versand SMTP konfigurieren:\n' "$CT_IP" "$MAILPIT_PORT"
    printf '  bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --update --id %s \\\n' "$RAW_URL" "$CTID"
    printf '    --smtp-host smtp.example.de --smtp-port 587 --smtp-user USER --smtp-password PW \\\n'
    printf '    --smtp-from "OpenPencil <design@example.de>"\n'
  fi
}

# ── Update ──────────────────────────────────────────────────────────────────
resolve_existing_ctid() {
  [[ -n "$CTID" ]] && return 0
  local id
  id=$(find_ct_by_hostname)
  if [[ -n "$id" ]]; then
    CTID="$id"
    msg_info "Container ${CTID} (${APP_SLUG}) automatisch gefunden"
    return 0
  fi
  if (( NON_INTERACTIVE )); then
    die "Kein Container für '${APP_SLUG}' gefunden – --id <CTID> setzen."
  fi
  local input=""
  printf 'Container-ID der bestehenden Installation: '
  read -r input || true
  [[ -n "$input" ]] || die "Keine Container-ID angegeben."
  CTID="$input"
}

update_script() {
  CURRENT_STAGE="Update"
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  if ! container_running; then
    msg_info "Starte gestoppten Container ${CTID}"
    pct start "$CTID"
  fi
  wait_for_container

  local env_raw
  env_raw=$(pct exec "$CTID" -- cat "$APP_DIR/.env" 2>/dev/null || true)
  [[ -n "$env_raw" ]] || die "Keine OpenPencil-Installation in CT ${CTID} (${APP_DIR}/.env fehlt)."
  ENV_CONTENT="$env_raw"

  local current_ver new_ver
  current_ver=$(env_get OPENPENCIL_CLOUD_VERSION)
  [[ -n "$current_ver" ]] || current_ver="unbekannt"
  new_ver=$(resolve_target_version)
  [[ -n "$new_ver" ]] || new_ver="$FALLBACK_VERSION"
  msg_info "Version: ${current_ver} → ${new_ver}"

  # Secrets aus .env erhalten; nur fehlende ergänzen
  DB_PASSWORD=$(env_get POSTGRES_PASSWORD)
  [[ -n "$DB_PASSWORD" ]] || { DB_PASSWORD=$(gen_secret 28); env_set POSTGRES_PASSWORD "$DB_PASSWORD"; }
  BETTER_AUTH_SECRET=$(env_get BETTER_AUTH_SECRET)
  [[ -n "$BETTER_AUTH_SECRET" ]] || { BETTER_AUTH_SECRET=$(openssl rand -hex 32); env_set BETTER_AUTH_SECRET "$BETTER_AUTH_SECRET"; }
  S3_ACCESS_KEY_ID=$(env_get S3_ACCESS_KEY_ID)
  [[ -n "$S3_ACCESS_KEY_ID" ]] || { S3_ACCESS_KEY_ID="op$(gen_secret 16)"; env_set S3_ACCESS_KEY_ID "$S3_ACCESS_KEY_ID"; }
  S3_SECRET_ACCESS_KEY=$(env_get S3_SECRET_ACCESS_KEY)
  [[ -n "$S3_SECRET_ACCESS_KEY" ]] || { S3_SECRET_ACCESS_KEY=$(gen_secret 40); env_set S3_SECRET_ACCESS_KEY "$S3_SECRET_ACCESS_KEY"; }

  # Public URL: TOML ist maßgeblich; IP-Wechsel bei IP-basierter URL nachziehen
  local toml_raw new_public_url
  toml_raw=$(pct exec "$CTID" -- cat "$APP_DIR/openpencil-cloud.toml" 2>/dev/null || true)
  new_public_url=$(toml_get_public_url "$toml_raw")
  if [[ -z "$new_public_url" ]]; then
    new_public_url=$(env_get OPENPENCIL_PUBLIC_URL)
  fi
  if [[ -n "$OPT_PUBLIC_URL" ]]; then
    new_public_url="${OPT_PUBLIC_URL%/}"
  elif [[ -z "$new_public_url" ]]; then
    new_public_url="https://${CT_IP}"
  elif [[ "$new_public_url" =~ ^https?://[0-9.]+(:${APP_PORT})?$ ]]; then
    new_public_url="https://${CT_IP}"
  fi
  PUBLIC_URL="$new_public_url"
  S3_ENDPOINT="https://${CT_IP}:${S3_PORT}"

  # Enrollment + SMTP: bestehende Werte aus .env, Optionen überschreiben
  ENROLLMENT=$(env_get OPENPENCIL_ENROLLMENT)
  [[ -n "$ENROLLMENT" ]] || ENROLLMENT="approval"
  SMTP_HOST=$(env_get OPENPENCIL_SMTP_HOST)
  SMTP_PORT=$(env_get OPENPENCIL_SMTP_PORT)
  [[ -n "$SMTP_PORT" ]] || SMTP_PORT="587"
  SMTP_FROM=$(env_get OPENPENCIL_SMTP_FROM)
  SMTP_SECURE=$(env_get OPENPENCIL_SMTP_SECURE)
  [[ -n "$SMTP_SECURE" ]] || SMTP_SECURE="false"
  SMTP_USER=$(env_get OPENPENCIL_CLOUD_SMTP_USER)
  SMTP_PASSWORD=$(env_get OPENPENCIL_CLOUD_SMTP_PASSWORD)

  local enrol_given=0 smtp_given=0
  if [[ -n "$OPT_ENROLLMENT" ]]; then ENROLLMENT="$OPT_ENROLLMENT"; enrol_given=1; fi
  if smtp_opts_given; then smtp_given=1; fi
  [[ -n "$OPT_SMTP_HOST" ]] && SMTP_HOST="$OPT_SMTP_HOST"
  [[ -n "$OPT_SMTP_PORT" ]] && SMTP_PORT="$OPT_SMTP_PORT"
  [[ -n "$OPT_SMTP_USER" ]] && SMTP_USER="$OPT_SMTP_USER"
  [[ -n "$OPT_SMTP_PASSWORD" ]] && SMTP_PASSWORD="$OPT_SMTP_PASSWORD"
  [[ -n "$OPT_SMTP_FROM" ]] && SMTP_FROM="$OPT_SMTP_FROM"
  [[ -n "$OPT_SMTP_SECURE" ]] && SMTP_SECURE="$OPT_SMTP_SECURE"
  case "$SMTP_SECURE" in 1) SMTP_SECURE="true" ;; 0) SMTP_SECURE="false" ;; esac

  if (( smtp_given )); then
    [[ -n "$SMTP_HOST" ]] || die "SMTP-Optionen brauchen einen --smtp-host (vorhandener Wert fehlt)."
    [[ -n "$SMTP_FROM" ]] || die "SMTP-Optionen brauchen einen --smtp-from (vorhandener Wert fehlt)."
  fi

  env_set OPENPENCIL_INSTALLER_VERSION "$INSTALLER_VERSION"
  env_set OPENPENCIL_CLOUD_VERSION "$new_ver"
  env_set OPENPENCIL_ENROLLMENT "$ENROLLMENT"
  env_set OPENPENCIL_PUBLIC_URL "$PUBLIC_URL"
  env_set OPENPENCIL_SMTP_HOST "$SMTP_HOST"
  env_set OPENPENCIL_SMTP_PORT "$SMTP_PORT"
  env_set OPENPENCIL_SMTP_FROM "$SMTP_FROM"
  env_set OPENPENCIL_SMTP_SECURE "$SMTP_SECURE"
  env_set OPENPENCIL_CLOUD_SMTP_USER "$SMTP_USER"
  env_set OPENPENCIL_CLOUD_SMTP_PASSWORD "$SMTP_PASSWORD"
  TARGET_VERSION="$new_ver"

  # Backup der alten Dateien
  pct exec "$CTID" -- cp -p "$APP_DIR/docker-compose.yml" "$APP_DIR/docker-compose.yml.bak" 2>/dev/null || true
  pct exec "$CTID" -- cp -p "$APP_DIR/.env" "$APP_DIR/.env.bak" 2>/dev/null || true
  pct exec "$CTID" -- cp -p "$APP_DIR/openpencil-cloud.toml" "$APP_DIR/openpencil-cloud.toml.bak" 2>/dev/null || true

  pct exec "$CTID" -- mkdir -p "$APP_DIR/seaweedfs"
  write_ct_file "$APP_DIR/docker-compose.yml" <<< "$(compose_template)"
  write_ct_file "$APP_DIR/Caddyfile" <<< "$(caddyfile_template)"
  write_ct_file "$APP_DIR/.env" <<< "$ENV_CONTENT"
  pct exec "$CTID" -- chmod 600 "$APP_DIR/.env"
  write_ct_file "$APP_DIR/seaweedfs/s3.json" <<< "$(render_s3)"
  write_smtp_env

  if [[ -z "$toml_raw" ]]; then
    msg_info "Keine openpencil-cloud.toml gefunden – erzeuge sie neu."
    write_ct_file "$APP_DIR/openpencil-cloud.toml" <<< "$(render_toml "$PUBLIC_URL" "$S3_ENDPOINT" "$ENROLLMENT" "$(effective_email_from)" "$(effective_smtp_host)" "$(effective_smtp_port)" "$(effective_smtp_secure)")"
  else
    local toml_new
    # IP-Wechsel / Umstieg auf HTTPS nachziehen: public_url (https://<ip> oder alte
    # http://<ip>:8787-Form) und S3-Endpoint (https://<ip>:8333 oder alte http-Form).
    toml_new=$(printf '%s\n' "$toml_raw" | LC_ALL=C sed -E \
      -e "s#^public_url = \"https?://[0-9.]+(:${APP_PORT})?\"#public_url = \"https://${CT_IP}\"#" \
      -e "s#^endpoint = \"https?://[0-9.]+:${S3_PORT}\"#endpoint = \"https://${CT_IP}:${S3_PORT}\"#")
    if [[ -n "$OPT_PUBLIC_URL" ]]; then
      toml_new=$(printf '%s\n' "$toml_new" | toml_set_section_line deployment public_url "\"${PUBLIC_URL}\"")
    fi
    if (( enrol_given )); then
      toml_new=$(printf '%s\n' "$toml_new" | toml_set_section_line authentication.enrollment mode "\"${ENROLLMENT}\"")
    fi
    if (( smtp_given )); then
      toml_new=$(printf '%s\n' "$toml_new" | toml_set_section_line email from "\"$(effective_email_from)\"")
      toml_new=$(printf '%s\n' "$toml_new" | toml_set_section_line email.smtp host "\"$(effective_smtp_host)\"")
      toml_new=$(printf '%s\n' "$toml_new" | toml_set_section_line email.smtp port "$(effective_smtp_port)")
      toml_new=$(printf '%s\n' "$toml_new" | toml_set_section_line email.smtp secure "$(effective_smtp_secure)")
    fi
    if [[ "$toml_new" != "$toml_raw" ]]; then
      write_ct_file "$APP_DIR/openpencil-cloud.toml" <<< "$toml_new"
      msg_info "openpencil-cloud.toml angepasst (URLs/Enrollment/SMTP); eigene Anpassungen erhalten."
    else
      msg_ok "Konfiguration erhalten (keine TOML-Änderungen nötig)"
    fi
  fi

  install_helpers_inner
  ensure_tls_inner
  compose_pull_inner
  setup_systemd_inner
  verify
  summary
  msg_ok "Update abgeschlossen."
}

# ── Status ──────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  resolve_existing_ctid
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  local state="stopped" svc="inactive" code="000" ver="unbekannt" ip="" env_raw="" enrol="?"
  local pub=""
  container_running && state="running"
  if [[ "$state" == "running" ]]; then
    pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && svc="active" || true
    ip=$(get_ct_ip "$CTID")
    if [[ -n "$ip" ]]; then
      code=$(curl -ks -o /dev/null -w '%{http_code}' --max-time 10 "https://${ip}${HEALTH_PATH}" 2>/dev/null || true)
      [[ -n "$code" ]] || code="000"
    fi
    env_raw=$(pct exec "$CTID" -- cat "$APP_DIR/.env" 2>/dev/null || true)
    if [[ -n "$env_raw" ]]; then
      ENV_CONTENT="$env_raw"
      ver=$(env_get OPENPENCIL_CLOUD_VERSION); [[ -n "$ver" ]] || ver="unbekannt"
      enrol=$(env_get OPENPENCIL_ENROLLMENT); [[ -n "$enrol" ]] || enrol="?"
      pub=$(env_get OPENPENCIL_PUBLIC_URL)
    fi
  fi

  printf '  Container : %s (%s)\n' "$CTID" "$APP_SLUG"
  printf '  Zustand   : %s\n' "$state"
  printf '  Service   : %s (%s)\n' "$svc" "$SERVICE_NAME"
  printf '  IP        : %s\n' "${ip:-<keine>}"
  printf '  HTTP      : %s → https://%s%s\n' "$code" "${ip:-<ip>}" "$HEALTH_PATH"
  printf '  Version   : %s\n' "$ver"
  printf '  URL       : %s\n' "${pub:-https://${ip:-<ip>}}"
  printf '  Freigabe  : enrollment=%s | Mailpit: http://%s:%s/\n' "$enrol" "${ip:-<ip>}" "$MAILPIT_PORT"
  [[ "$state" == "running" && "$svc" == "active" && "$code" == "200" ]] || exit 1
}

# ── Uninstall ───────────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Uninstall"
  resolve_existing_ctid
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  if (( ! ASSUME_YES )); then
    if (( NON_INTERACTIVE )); then
      die "Uninstall im non-interactive Modus benötigt --yes."
    fi
    local answer=""
    printf 'Container %s (%s) inkl. Datenbank- und Storage-Volumes wirklich löschen? [j/N]: ' "$CTID" "$APP_NAME"
    read -r answer || true
    [[ "$answer" =~ ^[jJyY]$ ]] || { msg_info "Abgebrochen."; exit 0; }
  fi
  if container_running; then
    ct_stop_hard || exit 1
  fi
  pct destroy "$CTID" --purge
  msg_ok "Container ${CTID} (${APP_NAME}) entfernt."
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <Prompt> <Default> <Zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if (( NON_INTERACTIVE )); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || true
  else
    read -erp "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}
ask_yes_no() { # <Prompt> <Default y|n>
  local prompt=$1 default=${2:-n} answer=""
  if (( NON_INTERACTIVE )); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer || true
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}
ask_password() { # <Prompt> <Zielvariable> (verdeckt, leer = generieren)
  local prompt=$1 __var=$2 a="" b=""
  if (( NON_INTERACTIVE )); then
    printf -v "$__var" ''
    return
  fi
  while true; do
    read -rs -p "${prompt} (leer = generieren): " a || true; echo
    if [[ -z "$a" ]]; then
      printf -v "$__var" ''
      return
    fi
    read -rs -p "  Wiederholen: " b || true; echo
    if [[ "$a" != "$b" ]]; then
      msg_err "Eingaben stimmen nicht überein – bitte erneut."
      continue
    fi
    printf -v "$__var" '%s' "$a"
    return
  done
}

interactive_prompts() {
  (( NON_INTERACTIVE )) && return 0
  local input
  while true; do
    ask "Container-ID" "$CTID" input
    if ! validate_id_format "$input"; then continue; fi
    if ct_exists "$input" || qm_exists "$input"; then
      msg_err "ID $input ist bereits belegt."
      continue
    fi
    CTID="$input"
    break
  done
  ask "CPU-Kerne" "$CPU" CPU
  ask "RAM in MB" "$RAM" RAM
  ask "Disk in GB" "$DISK" DISK
  if ask_yes_no "Unprivileged Container (empfohlen)?" y; then UNPRIV=1; else UNPRIV=0; msg_warn "Privileged Container – mehr Host-Angriffsfläche."; fi
  ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
  if [[ -n "$STATIC_IP" ]]; then ask "Gateway" "$GATEWAY" GATEWAY; fi
  ask_password "Root-Passwort für den Container" CT_PASSWORD
  ask "Konto-Freigabe (approval = Admin gibt frei, open, closed)" "$ENROLLMENT" ENROLLMENT
  # Validierung der interaktiv geänderten Werte über OPT_*-Variablen
  OPT_ID="$CTID"; OPT_CORES="$CPU"; OPT_MEMORY="$RAM"; OPT_DISK="$DISK"
  OPT_UNPRIV="$UNPRIV"; OPT_IP="$STATIC_IP"; OPT_GATEWAY="$GATEWAY"
  OPT_CT_PASSWORD="$CT_PASSWORD"; OPT_ENROLLMENT="$ENROLLMENT"
  CTID=""
  apply_runtime_defaults
  validate_options install || exit 1
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  require_root
  require_pve
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  exec > >(tee "$LOG_FILE") 2>&1
  if (( DEBUG )); then set -x; fi
  TMP_DIR=$(mktemp -d)
  trap cleanup EXIT
  trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
  apply_runtime_defaults
  msg_info "${APP_NAME}-Installer ${INSTALLER_VERSION} (Log: ${LOG_FILE})"

  case "$ACTION" in
    status)
      validate_options update || exit 1
      status_script
      exit 0
      ;;
    uninstall)
      validate_options update || exit 1
      uninstall_script
      exit 0
      ;;
    update)
      validate_options update || exit 1
      resolve_existing_ctid
      validate_id_format "$CTID" || exit 1
      update_script
      exit 0
      ;;
  esac

  # Installations-Pfad: bestehenden eigenen CT finden oder neue ID wählen
  if [[ -n "$CTID" ]]; then
    validate_id_format "$CTID" || exit 1
    if ct_exists "$CTID" || qm_exists "$CTID"; then
      if ct_exists "$CTID" && [[ "$(pct_hostname "$CTID")" == "$APP_SLUG" ]]; then
        : # eigener CT → unten behandelt
      else
        die "ID ${CTID} ist bereits belegt (CT/VM) – bitte andere --id wählen."
      fi
    fi
  else
    local existing
    existing=$(find_ct_by_hostname)
    if [[ -n "$existing" ]]; then
      CTID="$existing"
      msg_info "Bestehende Installations-Container ${CTID} (${APP_SLUG}) gefunden"
    else
      CTID=$(next_free_id)
    fi
  fi

  if ct_exists "$CTID"; then
    if (( FORCE )); then
      if (( ! ASSUME_YES )) && (( ! NON_INTERACTIVE )); then
        ask_yes_no "Container ${CTID} inkl. Daten löschen und neu installieren?" n || { msg_info "Abgebrochen."; exit 0; }
      elif (( NON_INTERACTIVE && ! ASSUME_YES )); then
        die "--force im non-interactive Modus benötigt --yes."
      fi
      local forced_id="$CTID"
      ct_stop_hard || exit 1
      pct destroy "$CTID" --purge
      msg_ok "Alter Container ${forced_id} entfernt – Neuinstallation folgt."
      CTID="$forced_id"
    else
      msg_warn "Container ${CTID} existiert bereits."
      if (( NON_INTERACTIVE )) || ask_yes_no "Update von ${APP_NAME} in ${CTID} durchführen?" y; then
        validate_options update || exit 1
        update_script
        exit 0
      fi
      msg_info "Kein Update gewünscht – beende."
      exit 0
    fi
  fi

  interactive_prompts
  validate_options install || exit 1
  CT_PASSWORD="${CT_PASSWORD:-$(gen_secret 18)}"
  DB_PASSWORD=$(gen_secret 28)
  BETTER_AUTH_SECRET=$(openssl rand -hex 32)
  S3_ACCESS_KEY_ID="op$(gen_secret 16)"
  S3_SECRET_ACCESS_KEY=$(gen_secret 40)
  TARGET_VERSION=$(resolve_target_version)
  [[ -n "$TARGET_VERSION" ]] || TARGET_VERSION="$FALLBACK_VERSION"
  msg_info "App-Version: ${TARGET_VERSION}"

  select_storage
  select_template
  create_container
  wait_for_container

  PUBLIC_URL="${OPT_PUBLIC_URL:-https://${CT_IP}}"
  PUBLIC_URL="${PUBLIC_URL%/}"
  S3_ENDPOINT="https://${CT_IP}:${S3_PORT}"

  install_docker_inner
  ensure_tls_inner

  msg_info "Schreibe Compose-Stack, Konfiguration und Helfer nach ${APP_DIR}"
  pct exec "$CTID" -- mkdir -p "$APP_DIR/seaweedfs"
  write_ct_file "$APP_DIR/docker-compose.yml" <<< "$(compose_template)"
  write_ct_file "$APP_DIR/Caddyfile" <<< "$(caddyfile_template)"
  write_ct_file "$APP_DIR/openpencil-cloud.toml" <<< "$(render_toml "$PUBLIC_URL" "$S3_ENDPOINT" "$ENROLLMENT" "$(effective_email_from)" "$(effective_smtp_host)" "$(effective_smtp_port)" "$(effective_smtp_secure)")"
  write_ct_file "$APP_DIR/seaweedfs/s3.json" <<< "$(render_s3)"
  build_fresh_env
  write_ct_file "$APP_DIR/.env" <<< "$ENV_CONTENT"
  pct exec "$CTID" -- chmod 600 "$APP_DIR/.env"
  write_smtp_env

  install_helpers_inner
  compose_pull_inner
  setup_systemd_inner
  verify
  summary
}

main "$@"
