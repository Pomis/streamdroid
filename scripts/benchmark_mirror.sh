#!/bin/bash
# Run only against the dedicated marker app on the selected test device.
set -euo pipefail
cd "$(dirname "$0")/.."
serial=${1:?Usage: scripts/benchmark_mirror.sh DEVICE_SERIAL or --check}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp Resources/{scrcpy-server,displays.dex} "$work/"
xcrun swiftc -swift-version 6 -O Sources/{Adb,AdbSocket,ServerLink,DisplayObserver,MirrorConnection,ScreenView}.swift \
    Sources/{AudioStream,ControlChannel,ControlMessage,DeviceStore,PhoneSession,Recorder,Screenshot,StagedFile,TypingQueue,VideoDecoder}.swift \
    Tests/MirrorBenchmark/{Marker,MirrorBenchmark}.swift -o "$work/benchmark"
"$work/benchmark" "$serial"
