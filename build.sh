#!/bin/bash
# Builds Boyle.app next to this script. Needs the Xcode command line tools.
set -euo pipefail
cd "$(dirname "$0")"

APP="Boyle.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Boyle</string>
    <key>CFBundleIdentifier</key><string>local.boyle</string>
    <key>CFBundleExecutable</key><string>Boyle</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.2</string>
    <key>CFBundleVersion</key><string>3</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>CFBundleIconFile</key><string>Boyle</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSServices</key>
    <array>
        <dict>
            <key>NSMenuItem</key>
            <dict><key>default</key><string>Read Aloud with Boyle</string></dict>
            <key>NSMessage</key><string>readAloudService</string>
            <key>NSPortName</key><string>Boyle</string>
            <key>NSSendTypes</key>
            <array><string>NSStringPboardType</string><string>public.utf8-plain-text</string></array>
        </dict>
    </array>
</dict>
</plist>
EOF

[ -f Boyle.icns ] && mkdir -p "$APP/Contents/Resources" && cp Boyle.icns "$APP/Contents/Resources/"

swiftc -O -swift-version 5 main.swift -o "$APP/Contents/MacOS/Boyle" \
    -framework Cocoa -framework Carbon -framework AVFoundation -framework ServiceManagement
# The requirement names the app by its identifier only. Without it, each build
# gets a new code hash, and macOS then drops the Accessibility permission.
codesign --force --sign - -r='designated => identifier "local.boyle"' "$APP"
echo "Built $APP"
