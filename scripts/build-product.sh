#!/bin/bash
# Build the same distribution for local verification and Developer ID signing.
set -euo pipefail
cd "$(dirname "$0")/.."
directory="$1"
version="$(bash scripts/version.sh "$2")"
identifier=com.formm.ventus.pkg
product="$directory/Ventus-$version.pkg"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

cat > "$scratch/Distribution" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Ventus</title>
    <domains enable_localSystem="true" enable_anywhere="false" enable_currentUserHome="false"/>
    <options customize="never" require-scripts="false" hostArchitectures="arm64"/>
    <choices-outline><line choice="ventus"/></choices-outline>
    <choice id="ventus" visible="false"><pkg-ref id="$identifier"/></choice>
    <pkg-ref id="$identifier" version="$version">#Ventus-component.pkg</pkg-ref>
    <product id="$identifier" version="$version"/>
</installer-gui-script>
XML

build_product() {
    productbuild --distribution "$scratch/Distribution" --package-path "$directory" "$@" "$product"
}
if [[ -n "${3:-}" ]]; then
    build_product --sign "$3" --timestamp
else
    build_product
fi

pkgutil --expand "$product" "$scratch/expanded"
dist="$scratch/expanded/Distribution"
domain_count="$(xmllint --xpath 'count(/installer-gui-script/domains)' "$dist")"
startup_domain_count="$(xmllint --xpath 'count(/installer-gui-script/domains[@enable_anywhere="false" and @enable_currentUserHome="false" and @enable_localSystem="true"])' "$dist")"
if [[ "$domain_count" != 1 || "$startup_domain_count" != 1 ]]; then
    echo "Installer destination is not exactly one startup-disk restriction" >&2
    exit 1
fi
product_count="$(xmllint --xpath 'count(/installer-gui-script/product)' "$dist")"
product_id="$(xmllint --xpath 'string(/installer-gui-script/product/@id)' "$dist")"
product_version="$(xmllint --xpath 'string(/installer-gui-script/product/@version)' "$dist")"
if [[ "$product_count" != 1 || "$product_id" != "$identifier" || "$product_version" != "$version" ]]; then
    echo "Installer product metadata does not match $identifier $version" >&2
    exit 1
fi

component="$scratch/expanded/Ventus-component.pkg"
for phase in preinstall postinstall; do
    packaged="$component/Scripts/$phase"
    if [[ ! -x "$packaged" ]]; then
        echo "Packaged $phase script is missing or not executable" >&2
        exit 1
    fi
    if ! cmp -s scripts/install-service.sh "$packaged"; then
        echo "Packaged $phase script differs from scripts/install-service.sh" >&2
        exit 1
    fi
done

# Exercise the scripts really embedded in the distribution. sandbox-exec is
# mandatory here: a regression must stop at the sandbox, never at a plist write
# or a live launchd operation. The stub also proves launchctl stayed untouched.
if ! command -v sandbox-exec >/dev/null 2>&1; then
    echo "sandbox-exec is required for the offline installer volume test" >&2
    exit 1
fi
negative="$scratch/alternate-volume-test"
mkdir -p "$negative/bin"
cat > "$negative/bin/launchctl" <<'STUB'
#!/bin/bash
touch "$(dirname "$0")/../unexpected-service-call"
exit 1
STUB
chmod 755 "$negative/bin/launchctl"
sandbox_profile='(version 1)(allow default)(deny process-exec (literal "/bin/launchctl"))(deny process-exec (literal "/usr/bin/launchctl"))(deny file-write* (subpath "/Library/LaunchDaemons"))(deny file-write* (subpath "/usr/local/libexec"))'
expected_message='Ventus must be installed on the current startup disk.'
for phase in preinstall postinstall; do
    for label in named empty; do
        if [[ "$label" == named ]]; then
            volume='/Volumes/Ventus Alternate Test'
        else
            volume=''
        fi
        log="$negative/$phase-$label.log"
        if sandbox-exec -p "$sandbox_profile" env PATH="$negative/bin:/usr/bin:/bin" \
            "$component/Scripts/$phase" fixture.pkg / "$volume" >"$log" 2>&1; then
            echo "Packaged $phase accepted a non-startup target volume" >&2
            exit 1
        fi
        if [[ "$(cat "$log")" != "$expected_message" ]]; then
            echo "Packaged $phase did not reject a non-startup target before system changes" >&2
            sed 's/^/    /' "$log" >&2
            exit 1
        fi
    done
done
if [[ -e "$negative/unexpected-service-call" ]]; then
    echo "Packaged installer volume test contacted launchctl" >&2
    exit 1
fi
echo "Verified Ventus $version startup-disk distribution and installer guards."
