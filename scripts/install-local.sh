#!/usr/bin/env bash
# Builds a Release of the app with the local signing identity and installs it in /Applications.
# For daily use on this Mac only: the build is not notarized and cannot be sent to another Mac.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/build/local"
APP="$DERIVED/Build/Products/Release/Lucarne.app"

if ! xcodebuild -project "$ROOT/App/Lucarne.xcodeproj" -scheme Lucarne -configuration Release \
  -derivedDataPath "$DERIVED" build > "$DERIVED.log" 2>&1; then
  grep -E "error:" "$DERIVED.log" >&2 || tail -20 "$DERIVED.log" >&2
  echo "Build failed, full log: $DERIVED.log" >&2
  exit 1
fi

# A copy installed by TestFlight or the App Store belongs to root: only the App Store app may replace it.
if [ -d /Applications/Lucarne.app/Contents/_MASReceipt ]; then
  echo "/Applications/Lucarne.app was installed by TestFlight: update it from TestFlight, or delete it from the Finder first to use a local build." >&2
  exit 1
fi

# Quit the running copy so that the new one replaces it.
osascript -e 'quit app "Lucarne"' 2>/dev/null || true
for _ in 1 2 3 4 5; do pgrep -xq Lucarne || break; sleep 1; done
if pgrep -xq Lucarne; then
  echo "Lucarne is still running: an open sheet, or the confirmation asked while connections are open, blocks Quit. Quit it, then run this script again." >&2
  exit 1
fi
rm -rf /Applications/Lucarne.app
ditto "$APP" /Applications/Lucarne.app
codesign --verify --deep --strict /Applications/Lucarne.app
echo "Installed /Applications/Lucarne.app"
open /Applications/Lucarne.app
