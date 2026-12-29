#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -O \
    Sources/{Adb,AdbSocket,ControlChannel,ControlMessage,PhoneFiles,ServerLink,StagedFile,TypingQueue}.swift \
    Tests/Reliability.swift -o "$work/check"
"$work/check"
