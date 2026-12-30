#!/bin/bash
# The package postinstall and source installer use this same script.
set -euo pipefail

service_pid() {
    launchctl print "system/$DAEMON_NAME" 2>/dev/null |
        awk '$1 == "pid" && $2 == "=" && $3 ~ /^[1-9][0-9]*$/ && !seen {print $3; seen=1}'
}

verify_service() {
    local previous="$1" current attempt
    for ((attempt=0; attempt<15; attempt++)); do
        current="$(service_pid)" || current=""
        if [[ -n "$current" && "$current" != "$previous" ]] &&
            "$DAEMON_BIN" --check-service "$current" &&
            [[ "$(service_pid)" == "$current" ]]; then
            echo "Ventus service ready (pid $current)"
            return 0
        fi
        sleep 0.5
    done
    echo "Ventus service did not return a fresh status from the expected version and PID" >&2
    return 1
}

install_service() {
    local DAEMON_NAME="com.formm.ventus.daemon"
    local DAEMON_BIN="/usr/local/libexec/ventusd"
    local PLIST_FILE="/Library/LaunchDaemons/$DAEMON_NAME.plist"
    local previous attempt
    previous="$(service_pid)" || previous=""
    if launchctl print "system/$DAEMON_NAME" >/dev/null 2>&1; then
        launchctl bootout "system/$DAEMON_NAME"
        for ((attempt=0; attempt<20; attempt++)); do
            launchctl print "system/$DAEMON_NAME" >/dev/null 2>&1 || break
            sleep 0.25
        done
        if launchctl print "system/$DAEMON_NAME" >/dev/null 2>&1; then
            echo "Previous Ventus service is still registered" >&2
            return 1
        fi
    fi

    cat > "$PLIST_FILE" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${DAEMON_NAME}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${DAEMON_BIN}</string>
    </array>
    <key>KeepAlive</key>
    <true/>
    <key>RunAtLoad</key>
    <true/>
    <key>MachServices</key>
    <dict>
        <key>${DAEMON_NAME}</key>
        <true/>
    </dict>
    <key>UserName</key>
    <string>root</string>
    <key>GroupName</key>
    <string>wheel</string>
</dict>
</plist>
EOF

    chmod 644 "$PLIST_FILE"

    launchctl bootstrap system "$PLIST_FILE"
    verify_service "$previous"
}

if [[ "$0" == "${BASH_SOURCE[0]}" ]]; then
    # Installer passes its target volume as the third argument. Only the
    # running system can bootstrap and verify the service. Check this before
    # the package copies any files and again before touching launchd.
    phase="${0##*/}"
    if [[ "$phase" == preinstall || "$phase" == postinstall || $# -gt 0 ]]; then
        if [[ "${3:-}" != / ]]; then
            echo "Ventus must be installed on the current startup disk." >&2
            exit 1
        fi
        if [[ "$phase" == preinstall ]]; then exit 0; fi
    fi
    install_service
fi
