#!/bin/bash
# Pin version and digest; an unexpected download must fail the build.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION=2.10.1
DIGEST=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
CACHE="$ROOT/.build-tools"
ARCHIVE="$CACHE/Sparkle-$VERSION.tar.xz"
DEST="$CACHE/sparkle-$VERSION"
mkdir -p "$CACHE"
if [[ ! -f "$ARCHIVE" ]]; then
    curl --fail --location --silent --show-error \
        "https://github.com/sparkle-project/Sparkle/releases/download/$VERSION/Sparkle-$VERSION.tar.xz" -o "$ARCHIVE.tmp"
    mv "$ARCHIVE.tmp" "$ARCHIVE"
fi
echo "$DIGEST  $ARCHIVE" | shasum -a 256 -c - >&2
if [[ ! -d "$DEST/Sparkle.framework" ]]; then
    mkdir -p "$DEST"
    tar -xJf "$ARCHIVE" -C "$DEST"
fi
echo "$DEST"
