#!/bin/bash
# Default: standalone app with bundled Python. --local is a fast dev build.
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SPARKLE_DIR="$(bash "$REPO_DIR/macos/fetch-sparkle.sh")"
MODE="${1:---standalone}"
if [[ "$MODE" != "--local" && "$MODE" != "--standalone" ]]; then
    echo "Usage: bash macos/build.sh [--standalone|--local]" >&2
    exit 2
fi
# A fresh staging directory avoids accidentally shipping stale helpers or .env.
STAGING_DIR="$(mktemp -d "$REPO_DIR/dist-build-XXXXXX")"
APP_DIR="$STAGING_DIR/Lecturer.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
if [[ "$MODE" == "--standalone" ]]; then
    "$REPO_DIR/.venv/bin/python" -m PyInstaller --noconfirm \
        --distpath "$STAGING_DIR/python" --workpath "$STAGING_DIR/work" \
        "$REPO_DIR/macos/backend.spec"
    mkdir -p "$APP_DIR/Contents/Helpers"
    cp -R "$STAGING_DIR/python/LecturerWorker.app" "$APP_DIR/Contents/Helpers/"
fi
cp "$REPO_DIR/.env.example" "$APP_DIR/Contents/Resources/Config.example"
cp "$REPO_DIR/THIRD_PARTY_NOTICES.md" "$APP_DIR/Contents/Resources/THIRD_PARTY_NOTICES.md"
mkdir -p "$APP_DIR/Contents/Helpers"
swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos13.0" "$REPO_DIR/macos/Capture.swift" "$REPO_DIR/macos/PCMTransport.swift" -o "$APP_DIR/Contents/Helpers/LecturerCapture" -framework AVFoundation -framework CoreAudio
codesign --force --sign - --identifier com.lecturer.capture.dev "$APP_DIR/Contents/Helpers/LecturerCapture"
ICONSET="$STAGING_DIR/Lecturer.iconset"
mkdir -p "$ICONSET"
swift "$REPO_DIR/macos/Icon.swift" "$STAGING_DIR/icon.png"
for SIZE in 16 32 128 256 512; do
    sips -z "$SIZE" "$SIZE" "$STAGING_DIR/icon.png" --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null
    DOUBLE=$((SIZE * 2))
    sips -z "$DOUBLE" "$DOUBLE" "$STAGING_DIR/icon.png" --out "$ICONSET/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP_DIR/Contents/Resources/Lecturer.icns"
mkdir -p "$APP_DIR/Contents/Frameworks"
ditto "$SPARKLE_DIR/Sparkle.framework" "$APP_DIR/Contents/Frameworks/Sparkle.framework"
cp "$SPARKLE_DIR/LICENSE" "$APP_DIR/Contents/Resources/Sparkle-LICENSE"
# Swift requires the file containing top-level application startup to be main.swift.
cp "$REPO_DIR/macos/Lecturer.swift" "$STAGING_DIR/main.swift"
swiftc -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
    "$STAGING_DIR/main.swift" "$REPO_DIR/macos/Updates.swift" "$REPO_DIR/macos/UpdateGate.swift" \
    -F "$SPARKLE_DIR" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$APP_DIR/Contents/MacOS/Lecturer" -framework AppKit -framework SwiftUI
"$REPO_DIR/.venv/bin/python" - "$APP_DIR" "$REPO_DIR" "$MODE" <<'PY'
import plistlib
import json
import sys
import wave
from pathlib import Path

app, repo, mode = sys.argv[1:]
updates = json.loads((Path(repo) / 'macos/update-config.json').read_text())
with wave.open(str(Path(app) / 'Contents/Resources/Silence.wav'), 'wb') as silence:
    silence.setnchannels(2)
    silence.setsampwidth(2)
    silence.setframerate(48000)
    silence.writeframes(bytes(48000 * 4))
with (Path(app) / 'Contents/Info.plist').open('wb') as stream:
    plistlib.dump({
        'CFBundleIdentifier': 'com.lecturer.menubar.dev',
        'CFBundleName': 'Lecturer',
        'CFBundleExecutable': 'Lecturer',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': updates['version'],
        'CFBundleVersion': updates['build'],
        'SUFeedURL': updates['feed'],
        'SUPublicEDKey': updates['public_key'],
        'SUEnableAutomaticChecks': True,
        'SUAutomaticallyUpdate': False,
        'SUScheduledCheckInterval': 86400,
        'CFBundleIconFile': 'Lecturer.icns',
        'LSMinimumSystemVersion': '13.0',
        'LSUIElement': True,
        'NSMicrophoneUsageDescription': 'Lecturer records your microphone to transcribe meetings.',
        'NSAudioCaptureUsageDescription': 'Lecturer records system audio to transcribe the other side of a meeting.',
        **({'LecturerRepository': repo} if mode == '--local' else {}),
    }, stream)
PY
codesign --force --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
# Keep any previous build recoverable; never overwrite a potentially running app.
mkdir -p "$REPO_DIR/dist"
if [[ -e "$REPO_DIR/dist/Lecturer.app" ]]; then
    mv "$REPO_DIR/dist/Lecturer.app" "$STAGING_DIR/Previous-Lecturer.app"
fi
mv "$APP_DIR" "$REPO_DIR/dist/Lecturer.app"
APP_DIR="$REPO_DIR/dist/Lecturer.app"
echo "Built: $APP_DIR"
echo "Build files and previous app: $STAGING_DIR"
echo "Launch: open \"$APP_DIR\""
