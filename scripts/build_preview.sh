#!/bin/sh
# Needed only after editing Android/Preview.java.
set -eu
cd "$(dirname "$0")/.."
sdk=${ANDROID_HOME:-"$HOME/Library/Android/sdk"}
platform="$sdk/platforms/android-36/android.jar"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${JAVA_HOME:+$JAVA_HOME/bin/}javac" --release 8 -cp "$platform" -d "$work" Android/Preview.java
"$sdk/build-tools/36.0.0/d8" --min-api 21 --lib "$platform" --output "$work" "$work"/dev/pomisoft/streamdroid/*.class
if [ "${1:-}" = --check ]; then
    cmp "$work/classes.dex" Resources/preview.dex || {
        echo "Rebuild Resources/preview.dex with scripts/build_preview.sh" >&2
        exit 1
    }
else
    cp "$work/classes.dex" Resources/preview.dex
fi
