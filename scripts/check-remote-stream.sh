#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
CHECK_DIR=$(mktemp -d)
trap 'rm -rf "$CHECK_DIR"' EXIT
ffmpeg -v error -f lavfi -i "sine=frequency=440:duration=3" -c:a aac -b:a 128k -movflags +faststart "$CHECK_DIR/sample.m4a"
swiftc -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -module-cache-path "$CHECK_DIR/modules" -parse-as-library \
    Magpie/Models/Chapter.swift Magpie/Models/Track.swift Magpie/Services/AudioFiles.swift \
    Magpie/Models/RemoteTrack.swift Magpie/Services/EphemeralTrackStore.swift \
    Magpie/Services/StreamProxyServer.swift Magpie/Services/ITunesPreviewResolver.swift \
    Magpie/Services/ResolverRegistry.swift Tests/RemoteStreamChecks.swift \
    -o "$CHECK_DIR/check"
"$CHECK_DIR/check" "$CHECK_DIR/sample.m4a" "$@"
