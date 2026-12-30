#!/bin/bash
# The app, daemon and package all use the version declared in VentusCore.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version="$(sed -n 's/^[[:space:]]*public static let current = "\([^"]*\)".*/\1/p' "$root/Sources/VentusCore/VentusVersion.swift")"
if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+){0,3}$ ]]; then
    echo "Invalid VentusVersion.current" >&2
    exit 1
fi
if [[ -n "${1:-}" && "$1" != "$version" ]]; then
    echo "Requested version $1 disagrees with VentusVersion.current $version" >&2
    exit 1
fi
printf '%s\n' "$version"
