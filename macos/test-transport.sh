#!/bin/bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/private/tmp}/lecturer-transport-XXXXXX")"
swiftc -parse-as-library -swift-version 5 \
    "$REPO_DIR/macos/PCMTransport.swift" "$REPO_DIR/macos/PCMTransportTests.swift" \
    -o "$TEST_DIR/PCMTransportTests"
"$TEST_DIR/PCMTransportTests"
