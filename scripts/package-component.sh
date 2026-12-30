#!/bin/bash
# Shared by release.sh and the local, unsigned package check. No service is started.
set -euo pipefail
cd "$(dirname "$0")/.."
if ! VERSION="$(bash scripts/version.sh "$1")"; then
    echo "Could not resolve the package version" >&2
    exit 1
fi
if [[ -z "$VERSION" ]]; then
    echo "The package version is empty" >&2
    exit 1
fi
COMPONENT_PKG="$2"
PKG_ID="$3"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
STAGE_DIR="$scratch/root"
SCRIPTS_DIR="$scratch/scripts"
COMPONENT_PLIST="$scratch/components.plist"

# The scratch directory stays private. The installed directories must be
# traversable by the user who launches the app.
umask 022
mkdir -p "$STAGE_DIR/Applications" "$STAGE_DIR/usr/local/libexec" "$SCRIPTS_DIR"
ditto build/Ventus.app "$STAGE_DIR/Applications/Ventus.app"
ditto .build/release/ventusd "$STAGE_DIR/usr/local/libexec/ventusd"
chmod 755 "$STAGE_DIR/usr/local/libexec/ventusd"
install -m 755 scripts/install-service.sh "$SCRIPTS_DIR/preinstall"
install -m 755 scripts/install-service.sh "$SCRIPTS_DIR/postinstall"

# Older tools produce a relocation flag. Others omit it. Set it explicitly on
# the app so an upgrade cannot get redirected to a stray copy in Downloads.
if ! pkgbuild --analyze --root "$STAGE_DIR" "$COMPONENT_PLIST"; then
    echo "Could not analyze the package component" >&2
    exit 1
fi
if ! root_bundle_path="$(plutil -extract 0.RootRelativeBundlePath raw "$COMPONENT_PLIST")"; then
    echo "Could not read the application bundle path from the component plist" >&2
    exit 1
fi
if [[ "$root_bundle_path" != "Applications/Ventus.app" ]]; then
    echo "Unexpected application bundle in package: $root_bundle_path" >&2
    exit 1
fi
if ! plutil -replace 0.BundleIsRelocatable -bool NO "$COMPONENT_PLIST"; then
    echo "Could not mark the application bundle as non-relocatable" >&2
    exit 1
fi
if ! bundle_relocatable="$(plutil -extract 0.BundleIsRelocatable raw "$COMPONENT_PLIST")"; then
    echo "Could not read the application relocation flag" >&2
    exit 1
fi
if [[ "$bundle_relocatable" != "false" ]]; then
    echo "Application bundle relocation flag is $bundle_relocatable; expected false" >&2
    exit 1
fi
if ! pkgbuild --root "$STAGE_DIR" \
    --component-plist "$COMPONENT_PLIST" \
    --scripts "$SCRIPTS_DIR" \
    --identifier "$PKG_ID" \
    --version "$VERSION" \
    --install-location / \
    "$COMPONENT_PKG"; then
    echo "Could not build the component package" >&2
    exit 1
fi

# Inspect the resulting component, not just the inputs to pkgbuild.
expanded="$scratch/expanded"
if ! pkgutil --expand-full "$COMPONENT_PKG" "$expanded"; then
    echo "Could not expand the component package" >&2
    exit 1
fi
if ! relocate_children="$(xmllint --xpath 'count(//relocate/*)' "$expanded/PackageInfo")"; then
    echo "Could not count relocation entries in PackageInfo" >&2
    exit 1
fi
if [[ "$relocate_children" != "0" ]]; then
    echo "PackageInfo contains $relocate_children relocation entries; expected 0" >&2
    exit 1
fi
for phase in preinstall postinstall; do
    if ! cmp -s scripts/install-service.sh "$expanded/Scripts/$phase" || [[ ! -x "$expanded/Scripts/$phase" ]]; then
        echo "Packaged $phase script is missing, changed or not executable" >&2
        exit 1
    fi
done
if ! cmp -s .build/release/ventusd "$expanded/Payload/usr/local/libexec/ventusd"; then
    echo "Packaged daemon is missing or differs from .build/release/ventusd" >&2
    exit 1
fi
if [[ ! -x "$expanded/Payload/usr/local/libexec/ventusd" ]]; then
    echo "Packaged daemon is not executable" >&2
    exit 1
fi
bundle="$expanded/Payload/Applications/Ventus.app"
# A signature covers the resource bytes, but a root-only font still verifies.
# Check the installed modes in the expanded payload, including parent folders.
for entry in "$bundle" "$bundle"/Contents{,/MacOS,/MacOS/VentusApp,/Resources,/Resources/Fonts}; do
    if [[ "$(stat -f '%Lp' "$entry")" != 755 ]]; then
        echo "Expected mode 755 for $entry" >&2
        exit 1
    fi
done
for font in Sora.ttf InstrumentSans.ttf; do
    file="$bundle/Contents/Resources/Fonts/$font"
    if [[ "$(stat -f '%Lp' "$file")" != 644 ]] ||
        ! cmp -s "Sources/VentusApp/Resources/Fonts/$font" "$file"; then
        echo "Expected an identical, readable packaged font: $font" >&2
        exit 1
    fi
done
if ! packaged_version="$(plutil -extract CFBundleShortVersionString raw "$bundle/Contents/Info.plist")"; then
    echo "Could not read the packaged application version" >&2
    exit 1
fi
if [[ "$packaged_version" != "$VERSION" ]]; then
    echo "Packaged application version is $packaged_version; expected $VERSION" >&2
    exit 1
fi
if ! codesign --verify --strict "$bundle"; then
    echo "Packaged application failed strict code signature verification" >&2
    exit 1
fi
echo "Verified app location, version, daemon and both install scripts."
