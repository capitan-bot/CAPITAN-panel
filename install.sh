#!/usr/bin/env bash
# Install only this repository's verified release. GPL-3.0; upstream licenses remain.
set -Eeuo pipefail

DEST_DIR=/opt/vpn-ui
BINARY=$DEST_DIR/vpn-ui-amd64
DB=$DEST_DIR/vpn-ui.db
MARKER=$DEST_DIR/custom-install.json
ENV_FILE=$DEST_DIR/panel.env
LOGIN_FILE=$DEST_DIR/first-login.txt
BACKUP_ROOT=/var/backups/vpn-panel
UNIT_DIR=/etc/systemd/system
MENU=/usr/bin/vpn-ui
REPO=
REQUESTED_TAG=latest
RELEASE_TAG=
UNIT=vpn-ui
MODE=install
DRY_RUN=0
TMP_DIR=
BACKUP_DIR=
ROLLBACK_ARMED=0
WAS_ACTIVE=0
WAS_ENABLED=0
NEW_INSTALL=0
HAD_READY_INSTALL=0
HEALTH_URL=

say() { printf '%s\n' "$*"; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Custom VPN panel installer

Usage:
  sudo bash install.sh --repo OWNER/REPO [--version v0.1.0] [--dry-run]

Options:
  --repo OWNER/REPO   Your public GitHub repository, with a completed release.
  --version TAG      A release such as v0.1.0. Default: latest stable release.
  --dry-run          Print the plan; no downloads, writes, or root access.
  -h, --help         Print this help.

Supported: Linux amd64, Ubuntu 24.04 or Debian 12, systemd.
Installs /opt/vpn-ui/vpn-ui-amd64 and the vpn-ui service. Fresh installs use
random credentials and HTTPS with a self-signed certificate. Existing installs
are updated only if their ownership record names the same GitHub repository.
Updates stop the service, back up its files and database, and roll back those
files if startup fails. Host package/kernel/network changes are not rolled back.
This script does not open firewall ports or provision VPN backends; select the
required protocols on the panel's Cores page.
EOF
}

valid_repo() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] &&
        [[ "$1" != */. && "$1" != */.. ]]
}

valid_tag() {
    [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9][A-Za-z0-9.-]*)?$ ]]
}

