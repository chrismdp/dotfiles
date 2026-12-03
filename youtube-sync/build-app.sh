#!/bin/bash
# Builds ~/youtube-sync/YouTubeSync.app, the launcher that holds Full Disk Access.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/youtube-sync/YouTubeSync.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.cp.youtube-sync</string>
  <key>CFBundleName</key><string>YouTubeSync</string>
  <key>CFBundleExecutable</key><string>YouTubeSync</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
clang -O2 -Wall -o "$APP/Contents/MacOS/YouTubeSync" "$HERE/launcher.c"
codesign --force --sign - --identifier com.cp.youtube-sync "$APP"
echo "Built $APP"
