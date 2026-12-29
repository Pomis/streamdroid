#!/bin/bash
# With an emulator serial, start unfolded in the benchmark activity, then
# close and reopen the device when prompted. No device input in the CI run.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp Resources/{scrcpy-server,displays.dex} "$work/"
for size in 968x2376 1856x2160 2160x1856 1080x2640 720x748 2640x1080; do
    ffmpeg -loglevel error -f lavfi -i "testsrc2=size=$size" -frames:v 1 \
        -c:v libx264 -preset ultrafast -bf 0 -f h264 "$work/$size.h264"
done
sources=()
for file in Sources/*.swift; do
    [[ "$file" == Sources/StreamDroidApp.swift ]] || sources+=("$file")
done
xcrun swiftc -swift-version 6 "${sources[@]}" Tests/MirrorBenchmark/Marker.swift Tests/Foldables.swift -o "$work/fold"
"$work/fold" "$@"
