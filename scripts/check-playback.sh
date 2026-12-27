#!/bin/bash
# Drives the real player and radio, muted, in a home folder of their own.
set -euo pipefail
cd "$(dirname "$0")/.."
CHECK_DIR=$(mktemp -d)
# Preferences are kept by bundle ID, whatever the home folder.
cleanup() {
    rm -rf "$CHECK_DIR"
    defaults delete com.limboy.magpie.checks >/dev/null 2>&1 || true
    rm -f "$HOME/Library/Preferences/com.limboy.magpie.checks.plist"
}
trap cleanup EXIT
mkdir -p "$CHECK_DIR/audio/album" "$CHECK_DIR/home/Library/Preferences"
ffmpeg -v error -f lavfi -i anullsrc=r=44100:cl=mono -t 30 "$CHECK_DIR/audio/long.wav"
ffmpeg -v error -f lavfi -i anullsrc=r=44100:cl=mono -t 2 "$CHECK_DIR/audio/elsewhere.wav"
for i in $(seq 0 19); do cp "$CHECK_DIR/audio/elsewhere.wav" "$CHECK_DIR/audio/album/$i.wav"; done
cat > "$CHECK_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.limboy.magpie.checks</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
# The models size the window from a constant that lives with the views.
echo 'import Foundation
enum LibraryLayout { static let songsMinimumWidth: CGFloat = 400 }' > "$CHECK_DIR/Layout.swift"
# Everything but the updater, which needs Sparkle.
SERVICES=$(ls Magpie/Services/*.swift | grep -v Updater.swift)
swiftc -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -module-cache-path "$CHECK_DIR/modules" -parse-as-library \
    "$CHECK_DIR/Layout.swift" Shared/*.swift Magpie/Models/*.swift $SERVICES Tests/PlaybackChecks.swift \
    -framework SwiftUI -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$CHECK_DIR/Info.plist" \
    -o "$CHECK_DIR/check"
CFFIXED_USER_HOME="$CHECK_DIR/home" "$CHECK_DIR/check" "$CHECK_DIR/audio" "$@"
