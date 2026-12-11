#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -swift-version 5 "$ROOT/macos/UpdateGate.swift" "$ROOT/macos/UpdateGateTests.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
