#!/bin/sh
# Builds a universal release copy into build/StreamDroid.app and build/StreamDroid.zip
set -e
cd "$(dirname "$0")/.."
xcodegen generate --quiet
xcodebuild -project StreamDroid.xcodeproj -scheme StreamDroid -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/derived -quiet build
rm -rf build/StreamDroid.app build/StreamDroid.zip
cp -R build/derived/Build/Products/Release/StreamDroid.app build/StreamDroid.app
ditto -c -k --sequesterRsrc --keepParent build/StreamDroid.app build/StreamDroid.zip
echo "build/StreamDroid.app"
echo "build/StreamDroid.zip"
