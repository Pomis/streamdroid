#!/bin/sh
# Compile one of the tiny standalone app_process helpers.
set -eu
cd "$(dirname "$0")/.."
case "$1" in
    Preview) output=Resources/preview.dex; api=21 ;;
    DisplayObserver) output=Resources/displays.dex; api=29 ;;
    *) exit 2 ;;
esac
sdk=${ANDROID_HOME:-"$HOME/Library/Android/sdk"}
platform="$sdk/platforms/android-36/android.jar"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${JAVA_HOME:+$JAVA_HOME/bin/}javac" --release 8 -cp "$platform" -d "$work" "Android/$1.java"
"$sdk/build-tools/36.0.0/d8" --min-api "$api" --lib "$platform" --output "$work" "$work"/dev/pomisoft/streamdroid/*.class
if [ "${2:-}" = --check ]; then
    if [ "$1" = DisplayObserver ]; then
        "${JAVA_HOME:+$JAVA_HOME/bin/}javac" --release 8 -cp "$work:$platform" -d "$work" Tests/DisplaySelection.java
        "${JAVA_HOME:+$JAVA_HOME/bin/}java" -ea -cp "$work:$platform" dev.pomisoft.streamdroid.DisplaySelection
    fi
    cmp "$work/classes.dex" "$output" || {
        echo "Rebuild $output with scripts/build_phone_helper.sh $1" >&2
        exit 1
    }
else
    cp "$work/classes.dex" "$output"
fi
