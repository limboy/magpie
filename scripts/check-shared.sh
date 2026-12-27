#!/bin/bash
# The code both apps share, in Shared/.
set -euo pipefail
cd "$(dirname "$0")/.."
CHECK_DIR=$(mktemp -d)
trap 'rm -rf "$CHECK_DIR"' EXIT
swiftc -swift-version 6 -default-isolation MainActor \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -module-cache-path "$CHECK_DIR/modules" -parse-as-library \
    Shared/*.swift Tests/SharedChecks.swift \
    -o "$CHECK_DIR/check"
"$CHECK_DIR/check" "$@"
