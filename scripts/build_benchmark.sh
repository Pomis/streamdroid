#!/bin/bash
# Builds only the Android test pattern. No installed apps or signing keys are used.
set -euo pipefail
cd "$(dirname "$0")/.."
sdk=${ANDROID_HOME:-"$HOME/Library/Android/sdk"}
platform="$sdk/platforms/android-36/android.jar"
tools="$sdk/build-tools/36.0.0"
if [[ -n ${JAVA_HOME:-} ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p build
javac --release 8 -cp "$platform" -d "$work" Tests/MirrorBenchmark/MarkerActivity.java
"$tools/d8" --min-api 30 --lib "$platform" --output "$work" "$work"/dev/pomisoft/streamdroid/benchmark/*.class
"$tools/aapt2" link -I "$platform" --manifest Tests/MirrorBenchmark/AndroidManifest.xml -o "$work/test.apk"
(cd "$work" && zip -q test.apk classes.dex)
"$tools/zipalign" -f 4 "$work/test.apk" "$work/aligned.apk"
keytool -genkeypair -keystore "$work/temporary.p12" -storepass android -alias test \
    -dname "CN=StreamDroid benchmark" -keyalg RSA -validity 1
"$tools/apksigner" sign --ks "$work/temporary.p12" --ks-pass pass:android \
    --out build/StreamDroidBenchmark.apk "$work/aligned.apk"
echo "build/StreamDroidBenchmark.apk"
