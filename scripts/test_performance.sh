#!/bin/bash
# Optional argument: an emulator serial to also exercise photo and video previews.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
cleanup() {
    if [[ -n ${folder:-} ]]; then adb -s "$serial" shell rm -r "$folder"; fi
    rm -rf "$work"
}
trap cleanup EXIT
xcrun swiftc -swift-version 6 -O Sources/{VideoDecoder,Recorder,StagedFile,Adb,AdbSocket,Screenshot}.swift \
    Tests/{Recording,RecordingLifecycle,Screenshots}.swift -o "$work/record"
ffmpeg -v error -f lavfi -i testsrc2=size=1080x1920:rate=60:duration=1 -c:v libx264 \
    -preset ultrafast -b:v 16M -bf 0 -g 60 "$work/replay.mp4"
ffmpeg -v error -f lavfi -i testsrc2=size=1920x1080:rate=60:duration=1 -c:v libx264 \
    -preset ultrafast -b:v 16M -bf 0 -g 60 "$work/landscape.mp4"
"$work/record" "$work/replay.mp4" "$work/quit.mp4" lifecycle "$work/landscape.mp4"
for file in "$work"/quit*.mp4; do
    ffmpeg -v error -xerror -i "$file" -f null -
done
for mode in queue track late audio still; do
    seconds=10
    if [[ $mode == queue || $mode == track ]]; then seconds=1; fi
    "$work/record" "$work/replay.mp4" "$work/$mode.mp4" "$mode" "$seconds"
    ffmpeg -v error -xerror -i "$work/$mode.mp4" -f null -
done
if [[ $# -eq 0 ]]; then exit 0; fi
serial=$1
[[ $serial =~ ^emulator-[0-9]+$ ]] || exit 1
cp Resources/{preview.dex,scrcpy-server,displays.dex} "$work/"
xcrun swiftc -swift-version 6 -O Sources/{PhoneFiles,StagedFile,Adb,AdbSocket,ServerLink,DisplayObserver,MirrorConnection}.swift \
    Sources/{AudioStream,ControlChannel,ControlMessage,DeviceStore,PhoneSession,Recorder,Screenshot,TypingQueue,VideoDecoder}.swift \
    Tests/Previews.swift -o "$work/preview-test"
ffmpeg -v error -f lavfi -i "testsrc2=size=3840x2160,noise=alls=30:allf=t" -frames:v 1 "$work/big.png"
ffmpeg -v error -f lavfi -i "testsrc2=size=64x64" -frames:v 1 "$work/small.png"
folder="/sdcard/Download/streamdroid-$(uuidgen)"
adb -s "$serial" shell mkdir "$folder"
adb -s "$serial" push "$work/big.png" "$folder/big.png"
adb -s "$serial" push "$work/small.png" "$folder/small.png"
adb -s "$serial" push "$work/replay.mp4" "$folder/preview video.mp4"
"$work/preview-test" "$serial" "$folder/big.png" "$(stat -f %z "$work/big.png")" "$folder/small.png" \
    "$folder/preview video.mp4" "$(stat -f %z "$work/replay.mp4")"
