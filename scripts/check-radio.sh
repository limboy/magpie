#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
CHECK_DIR=$(mktemp -d)
trap 'rm -rf "$CHECK_DIR"' EXIT
swiftc -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -module-cache-path "$CHECK_DIR/modules" -parse-as-library \
    Magpie/Models/Chapter.swift Magpie/Models/Track.swift Magpie/Services/AudioFiles.swift \
    Magpie/Models/RemoteTrack.swift Magpie/Models/RadioModels.swift \
    Shared/SongMatcher.swift Magpie/Services/TrackDetails.swift Magpie/Services/TrackMatcher.swift \
    Magpie/Services/LocalLibraryResolver.swift Magpie/Services/GraphRadioRecommender.swift \
    Tests/RadioChecks.swift \
    -o "$CHECK_DIR/check"
"$CHECK_DIR/check" "$@"
