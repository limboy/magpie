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
    Magpie/Services/Storage.swift \
    Magpie/Models/RemoteTrack.swift Magpie/Models/ResolverPluginModels.swift \
    Magpie/Services/StreamProxyServer.swift Magpie/Services/ITunesPreviewResolver.swift \
    Magpie/Services/ResolverRegistry.swift Magpie/Services/JSPluginRuntime.swift \
    Magpie/Services/JSPluginResolver.swift Magpie/Services/ResolverPluginManager.swift \
    Magpie/Services/OnlineSearchStore.swift \
    Magpie/Services/TrackDownloader.swift Magpie/Services/Command.swift \
    Magpie/Services/YouTubeMusicResolver.swift Shared/SongMatcher.swift Shared/YouTubeMusic.swift \
    Tests/PluginChecks.swift \
    -o "$CHECK_DIR/check"
"$CHECK_DIR/check" "$CHECK_DIR/sample.m4a" "$(pwd)/Magpie/Resources/Sources" "$(pwd)/examples/resolvers/subsonic" "$@"
