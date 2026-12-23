#!/bin/bash
# Writes install.sh for a release, with the checksum of each package.
# Usage: make-installer.sh <tag> <folder with the packages>

set -euo pipefail

TAG="$1"
DIST="$2"

checksum() {
    if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi \
        | awk '{print $1}'
}

APPLE_SILICON="$(checksum "$DIST/LingoSlate-macOS-AppleSilicon.zip")"
INTEL="$(checksum "$DIST/LingoSlate-macOS-Intel.zip")"
sed -e "s|@TAG@|$TAG|" \
    -e "s|@SHA256_APPLE_SILICON@|$APPLE_SILICON|" \
    -e "s|@SHA256_INTEL@|$INTEL|" \
    "$(dirname "$0")/install-release.sh" > "$DIST/install.sh"
if grep -q '@[A-Z0-9_]*@' "$DIST/install.sh"; then
    echo "install.sh still has placeholders" >&2
    exit 1
fi
