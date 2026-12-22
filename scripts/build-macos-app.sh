#!/bin/zsh

set -euo pipefail

ROOT_DIR="${0:A:h:h}"
SYSTEM_XCODE="/Applications/Xcode.app/Contents/Developer"
EXTERNAL_XCODE="/Volumes/Disk/Applications/Xcode.app/Contents/Developer"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    for candidate in "$SYSTEM_XCODE" "$EXTERNAL_XCODE"; do
        if [[ -d "$candidate" ]]; then
            export DEVELOPER_DIR="$candidate"
            break
        fi
    done
fi

# Debug builds use several times the CPU of release builds during a class.
CONFIGURATION="${CONFIGURATION:-release}"

cd "$ROOT_DIR"
swift build --disable-sandbox -c "$CONFIGURATION" --product LingoSlateMac

BIN_DIR="$(swift build --disable-sandbox -c "$CONFIGURATION" --show-bin-path)"
# Only High accuracy mode uses MLX, which needs Apple Silicon and the Metal Toolchain.
MLX_METALLIB=""
if [[ "$(uname -m)" == "arm64" ]] && xcrun --find metal >/dev/null 2>&1; then
    MLX_METALLIB="$("$ROOT_DIR/scripts/build-mlx-metallib.sh")"
else
    print -u2 "Metal compiler or Apple Silicon not found: High accuracy mode will not work."
fi
APP_ICON="$("$ROOT_DIR/scripts/build-app-icon.sh")"
APP_DIR="$ROOT_DIR/.build/LingoSlate.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$ROOT_DIR/Resources/LingoSlate-Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$BIN_DIR/LingoSlateMac" "$MACOS_DIR/LingoSlate"
if [[ -n "$MLX_METALLIB" ]]; then
    cp "$MLX_METALLIB" "$MACOS_DIR/mlx.metallib"
fi
cp "$APP_ICON" "$RESOURCES_DIR/LingoSlate.icns"
chmod +x "$MACOS_DIR/LingoSlate"

codesign --force --deep --sign - --timestamp=none "$APP_DIR"
echo "$APP_DIR"
