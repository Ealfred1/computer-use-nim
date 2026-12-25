#!/bin/sh
# Live desktop test on a real Mac. It only acts inside the window it opens itself,
# but it does move the mouse and type: leave both alone while it runs.
# usage: tests/mac/run.sh /path/to/computer_use_mcp [--person | --tools]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
app="$work/CU Test App.app"
mkdir -p "$app/Contents/MacOS"
clang -fobjc-arc -mmacosx-version-min=14.0 "$here/testapp.m" -framework Cocoa -o "$app/Contents/MacOS/cutest"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>cutest</string>
<key>CFBundleIdentifier</key><string>dev.cu.testapp</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign -s - -f "$app" 2>/dev/null
server=$1
shift
script=live.py
if [ "${1:-}" = --tools ]; then script=tools.py; shift; fi
python3 -I -u "$here/$script" "$server" "$app" "$work" "$@"
