#!/bin/bash
# Exercise the shared readiness check without installing or contacting launchd.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/install-service.sh
source scripts/install-service.sh
DAEMON_NAME=com.formm.ventus.daemon
DAEMON_BIN=check_test_service
scenario=ok
checks=0

require_equal() {
    local label="$1" actual="$2" expected="$3"
    if [[ "$actual" != "$expected" ]]; then
        printf '%s mismatch: expected <%s>, got <%s>\n' "$label" "$expected" "$actual" >&2
        return 1
    fi
}

# macOS Bash 3.2 can fail a standalone [[ ... ]] assertion without stopping a
# set -e script. Prove this explicit helper rejects a deliberate mismatch
# before using it for the install contract checks below.
if require_equal "Bash 3.2 assertion regression probe" left right >/dev/null 2>&1; then
    echo "Bash 3.2 assertion regression probe accepted a deliberate mismatch" >&2
    exit 1
fi

sleep() { :; }
launchctl() {
    if [[ "$1" != print || "$2" != "system/$DAEMON_NAME" ]]; then
        return 1
    fi
    case "$scenario" in
        absent) return 1 ;;
        no-pid) echo "state = waiting" ;;
        malformed) echo "pid = 0" ;;
        previous) echo "pid = 104" ;;
        changed) if ((checks == 0)); then echo "pid = 120"; else echo "pid = 125"; fi ;;
        *) echo "pid = 120" ;;
    esac
}

check_test_service() {
    checks=$((checks + 1))
    if [[ "$1" != "--check-service" || "$2" != "120" ]]; then
        return 1
    fi
    case "$scenario" in
        unhealthy) return 1 ;;
        slow) if ((checks >= 3)); then return 0; else return 1; fi ;;
        *) return 0 ;;
    esac
}

for scenario in absent no-pid malformed previous changed unhealthy; do
    checks=0
    if verify_service 104 >/dev/null 2>&1; then
        echo "Incorrectly accepted $scenario" >&2
        exit 1
    fi
    echo "Rejected $scenario"
done
scenario=slow
checks=0
if ! verify_service 104; then
    echo "Delayed ready service was not accepted" >&2
    exit 1
fi
if ! require_equal "Delayed readiness check count" "$checks" 3; then
    exit 1
fi
scenario=ok
if ! verify_service ""; then
    echo "Ready service with no previous PID was not accepted" >&2
    exit 1
fi
if ! version="$(bash scripts/version.sh)"; then
    echo "Could not read the project version" >&2
    exit 1
fi
if ! manifest_version="$(plutil -extract version raw site/version.json)"; then
    echo "Could not read the site manifest version" >&2
    exit 1
fi
if ! require_equal "Site manifest version" "$manifest_version" "$version"; then
    exit 1
fi
if bash scripts/version.sh 999.999.999 2>/dev/null; then
    echo "Invalid version override was accepted" >&2
    exit 1
fi
if ! grep -Fq 'bash scripts/install-service.sh' scripts/install.sh; then
    echo "scripts/install.sh does not use the shared installer" >&2
    exit 1
fi
if ! grep -Fq "install -m 755 scripts/install-service.sh \"\$SCRIPTS_DIR/postinstall\"" scripts/package-component.sh; then
    echo "scripts/package-component.sh does not package the shared installer" >&2
    exit 1
fi
echo "Both installation paths share the service check. Version $version matches the manifest."
