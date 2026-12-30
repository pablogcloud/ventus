#!/bin/bash
set -euo pipefail

# Ventus daemon installer
# Requires: sudo, Swift, /usr/local/libexec (or will create)

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DAEMON_BIN="/usr/local/libexec/ventusd"

cd "$SCRIPT_DIR"
BUILT_BIN="${VENTUSD_BIN:-.build/release/ventusd}"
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
# Older binaries ignored --version and started normally. The extra flag
# keeps them in read-only mode during this compatibility check.
if [[ "$("$BUILT_BIN" --version --dry-run)" != "$expected" ]]; then
    echo "Rebuild ventusd before installing. Expected $expected." >&2
    exit 1
fi
mkdir -p /usr/local/libexec
install -m 755 -o root -g wheel "$BUILT_BIN" "$DAEMON_BIN.new"
mv -f "$DAEMON_BIN.new" "$DAEMON_BIN"
bash scripts/install-service.sh
