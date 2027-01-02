#!/bin/sh
# Build "Computer Use.app". usage: deploy/mac/build-app.sh [destination folder, default dist]
set -eu
cd "$(dirname "$0")/../.."
dest=${1:-dist}
app="$dest/Computer Use.app"
mkdir -p "$app/Contents/MacOS"
nim c -d:release --hints:off --warnings:off -o:"$app/Contents/MacOS/computer_use_mcp" src/computer_use_mcp.nim
clang -fobjc-arc -O2 deploy/mac/main.m -o "$app/Contents/MacOS/ComputerUse" \
  -framework Cocoa -framework ApplicationServices -framework Security
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.ealfred1.computer-use</string>
  <key>CFBundleName</key><string>Computer Use</string>
  <key>CFBundleExecutable</key><string>ComputerUse</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Computer Use lists and switches your browser tabs when a connected assistant asks.</string>
</dict></plist>
PLIST
# A fixed certificate keeps the permissions you granted across rebuilds; ad-hoc loses them.
identity="${SIGN_IDENTITY:-$(cat .signing-identity 2>/dev/null)}"
identity="${identity:-$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/ {print $2; exit}')}"
codesign --force --sign "${identity:--}" "$app/Contents/MacOS/computer_use_mcp"
codesign --force --sign "${identity:--}" "$app"
echo "Built $app"
