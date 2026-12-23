#!/bin/zsh
# Starts a packaged app away from the build folder, quits it, and fails if it crashed.
# Usage: smoke-test-app.sh LingoSlate-macOS-<chip>.zip

set -euo pipefail

WORK_DIR="$(mktemp -d)"
ditto -x -k "$1" "$WORK_DIR"
codesign --verify --deep --strict "$WORK_DIR/LingoSlate.app"

# Resources that are found only in the build folder must not hide a broken package.
if [[ -d .build ]]; then
    mv .build "$WORK_DIR/build"
    trap 'mv "$WORK_DIR/build" .build' EXIT
fi

open "$WORK_DIR/LingoSlate.app"
sleep 20
pgrep -x LingoSlate >/dev/null || { print -u2 "The app is not running"; exit 1; }

osascript -e 'quit app "LingoSlate"'
for _ in {1..20}; do
    pgrep -x LingoSlate >/dev/null || break
    sleep 1
done
if pgrep -x LingoSlate >/dev/null; then print -u2 "The app did not quit"; exit 1; fi

REPORTS=(~/Library/Logs/DiagnosticReports/LingoSlate*(N))
if (( ${#REPORTS} )); then
    head -c 6000 "${REPORTS[1]}"
    exit 1
fi
print "Started and quit normally"
