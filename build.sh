#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="Macindows.app"
# Never silently replace a stable signature with a per-build ad hoc identity.
identity="${SIGNING_IDENTITY:-Remote Controls Local Signing}"
stage=$(mktemp -d "./.build.XXXXXXXX")
trap 'if [[ -d "$stage" ]]; then /usr/bin/find "$stage" -depth -delete; fi' EXIT
bundle="$stage/$app"
mkdir -p "$bundle/Contents/MacOS"
cp Info.plist "$bundle/Contents/Info.plist"
xcrun clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter \
  -framework AppKit -framework ApplicationServices -framework Carbon -framework Security -framework ServiceManagement -framework UniformTypeIdentifiers \
  Macindows.m -o "$bundle/Contents/MacOS/Macindows"
codesign --force --sign "$identity" --timestamp=none "$bundle"
codesign --verify --strict "$bundle"
ditto "$bundle" "$app"
codesign --verify --strict "$app"
