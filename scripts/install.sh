#!/bin/bash
set -euo pipefail

# Ventus daemon installer
# Requires: sudo, Swift, /usr/local/libexec (or will create)

# Probe the staged file, which also makes a bare VENTUSD_BIN filename
# unambiguous even if a different executable is on PATH.
stage_daemon() {
    local source="$1" staged="$2" expected="$3" actual
    install -m 755 "$source" "$staged" || return 1
    # Older binaries ignore --version. Keep them read-only during the probe.
    if ! actual="$("$staged" --version --dry-run)" || [[ "$actual" != "$expected" ]]; then
        echo "Rebuild ventusd before installing. Expected $expected." >&2
        return 1
    fi
}

if [[ "$0" != "${BASH_SOURCE[0]}" ]]; then return 0; fi

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DAEMON_BIN="/usr/local/libexec/ventusd"

cd "$SCRIPT_DIR"
BUILT_BIN="${VENTUSD_BIN:-.build/release/ventusd}"
if [[ "$BUILT_BIN" != /* ]]; then BUILT_BIN="$SCRIPT_DIR/$BUILT_BIN"; fi
if [[ ! -f "$BUILT_BIN" ]]; then
    # Prefer a pre-built binary (build as the invoking user, not root);
    # fall back to building only if none exists.
    echo "[Ventus Install] No prebuilt binary; building release..."
    swift build -c release --product ventusd
fi
if [[ ! -f "$BUILT_BIN" ]]; then
    echo "[ERROR] Binary not found at $BUILT_BIN"
    exit 1
fi

expected="$(bash scripts/version.sh)"
mkdir -p /usr/local/libexec
stage="$(mktemp -d /usr/local/libexec/.ventus.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT
stage_daemon "$BUILT_BIN" "$stage/ventusd" "$expected"
chown root:wheel "$stage/ventusd"
mv -f "$stage/ventusd" "$DAEMON_BIN"
bash scripts/install-service.sh
