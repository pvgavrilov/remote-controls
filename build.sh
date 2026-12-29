#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="Remote Controls.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
xcrun clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter \
  -framework AppKit -framework ApplicationServices -framework Carbon \
  RemoteControls.m -o "$app/Contents/MacOS/RemoteControls"
codesign --force --sign - "$app"
