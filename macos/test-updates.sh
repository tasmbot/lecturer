#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -swift-version 5 "$ROOT/macos/UpdateGate.swift" "$ROOT/macos/UpdateGateTests.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
swiftc "$ROOT/macos/VerifyUpdate.swift" -o "$TEST_DIR/verify"
"$ROOT/.venv/bin/python" - "$TEST_DIR/verify" "$TEST_DIR" <<'PY'
# RFC 8032, test vector 1: a valid signature of an empty message.
import base64
import subprocess
import sys
from pathlib import Path

verifier, directory = sys.argv[1:]
public = base64.b64encode(bytes.fromhex(
    "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
)).decode()
signature = base64.b64encode(bytes.fromhex(
    "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155"
    "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
)).decode()
message = Path(directory) / "message"
message.write_bytes(b"")
subprocess.run([verifier, str(message), public, signature], check=True, capture_output=True)
message.write_bytes(b"tampered")
assert subprocess.run([verifier, str(message), public, signature], capture_output=True).returncode != 0
print("Ed25519: valid signature accepted, modified payload rejected")
PY
