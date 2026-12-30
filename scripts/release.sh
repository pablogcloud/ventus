#!/bin/bash
set -euo pipefail

# Ventus release builder: signed, notarized, stapled .pkg for paying customers.
#
# This is the paid distribution path. `make-app.sh` stays the source-builder
# path and keeps its ad-hoc signature — do not point users here.
#
# Why a .pkg and not a .dmg: Ventus is an app PLUS a root LaunchDaemon at
# /usr/local/libexec/ventusd. A drag-install cannot place a daemon, and asking a
# paying customer to run `sudo install.sh` from Terminal is both hostile and
# indistinguishable from the behaviour macOS teaches people to distrust. The pkg
# installs both halves and bootstraps the daemon exactly the way install.sh does.
#
# Requires, all verified before anything is built:
#   - Developer ID Application  certificate (signs ventusd + Ventus.app)
#   - Developer ID Installer    certificate (signs the .pkg)
#   - a notarytool keychain profile (default: ventus-notary)
#
# Usage:  bash scripts/release.sh [version]
#         NOTARY_PROFILE=other-profile bash scripts/release.sh 1.2.0

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

VERSION="$(bash scripts/version.sh "${1:-}")"
NOTARY_PROFILE="${NOTARY_PROFILE:-ventus-notary}"
DAEMON_NAME="com.formm.ventus.daemon"
BUNDLE_ID="com.formm.ventus.app"
PKG_ID="com.formm.ventus.pkg"

APP_SIGN_ID="Developer ID Application"
PKG_SIGN_ID="Developer ID Installer"

BUILD_DIR="${REPO_DIR}/build"
APP_DIR="${BUILD_DIR}/Ventus.app"
COMPONENT_PKG="${BUILD_DIR}/Ventus-component.pkg"
FINAL_PKG="${BUILD_DIR}/Ventus-${VERSION}.pkg"

say() { echo "[release] $*"; }
die() { echo "[release] ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------- preflight --
# Fail before building rather than after a five-minute notarization round trip.

say "Preflight: checking signing identities and notary credentials..."
security find-identity -v -p codesigning | grep -q "$APP_SIGN_ID" \
    || die "no '$APP_SIGN_ID' identity in the keychain. Create it in Xcode → Settings → Accounts → Manage Certificates."
security find-identity -v | grep -q "$PKG_SIGN_ID" \
    || die "no '$PKG_SIGN_ID' identity in the keychain. It is a separate certificate from the Application one."
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
    || die "notary profile '$NOTARY_PROFILE' does not authenticate. Run: xcrun notarytool store-credentials \"$NOTARY_PROFILE\" --apple-id <id> --team-id <team>"

TEAM_ID="$(security find-identity -v -p codesigning \
    | sed -n "s/.*$APP_SIGN_ID: .*(\([A-Z0-9]*\)).*/\1/p" | head -1)"
[ -n "$TEAM_ID" ] || die "could not read Team ID from the Developer ID certificate"
say "Team ID $TEAM_ID · version $VERSION · notary profile $NOTARY_PROFILE"

# -------------------------------------------------------------------- build --

say "Building release binaries..."
swift build -c release --product ventusd
swift build -c release --product ventusctl
# Pass the version through so the bundle's CFBundleShortVersionString matches
# the package. They used to disagree (bundle said 1.0 forever), which would make
# any update check tell every user there is an update, permanently.
VENTUS_VERSION="$VERSION" bash scripts/make-app.sh

VENTUSD_BIN="${REPO_DIR}/.build/release/ventusd"
[ -f "$VENTUSD_BIN" ] || die "ventusd not found at $VENTUSD_BIN"
[ -d "$APP_DIR" ]     || die "Ventus.app not found at $APP_DIR"

# --------------------------------------------------------------------- sign --
# Inside-out, one binary at a time. `--deep` is explicitly NOT used: Apple
# deprecated it for signing and it silently mis-signs nested code.
# --options runtime  = hardened runtime, required for notarization.
# --timestamp        = secure timestamp, so signatures outlive the certificate.

[ "$("$VENTUSD_BIN" --version)" = "$VERSION" ] || die "daemon binary has the wrong version"
[ "$(plutil -extract CFBundleShortVersionString raw "$APP_DIR/Contents/Info.plist")" = "$VERSION" ] \
    || die "app bundle has the wrong version"
say "Signing ventusd..."
codesign --force --sign "$APP_SIGN_ID" \
    --options runtime --timestamp \
    --identifier "$DAEMON_NAME" \
    "$VENTUSD_BIN"

say "Signing Ventus.app..."
find "$APP_DIR/Contents" -type f \( -name "*.dylib" -o -name "*.framework" \) -print0 2>/dev/null \
    | while IFS= read -r -d '' lib; do
        codesign --force --sign "$APP_SIGN_ID" --options runtime --timestamp "$lib"
      done
codesign --force --sign "$APP_SIGN_ID" \
    --options runtime --timestamp \
    --identifier "$BUNDLE_ID" \
    "$APP_DIR"

say "Verifying signatures..."
codesign --verify --strict --verbose=2 "$APP_DIR" 2>&1 | sed 's/^/    /'
codesign --verify --strict --verbose=2 "$VENTUSD_BIN" 2>&1 | sed 's/^/    /'

# ------------------------------------------------------------------ package --

say "Building and checking the installer payload..."
bash scripts/package-component.sh "$VERSION" "$COMPONENT_PKG" "$PKG_ID"

say "Building and signing distribution package..."
productbuild --package "$COMPONENT_PKG" \
    --identifier "$PKG_ID" \
    --version "$VERSION" \
    --sign "$PKG_SIGN_ID" \
    --timestamp \
    "$FINAL_PKG"

# ----------------------------------------------------------------- notarize --

say "Submitting to Apple for notarization (this takes a few minutes)..."
xcrun notarytool submit "$FINAL_PKG" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

say "Stapling the ticket..."
xcrun stapler staple "$FINAL_PKG"

# ------------------------------------------------------------------- verify --
# Gatekeeper's own verdict, not ours. If this section does not print "accepted",
# the package is not shippable no matter what the earlier steps said.

say "Verifying as Gatekeeper sees it:"
xcrun stapler validate "$FINAL_PKG" 2>&1 | sed 's/^/    /'
spctl --assess --type install --verbose=2 "$FINAL_PKG" 2>&1 | sed 's/^/    /'
pkgutil --check-signature "$FINAL_PKG" 2>&1 | head -6 | sed 's/^/    /'

# ------------------------------------------------------- update manifest --
# Generated here, from the version actually notarized, so the manifest and the
# package can never drift. Deploy this alongside the site; UpdateChecker reads
# it from https://iventus.app/version.json.

MANIFEST="${BUILD_DIR}/version.json"
cat > "$MANIFEST" <<MANIFEST_JSON
{
  "version": "${VERSION}",
  "minimumOS": "14.0",
  "url": "https://iventus.app/",
  "notes": "https://github.com/pablogcloud/ventus/releases"
}
MANIFEST_JSON
say "Wrote update manifest: $MANIFEST"
say "  → deploy it to https://iventus.app/version.json when you publish this build"

say "Done: $FINAL_PKG"
