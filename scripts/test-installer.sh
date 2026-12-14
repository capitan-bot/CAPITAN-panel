#!/usr/bin/env bash
# Focused, unprivileged checks. Does not install a panel, invoke real systemd,
# start a VPN engine, or change networking.
set -Eeuo pipefail
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bash -n "$PROJECT_ROOT/install.sh"
# shellcheck source=../install.sh
source "$PROJECT_ROOT/install.sh"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT

expect_failure() {
    if ( "$@" ) >"$TEST_ROOT/expected-failure.log" 2>&1; then
        printf 'Expected failure from: %s\n' "$*" >&2
        exit 1
    fi
}

bash "$PROJECT_ROOT/install.sh" --help >"$TEST_ROOT/help"
bash "$PROJECT_ROOT/install.sh" --repo example/vpn-panel --version v0.1.0 --dry-run >"$TEST_ROOT/dry-run"
grep -q 'no root access, network requests or changes' "$TEST_ROOT/dry-run"
expect_failure bash "$PROJECT_ROOT/install.sh" --repo 'example/panel;id' --dry-run
expect_failure bash "$PROJECT_ROOT/install.sh" --repo 'example/panel' --version '../../bad' --dry-run
expect_failure bash "$PROJECT_ROOT/install.sh" --repo
expect_failure bash "$PROJECT_ROOT/install.sh" --unknown

printf 'release payload\n' >"$TEST_ROOT/payload"
hash="$(sha256sum "$TEST_ROOT/payload")"
hash="${hash%% *}"
printf '%s  binary\n' "$hash" >"$TEST_ROOT/SHA256SUMS"
verify_download "$TEST_ROOT/payload" "$TEST_ROOT/SHA256SUMS" binary
printf 'tampered\n' >>"$TEST_ROOT/payload"
expect_failure verify_download "$TEST_ROOT/payload" "$TEST_ROOT/SHA256SUMS" binary
printf 'release payload\n' >"$TEST_ROOT/payload"
printf '%s  binary\n%s  binary\n' "$hash" "$hash" >"$TEST_ROOT/SHA256SUMS"
expect_failure verify_download "$TEST_ROOT/payload" "$TEST_ROOT/SHA256SUMS" binary
printf '%s  wrong-name\n' "$hash" >"$TEST_ROOT/SHA256SUMS"
expect_failure verify_download "$TEST_ROOT/payload" "$TEST_ROOT/SHA256SUMS" binary

# Override all filesystem targets and systemctl only in this test shell.
DEST_DIR="$TEST_ROOT/panel"
BINARY="$DEST_DIR/vpn-ui-amd64"
DB="$DEST_DIR/vpn-ui.db"
MARKER="$DEST_DIR/custom-install.json"
ENV_FILE="$DEST_DIR/panel.env"
UNIT_DIR="$TEST_ROOT/systemd"
UNIT=test-panel
DROPIN="$UNIT_DIR/$UNIT.service.d/90-custom-panel.conf"
MENU="$TEST_ROOT/menu"
BACKUP_ROOT="$TEST_ROOT/backups"
REPO=example/vpn-panel
RELEASE_TAG=v0.1.0
WAS_ACTIVE=1
WAS_ENABLED=1
mkdir -p "$DEST_DIR" "$UNIT_DIR/$UNIT.service.d"
systemctl() { printf '%s\n' "$*" >>"$TEST_ROOT/systemctl-calls"; }
printf 'old binary\n' >"$BINARY"
printf 'old database\n' >"$DB"
printf 'old WAL\n' >"$DB-wal"
printf 'old service\n' >"$UNIT_DIR/$UNIT.service"
printf 'old dropin\n' >"$DROPIN"
printf 'old menu\n' >"$MENU"
write_marker ready
[[ "$(marker_field repository)" == example/vpn-panel ]]
[[ "$(marker_field state)" == ready ]]
[[ "$(marker_field initialized)" == yes ]]
HAD_READY_INSTALL=1
write_marker incomplete
[[ "$(marker_field initialized)" == yes ]]
HAD_READY_INSTALL=0
write_marker incomplete
[[ "$(marker_field initialized)" == no ]]
write_marker ready
mv "$MARKER" "$MARKER.saved"
expect_failure check_foreign_paths
mv "$MARKER.saved" "$MARKER"
configure_environment
grep -qx 'PANEL_RELEASE_REPO=example/vpn-panel' "$ENV_FILE"
printf 'PANEL_BRAND_NAME="My Brand"\n' >>"$ENV_FILE"
configure_environment
grep -qx 'PANEL_BRAND_NAME="My Brand"' "$ENV_FILE"
[[ "$(grep -c '^PANEL_RELEASE_REPO=' "$ENV_FILE")" == 1 ]]
backup_install >"$TEST_ROOT/backup.log"
printf 'new database\n' >"$DB"
printf 'new binary\n' >"$BINARY"
printf 'new WAL\n' >"$DB-wal"
printf 'new service\n' >"$UNIT_DIR/$UNIT.service"
printf 'new menu\n' >"$MENU"
write_marker incomplete
restore_install
[[ "$(cat "$DB")" == 'old database' ]]
[[ "$(cat "$DB-wal")" == 'old WAL' ]]
[[ "$(cat "$BINARY")" == 'old binary' ]]
[[ "$(cat "$MENU")" == 'old menu' ]]
[[ "$(cat "$UNIT_DIR/$UNIT.service")" == 'old service' ]]
[[ "$(marker_field state)" == ready ]]
grep -q '^start test-panel.service$' "$TEST_ROOT/systemctl-calls"

# A failed backup must stay a failure even inside an if/! condition, where Bash
# suppresses errexit in every statement of the called function.
(
    tar() { return 23; }
    if backup_install; then
        echo "Backup failure was swallowed" >&2
        exit 1
    fi
)
(
    printf 'live database\n' >"$DB"
    systemctl() { return 1; }
    if restore_install; then
        echo "Restore proceeded after systemd stop failed" >&2
        exit 1
    fi
    [[ "$(cat "$DB")" == 'live database' ]]
)

python3 "$PROJECT_ROOT/scripts/bootstrap-engines.py" --dry-run >"$TEST_ROOT/bootstrap"
expect_failure python3 "$PROJECT_ROOT/scripts/package-release.py" --version invalid --repository example/panel
python3 - "$PROJECT_ROOT" <<'PY'
import ast, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
for path in (root / "scripts").glob("*.py"):
    ast.parse(path.read_text())
lock = json.loads((root / "scripts/engine-sources.json").read_text())
assert len(lock["engines"]) == 2
assert all(len(item["commit"]) == 40 for item in lock["engines"])
PY
echo "Installer checks passed: argument handling, dry run, checksum rejection, ownership metadata, environment preservation, backup/restore, failure handling and pinned-engine manifest."
