#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app=".build/Gemini Quota.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
export MACOSX_DEPLOYMENT_TARGET=14.0
swiftc -O Sources/*.swift -o "$app/Contents/MacOS/GeminiQuotaBar"
swiftc Sources/Brand.swift scripts/AppIcon.swift -o .build/draw-icon
.build/draw-icon .build/AppIcon.iconset
iconutil -c icns .build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
cp Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
