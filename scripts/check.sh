#!/bin/sh
# Compile the real panel with a fixture entry point. Only a scratch loopback server is used.
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/local-ai-check.XXXXXXXX")
scratch=$(cd "$scratch" && pwd -P)
trap 'rm -rf "$scratch"' EXIT
swiftc -parse-as-library -suppress-warnings -D PANEL_TESTS -target arm64-apple-macos26.0 Sources/*.swift Tests/*.swift -o "$scratch/PanelChecks"
mkdir -p "$scratch/previews"
HOME="$scratch" CFFIXED_USER_HOME="$scratch" "$scratch/PanelChecks" "$@" --window --hidpi "$scratch/previews"
if [ "${1:-}" != --benchmark-only ]; then
    test -f "$scratch/ui-complete" || { echo 'AppKit checks ended before completion.' >&2; exit 1; }
    mkdir -p build/previews
    cp "$scratch"/previews/*.png build/previews/
fi
