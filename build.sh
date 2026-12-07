#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ ! -d adapter ]]; then
  unzip -q adapter.zip
fi
app="Music Notch.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/MediaRemoteAdapter.framework"
clang -mmacosx-version-min=13.0 -dynamiclib -fobjc-arc -fvisibility=default -I adapter/include -I adapter/src adapter/src/adapter/*.m adapter/src/private/*.m adapter/src/utility/*.m -framework Foundation -framework AppKit -framework UniformTypeIdentifiers -o "$app/Contents/Resources/MediaRemoteAdapter.framework/MediaRemoteAdapter"
codesign --force --sign - "$app/Contents/Resources/MediaRemoteAdapter.framework"
cp adapter/bin/mediaremote-adapter.pl "$app/Contents/Resources/"
cp adapter/LICENSE "$app/Contents/Resources/ADAPTER-LICENSE.txt"
cp Info.plist "$app/Contents/Info.plist"
swiftc -target "$(uname -m)-apple-macosx13.0" -swift-version 5 -O IslandMusic.swift -o "$app/Contents/MacOS/IslandMusic" -framework Cocoa -framework SwiftUI -framework CoreAudio -framework AudioToolbox -framework Accelerate -framework Security
codesign --force --deep --sign - "$app"
echo "Built: $app"
