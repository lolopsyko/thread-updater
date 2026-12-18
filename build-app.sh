#!/bin/zsh
# Construit ThreadUpdater.app (version optimisée) dans ./build
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/ThreadUpdater.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/ThreadUpdater "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "OK : $PWD/$APP"
echo "Pour l'installer : cp -R $APP /Applications/"
