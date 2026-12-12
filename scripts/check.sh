#!/bin/sh
# Compile the real panel with a fixture entry point. No launchd, network or engine changes.
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/local-ai-check.XXXXXXXX")
scratch=$(cd "$scratch" && pwd -P)
trap 'rm -rf "$scratch"' EXIT
swiftc -parse-as-library -suppress-warnings -D PANEL_TESTS -target arm64-apple-macos26.0 Sources/*.swift Tests/Regression.swift -o "$scratch/PanelChecks"
mkdir -p build/previews
HOME="$scratch" CFFIXED_USER_HOME="$scratch" "$scratch/PanelChecks" --window --hidpi "$PWD/build/previews"