parse_args() {
    while (( $# )); do
        case "$1" in
            --repo) [[ $# -ge 2 ]] || die "--repo needs OWNER/REPO"; REPO=$2; shift ;;
            --version) [[ $# -ge 2 ]] || die "--version needs a tag"; REQUESTED_TAG=$2; shift ;;
            --dry-run) DRY_RUN=1 ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option: $1 (use --help)" ;;
        esac
        shift
    done
    valid_repo "$REPO" || die "Set --repo to your public GitHub OWNER/REPO."
    [[ "$REQUESTED_TAG" == latest ]] || valid_tag "$REQUESTED_TAG" ||
        die "Use a version such as v0.1.0."
}

check_host() {
    [[ $EUID -eq 0 ]] || die "Run this installer with sudo or as root."
    [[ "$(uname -s)" == Linux ]] || die "This release needs Linux."
    [[ "$(uname -m)" == x86_64 ]] || die "This release is amd64 only; ARM is not supported."
    [[ -r /etc/os-release ]] || die "Cannot identify this operating system."
    # /etc/os-release belongs to the operating system.
    # shellcheck disable=SC1091
    source /etc/os-release
    case "$ID:${VERSION_ID:-}" in
        ubuntu:24.04|debian:12) ;;
        *) die "Supported hosts are Ubuntu 24.04 and Debian 12." ;;
    esac
    command -v systemctl >/dev/null || die "systemd is required."
    [[ -d /run/systemd/system ]] || die "systemd must be running; a build container is not a VPS."
}

check_foreign_paths() {
    [[ ! -L "$DEST_DIR" && ! -L "$MARKER" ]] || die "Refusing a symlink installation path."
    if [[ ! -f "$MARKER" ]]; then
        if [[ -d "$DEST_DIR" ]] && [[ -n "$(find "$DEST_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
            die "$DEST_DIR already contains an unowned installation. No files were replaced."
        fi
        [[ ! -e "$DEST_DIR" || -d "$DEST_DIR" ]] || die "$DEST_DIR is not a directory."
        [[ ! -e "$MENU" && ! -L "$MENU" ]] || die "$MENU already exists; refusing to replace another panel."
        for path in /usr/local/vpn-ui /etc/vpn-ui; do
            [[ ! -e "$path" ]] || die "$path belongs to an existing VPN-UI installation. Use a clean VPS."
        done
        [[ "$(systemctl show -p LoadState --value vpn-ui.service 2>/dev/null)" == not-found ]] ||
            die "A vpn-ui systemd service already exists; refusing to replace it."
    fi
}

ensure_tools() {
    local missing=0 command_name
    for command_name in curl python3 openssl tar flock timeout sha256sum install; do
        command -v "$command_name" >/dev/null || missing=1
    done
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || missing=1
    if (( missing )); then
        say "Installing required download and validation tools..."
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
            curl ca-certificates python3 openssl tar util-linux coreutils
    fi
}

marker_field() {
    python3 - "$MARKER" "$1" <<'PY'
import json, sys
with open(sys.argv[1]) as stream:
    record = json.load(stream)
if record.get("schema") != 1 or record.get("installer") != "custom-vpn-panel":
    raise SystemExit("Unknown installation ownership record")
value = record.get(sys.argv[2], "")
if not isinstance(value, str) or "\n" in value or "\r" in value:
    raise SystemExit("Malformed installation ownership record")
print(value)
PY
}

run_cli_timeout() {
    local seconds=$1
    shift
    timeout "$seconds" env -u VPNUI_DB_FOLDER -u VPNUI_BIN_FOLDER -u VPNUI_LOG_FOLDER -u VPNUI_DEBUG \
        PANEL_RELEASE_REPO="$REPO" "$BINARY" "$@"
}

run_cli() { run_cli_timeout 60 "$@"; }
ping_panel() { run_cli_timeout 5 ctl ping; }
cli_field() { run_cli info --get "$1"; }

identify_install() {
    if [[ ! -f "$MARKER" ]]; then
        NEW_INSTALL=1
        MODE=install
        return
    fi
    [[ "$(stat -c '%u' "$MARKER")" == 0 ]] || die "The ownership record must belong to root."
    local owner state exec_start environment environment_files
    owner="$(marker_field repository)"
    [[ "${owner,,}" == "${REPO,,}" ]] || die "This installation belongs to $owner, not $REPO."
    state="$(marker_field state)"
    MODE=repair
    if [[ "$state" == ready || "$(marker_field initialized)" == yes ]]; then
        HAD_READY_INSTALL=1
        MODE=update
        [[ -s "$DB" && -x "$BINARY" ]] || die "An established installation is missing its database or binary."
    fi
    # The backup contract is intentionally the default data directory.
    if [[ -f "$DEST_DIR/.env" ]] &&
        grep -Eq '^[[:space:]]*(export[[:space:]]+)?VPNUI_(DB|BIN|LOG)_FOLDER[[:space:]]*=' "$DEST_DIR/.env"; then
        die "Custom data paths in .env need a manual migration/backup before using this installer."
    fi
    if [[ -s "$DB" && -x "$BINARY" ]]; then
        UNIT="$(cli_field systemdUnit)"
    else
        UNIT="$(marker_field unit)"
    fi
    UNIT="${UNIT%.service}"
    [[ "$UNIT" =~ ^[A-Za-z0-9][A-Za-z0-9_.@-]*$ ]] || die "Invalid recorded service name."
    if [[ "$(systemctl show -p LoadState --value "$UNIT.service")" != not-found ]]; then
        exec_start="$(systemctl show -p ExecStart --value "$UNIT.service")"
        [[ "$exec_start" == *"path=$BINARY ;"* || "$exec_start" == *"path=$BINARY;"* ]] ||
            die "$UNIT.service does not execute this panel; refusing to alter it."
        environment="$(systemctl show -p Environment --value "$UNIT.service")"
        [[ "$environment" != *VPNUI_DB_FOLDER=* && "$environment" != *VPNUI_BIN_FOLDER=* ]] ||
            die "A service with custom data paths requires a manual backup."
        environment_files="$(systemctl show -p EnvironmentFiles --value "$UNIT.service")"
        [[ -z "$environment_files" || "$environment_files" == "$ENV_FILE (ignore_errors=yes)" ]] ||
            die "Additional service environment files require a manual data-path review before updating."
    fi
    systemctl is-active --quiet "$UNIT.service" && WAS_ACTIVE=1
    systemctl is-enabled --quiet "$UNIT.service" && WAS_ENABLED=1
    if (( ! WAS_ACTIVE )) && [[ -x "$BINARY" ]] && ping_panel >/dev/null 2>&1; then
        die "The panel is running outside systemd. Stop that process before updating."
    fi
}

download() {
    curl --fail --location --silent --show-error --retry 3 --connect-timeout 15 \
        --max-time 900 --proto '=https' --tlsv1.2 \
        --header 'User-Agent: custom-vpn-panel-installer' "$1" --output "$2"
}

verify_download() {
    local file=$1 sums=$2 name=$3 expected actual
    expected="$(awk -v wanted="$name" '
        $2 == wanted || $2 == "*" wanted { count++; value=$1 }
        END { if (count != 1) exit 1; print value }
    ' "$sums")" || die "Missing or duplicate checksum for $name."
    [[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || die "Invalid SHA256 for $name."
    actual="$(sha256sum "$file")"
    actual="${actual%% *}"
    [[ "${expected,,}" == "$actual" ]] || die "Checksum verification failed for $name."
}

fetch_release() {
    local api asset base
    api="https://api.github.com/repos/$REPO/releases/latest"
    [[ "$REQUESTED_TAG" == latest ]] || api="https://api.github.com/repos/$REPO/releases/tags/$REQUESTED_TAG"
    download "$api" "$TMP_DIR/release.json" ||
        die "Release not found. Finish the GitHub Actions build in your public repository first."
    RELEASE_TAG="$(python3 - "$TMP_DIR/release.json" "$REQUESTED_TAG" <<'PY'
import json, re, sys
release = json.load(open(sys.argv[1]))
tag = release.get("tag_name", "")
if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:[-.][A-Za-z0-9][A-Za-z0-9.-]*)?", tag):
    raise SystemExit("The release tag is invalid")
if release.get("draft") or (sys.argv[2] != "latest" and tag != sys.argv[2]):
    raise SystemExit("The requested published release was not returned")
names = [asset.get("name") for asset in release.get("assets", [])]
for name in (f"vpn-panel-{tag}-linux-amd64", "SHA256SUMS", "build-manifest.json"):
    if names.count(name) != 1:
        raise SystemExit("Release is incomplete: " + name)
print(tag)
PY
    )"
    valid_tag "$RELEASE_TAG" || die "Invalid release version."
    asset="vpn-panel-$RELEASE_TAG-linux-amd64"
    base="https://github.com/$REPO/releases/download/$RELEASE_TAG"
    say "Downloading $REPO $RELEASE_TAG (amd64)..."
    download "$base/SHA256SUMS" "$TMP_DIR/SHA256SUMS"
    download "$base/build-manifest.json" "$TMP_DIR/build-manifest.json"
    download "$base/$asset" "$TMP_DIR/panel"
    verify_download "$TMP_DIR/panel" "$TMP_DIR/SHA256SUMS" "$asset"
    verify_download "$TMP_DIR/build-manifest.json" "$TMP_DIR/SHA256SUMS" build-manifest.json
    python3 - "$TMP_DIR/panel" "$TMP_DIR/build-manifest.json" "$REPO" "$RELEASE_TAG" <<'PY'
import json, struct, sys
with open(sys.argv[1], "rb") as stream:
    header = stream.read(20)
if len(header) != 20 or header[:6] != b"\x7fELF\x02\x01" or struct.unpack("<H", header[18:20])[0] != 62:
    raise SystemExit("Downloaded asset is not an amd64 ELF executable")
manifest = json.load(open(sys.argv[2]))
if (manifest.get("schema") != 1 or manifest.get("repository", "").lower() != sys.argv[3].lower()
        or manifest.get("version") != sys.argv[4] or manifest.get("platform") != "linux/amd64"):
    raise SystemExit("The build manifest does not match this repository/version/platform")
PY
    chmod 0700 "$TMP_DIR/panel"
    [[ "$(timeout 15 "$TMP_DIR/panel" -v)" == "$RELEASE_TAG" ]] ||
        die "The executable's version does not match the release."
    say "Release checksum, platform and version verified."
}

write_marker() {
    local initialized=no
    if (( HAD_READY_INSTALL )) || [[ "$1" == ready ]]; then initialized=yes; fi
    python3 - "$MARKER" "$REPO" "$RELEASE_TAG" "$UNIT" "$1" "$initialized" <<'PY'
import json, os, sys
path, repo, tag, unit, state, initialized = sys.argv[1:]
tmp = path + ".tmp"
with open(tmp, "w") as stream:
    json.dump(dict(schema=1, installer="custom-vpn-panel", repository=repo,
                   version=tag, unit=unit, platform="linux/amd64", state=state,
                   initialized=initialized), stream)
    stream.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY
}

backup_install() {
    install -d -m 0700 "$BACKUP_ROOT" || return 1
    BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")" || return 1
    tar --exclude='./vpn-ui.sock' -C "$DEST_DIR" -cpf "$BACKUP_DIR/installation.tar" . || return 1
    if [[ -f "$UNIT_DIR/$UNIT.service" ]]; then
        cp -pL "$UNIT_DIR/$UNIT.service" "$BACKUP_DIR/unit.service" || return 1
    fi
    if [[ -f "$DROPIN" ]]; then
        cp -pL "$DROPIN" "$BACKUP_DIR/custom-dropin.conf" || return 1
    fi
    if [[ -f "$MENU" ]]; then
        cp -pL "$MENU" "$BACKUP_DIR/menu" || return 1
    fi
    say "Backup saved: $BACKUP_DIR"
}

restore_install() {
    local failed=0
    if ! systemctl stop "$UNIT.service" >/dev/null 2>&1; then
        # Never restore a database underneath a process that may still use it.
        return 1
    fi
    if [[ -x "$BINARY" ]] && ping_panel >/dev/null 2>&1; then
        return 1
    fi
    # Remove new SQLite sidecars before restoring the stopped database snapshot.
    rm -f "$DB-wal" "$DB-shm"
    tar -C "$DEST_DIR" -xpf "$BACKUP_DIR/installation.tar" || failed=1
    if [[ -f "$BACKUP_DIR/unit.service" ]]; then
        cp -p "$BACKUP_DIR/unit.service" "$UNIT_DIR/$UNIT.service" || failed=1
    else
        rm -f "$UNIT_DIR/$UNIT.service"
    fi
    if [[ -f "$BACKUP_DIR/custom-dropin.conf" ]]; then
        cp -p "$BACKUP_DIR/custom-dropin.conf" "$DROPIN" || failed=1
    else
        rm -f "$DROPIN"
    fi
    if [[ -f "$BACKUP_DIR/menu" ]]; then
        cp -p "$BACKUP_DIR/menu" "$MENU" || failed=1
    else
        rm -f "$MENU"
    fi
    systemctl daemon-reload || failed=1
    if (( WAS_ENABLED )); then
        systemctl enable "$UNIT.service" >/dev/null 2>&1 || failed=1
    else
        systemctl disable "$UNIT.service" >/dev/null 2>&1 || true
    fi
    if (( WAS_ACTIVE )); then
        systemctl start "$UNIT.service" || failed=1
        systemctl is-active --quiet "$UNIT.service" || failed=1
    fi
    return "$failed"
}

finish() {
    local status=$?
    trap - EXIT INT TERM
    if (( status != 0 && ROLLBACK_ARMED )); then
        set +e
        if [[ -n "$BACKUP_DIR" && -f "$BACKUP_DIR/installation.tar" ]]; then
            say "Startup/install failed. Restoring the previous panel files and database..."
            if restore_install; then
                say "Previous files restored. Backup: $BACKUP_DIR"
            else
                say "Automatic restore needs attention. Backup: $BACKUP_DIR"
            fi
        else
            systemctl stop "$UNIT.service" >/dev/null 2>&1
            systemctl disable "$UNIT.service" >/dev/null 2>&1
            say "Installation incomplete; files are retained in $DEST_DIR. Re-run the same installer to repair."
        fi
        say "Diagnostics: journalctl -u $UNIT.service. No firewall or kernel rollback was attempted."
    fi
    [[ -z "$TMP_DIR" ]] || rm -rf -- "$TMP_DIR"
    exit "$status"
}

configure_environment() {
    [[ ! -L "$ENV_FILE" && ! -L "$DROPIN" && ! -L "$UNIT_DIR/$UNIT.service.d" ]] ||
        die "Refusing a symlink configuration file."
    python3 - "$ENV_FILE" "$REPO" <<'PY'
import os, re, sys
from pathlib import Path
path, repo = Path(sys.argv[1]), sys.argv[2]
text = path.read_text() if path.exists() else (
    '# Branding settings; restart the service after editing.\n'
    '# PANEL_BRAND_NAME="نام برند شما"\n'
    '# PANEL_BRAND_TAGLINE="مدیریت کاربران و سرویس‌ها"\n'
    '# PANEL_BRAND_ACCENT="#8b5cf6"\n'
    'PANEL_DEFAULT_LANGUAGE=fa-IR\n'
)
if re.search(r"^\s*VPNUI_(?:DB|BIN|LOG)_FOLDER\s*=", text, re.M):
    raise SystemExit("Custom data paths are not supported by this installer")
text = re.sub(r"^PANEL_RELEASE_REPO=.*\n?", "", text, flags=re.M)
path.write_text(text.rstrip() + "\nPANEL_RELEASE_REPO=" + repo + "\n")
os.chmod(path, 0o600)
PY
    install -d -m 0755 "$UNIT_DIR/$UNIT.service.d"
    printf '[Service]\nEnvironmentFile=-%s\nUMask=0077\n' "$ENV_FILE" > "$DROPIN"
    chmod 0644 "$DROPIN"
}

prepare_health_url() {
    local port base ssl listen scheme
    port="$(cli_field port)"
    base="$(cli_field webBasePath)"
    ssl="$(cli_field ssl)"
    listen="$(cli_field listenIP)"
    [[ "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]] || die "Invalid configured web port."
    [[ "$base" == /* && "$base" != *$'\n'* && "$base" != *$'\r'* ]] || die "Invalid configured web path."
    listen="$(python3 - "$listen" <<'PY'
import ipaddress, sys
address = ipaddress.ip_address(sys.argv[1] or "127.0.0.1")
if address.is_unspecified:
    address = ipaddress.ip_address("::1" if address.version == 6 else "127.0.0.1")
print(f"[{address}]" if address.version == 6 else address)
PY
    )"
    scheme=http
    [[ "$ssl" != true ]] || scheme=https
    HEALTH_URL="$scheme://$listen:$port$base"
}

wait_healthy() {
    local n ping_output
    for n in {1..30}; do
        if systemctl is-active --quiet "$UNIT.service"; then
            ping_output="$(ping_panel 2>/dev/null)" || ping_output=
            if [[ "$ping_output" == *"$RELEASE_TAG panel is running"* ]] &&
                curl --noproxy '*' --insecure --silent --fail --max-time 3 "$HEALTH_URL" >/dev/null; then
                return 0
            fi
        fi
        sleep 1
    done
    return 1
}

main() {
    parse_args "$@"
    if (( DRY_RUN )); then
        say "Dry run; no root access, network requests or changes."
        say "Repository: $REPO; version: $REQUESTED_TAG; target: Linux amd64."
        say "Would validate Ubuntu 24.04/Debian 12, systemd and installation ownership."
        say "Would fetch release metadata, the versioned panel asset and SHA256SUMS."
        say "Would verify checksum/ELF/version, stop and back up an owned installation, then install."
        say "Fresh install: random login, self-signed HTTPS, systemd service and local health check."
        say "Updates: preserve login/settings, roll back files/database if the service fails."
        return
    fi
    umask 077
    check_host
    check_foreign_paths
    ensure_tools
    [[ ! -L /run/vpn-panel-installer ]] || die "Unsafe installer lock directory."
    install -d -m 0700 /run/vpn-panel-installer
    exec 9>/run/vpn-panel-installer/lock
    flock -n 9 || die "Another installer is already running."
    identify_install
    TMP_DIR="$(mktemp -d)"
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    fetch_release
    DROPIN="$UNIT_DIR/$UNIT.service.d/90-custom-panel.conf"
    if (( ! NEW_INSTALL )); then
        # Stop must succeed; copying a changing SQLite WAL is not a reliable backup.
        if [[ "$(systemctl show -p LoadState --value "$UNIT.service")" != not-found ]]; then
            systemctl stop "$UNIT.service"
        fi
        if [[ -x "$BINARY" ]] && ping_panel >/dev/null 2>&1; then
            die "The panel is still running; refusing to copy a live database."
        fi
        # If backup fails, restart the old service and leave the binary untouched.
        if ! backup_install; then
            (( ! WAS_ACTIVE )) || systemctl start "$UNIT.service"
            die "Backup failed. The installed binary was not replaced."
        fi
    fi
    ROLLBACK_ARMED=1
    install -d -m 0700 "$DEST_DIR"
    write_marker incomplete
    install -m 0755 "$TMP_DIR/panel" "$DEST_DIR/panel.new"
    mv -f "$DEST_DIR/panel.new" "$BINARY"
    cd "$DEST_DIR"
    configure_environment
    if [[ "$MODE" != update ]]; then
        if [[ ! -s "$DB" || "$(cli_field ssl)" != true ]]; then
            run_cli cert -selfsign >"$DEST_DIR/tls-setup.log" 2>&1
            [[ "$(cli_field ssl)" == true ]] || die "Could not enable HTTPS; see $DEST_DIR/tls-setup.log."
        fi
        # Until initial setup completes, a previous --random may have failed
        # halfway through saving/printing credentials. Reinitialize on repair.
        # An established installation retains initialized=yes even if an update
        # is interrupted, so its existing login is never randomized here.
        run_cli --random >"$LOGIN_FILE" 2>&1
        chmod 0600 "$LOGIN_FILE"
    fi
    [[ "$(cli_field hasDefaultCredential)" == false ]] || die "Default credentials remain; service will not be started."
    [[ -n "$(cli_field username)" ]] || die "The administrator login was not initialized."
    if [[ "$MODE" != update ]]; then
        [[ "$(cli_field webBasePath)" != / ]] || die "The private web path was not initialized."
    fi
    run_cli install-menu >/dev/null
    systemctl daemon-reload
    if [[ "$(systemctl show -p LoadState --value "$UNIT.service")" == not-found ]]; then
        run_cli --systemd
    else
        systemctl enable "$UNIT.service" >/dev/null
        systemctl start "$UNIT.service"
    fi
    prepare_health_url
    wait_healthy || die "The new panel did not pass its local startup check."
    install -m 0600 "$TMP_DIR/build-manifest.json" "$DEST_DIR/build-manifest.json"
    write_marker ready
    ROLLBACK_ARMED=0
    say "Installed $REPO $RELEASE_TAG successfully."
    if [[ "$MODE" != update && -s "$LOGIN_FILE" ]]; then
        cat "$LOGIN_FILE"
        say "First login details are saved in $LOGIN_FILE (readable by root only)."
    fi
    say "Panel URL: $(cli_field url)"
    if [[ "$MODE" != update ]]; then
        local cert
        cert="$(cli_field certFile)"
        if [[ -s "$cert" ]]; then
            openssl x509 -in "$cert" -noout -fingerprint -sha256
        fi
        say "The initial HTTPS certificate is self-signed; configure your trusted certificate in the panel."
    fi
    say "Service: systemctl status $UNIT.service"
    say "Branding: edit $ENV_FILE, then systemctl restart $UNIT.service"
    say "Allow the displayed panel port in your VPS firewall, then select required backends on the Cores page."
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" || -z "${BASH_SOURCE[0]:-}" ]]; then
    main "$@"
fi
