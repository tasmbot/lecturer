#!/bin/bash
# Local native shell linked to this checkout and its existing Python venv.
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$REPO_DIR/dist/Lecturer.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" "$REPO_DIR/macos/Lecturer.swift" -o "$APP_DIR/Contents/MacOS/Lecturer" -framework AppKit -framework SwiftUI
"$REPO_DIR/.venv/bin/python" - "$APP_DIR" "$REPO_DIR" <<'PY'
import plistlib
import sys
from pathlib import Path

app, repo = sys.argv[1:]
with (Path(app) / 'Contents/Info.plist').open('wb') as stream:
    plistlib.dump({
        'CFBundleIdentifier': 'com.lecturer.menubar.dev',
        'CFBundleName': 'Lecturer',
        'CFBundleExecutable': 'Lecturer',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': '0.3.0',
        'CFBundleVersion': '3',
        'LSMinimumSystemVersion': '13.0',
        'LSUIElement': True,
        'NSMicrophoneUsageDescription': 'Lecturer records your microphone to transcribe meetings.',
        'LecturerRepository': repo,
    }, stream)
PY
codesign --force --sign - "$APP_DIR"
echo "Built: $APP_DIR"
echo "Launch: open \"$APP_DIR\""
