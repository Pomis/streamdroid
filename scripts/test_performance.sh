#!/bin/bash
# Optional argument: an emulator serial to also exercise photo previews.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
cleanup() {
    if [[ -n ${folder:-} ]]; then adb -s "$serial" shell rm -r "$folder"; fi
    rm -rf "$work"
}
trap cleanup EXIT
xcrun swiftc -O Sources/{VideoDecoder,Recorder}.swift Tests/Recording.swift -o "$work/record"
ffmpeg -v error -f lavfi -i testsrc2=size=1080x1920:rate=60:duration=1 -c:v libx264 \
    -preset ultrafast -b:v 16M -bf 0 -g 60 "$work/replay.mp4"
for mode in queue track late audio still; do
    seconds=10
    if [[ $mode == queue || $mode == track ]]; then seconds=1; fi
    "$work/record" "$work/replay.mp4" "$work/$mode.mp4" "$mode" "$seconds"
    ffmpeg -v error -xerror -i "$work/$mode.mp4" -f null -
done
if [[ $# -eq 0 ]]; then exit 0; fi
serial=$1
[[ $serial =~ ^emulator-[0-9]+$ ]] || exit 1
cp Resources/preview.dex "$work/"
xcrun swiftc -O -enable-bare-slash-regex Sources/{PhoneFiles,Adb}.swift Tests/Previews.swift -o "$work/preview-test"
ffmpeg -v error -f lavfi -i "testsrc2=size=3840x2160,noise=alls=30:allf=t" -frames:v 1 "$work/big.png"
ffmpeg -v error -f lavfi -i "testsrc2=size=64x64" -frames:v 1 "$work/small.png"
folder="/sdcard/Download/streamdroid-$(uuidgen)"
adb -s "$serial" shell mkdir "$folder"
adb -s "$serial" push "$work/big.png" "$folder/big.png"
adb -s "$serial" push "$work/small.png" "$folder/small.png"
"$work/preview-test" "$serial" "$folder/big.png" "$(stat -f %z "$work/big.png")" "$folder/small.png"
