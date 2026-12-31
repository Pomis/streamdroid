#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sources=()
for file in Sources/*.swift; do
    [[ "$file" == Sources/StreamDroidApp.swift ]] || sources+=("$file")
done
cp Resources/{scrcpy-server,displays.dex} "$work/"
xcrun swiftc -swift-version 6 "${sources[@]}" Tests/ScreenshotInteractions.swift -o "$work/preview"
"$work/preview" "$@"
