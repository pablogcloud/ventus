#!/bin/bash
# Local macOS regression gate. No install, launchd, hardware writes or release.
set -euo pipefail
cd "$(dirname "$0")/.."

for script in scripts/*.sh; do bash -n "$script"; done
shellcheck scripts/*.sh
bash scripts/test-install.sh
node --check site/demo.js
node --check site/attribution.js
node --test Tests/SiteTests/*.test.cjs
swift build -c release
swift test
swift test -c release
bash scripts/make-app.sh
codesign --verify --strict build/Ventus.app
plist=build/Ventus.app/Contents/Info.plist
plutil -lint "$plist"
if ! expected="$(bash scripts/version.sh)"; then
    echo "Could not read the project version" >&2
    exit 1
fi
if [[ -z "$expected" ]]; then
    echo "The project version is empty" >&2
    exit 1
fi
if ! app_version="$(plutil -extract CFBundleShortVersionString raw "$plist")"; then
    echo "Could not read the application version" >&2
    exit 1
fi
if [[ "$app_version" != "$expected" ]]; then
    echo "Application version is $app_version; expected $expected" >&2
    exit 1
fi
if ! daemon_version="$(.build/release/ventusd --version)"; then
    echo "Could not read the daemon version" >&2
    exit 1
fi
if [[ "$daemon_version" != "$expected" ]]; then
    echo "Daemon version is $daemon_version; expected $expected" >&2
    exit 1
fi
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
if ! bash scripts/package-component.sh "$expected" "$scratch/Ventus-component.pkg" com.formm.ventus.pkg; then
    echo "Unsigned package verification failed" >&2
    exit 1
fi
bash scripts/build-product.sh "$scratch" "$expected"
git diff --check
git diff --cached --check
echo "Local checks complete for Ventus $expected"
