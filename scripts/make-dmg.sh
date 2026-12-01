#!/bin/bash
# Builds a compressed .dmg around an .app, with a laid-out install window: background that
# invites to drag the app onto the Applications link, fixed window size, icon positions.
#
#     scripts/make-dmg.sh <path/to/App.app> <output.dmg>
#
# The layout goes through Finder (AppleScript): the first run asks to let the terminal control
# Finder. Signing and notarizing the .dmg stay in scripts/release.sh.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

[ $# -eq 2 ] || die "usage: scripts/make-dmg.sh <path/to/App.app> <output.dmg>"
APP_PATH="${1%/}"
DMG="$2"
[ -d "$APP_PATH" ] || die "$APP_PATH not found"
APP_NAME="$(basename "$APP_PATH" .app)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Finder addresses the volume by name: a volume already mounted under the same name would
# make it lay out the wrong window.
[ ! -e "/Volumes/$APP_NAME" ] || die "a volume named \"$APP_NAME\" is already mounted (an older .dmg, maybe with the app still running from it). Quit the app, eject the volume, then run again."

WORK="$(mktemp -d "${TMPDIR:-/tmp}/make-dmg.XXXXXX")"
DEVICE=""
cleanup() {
  [ -z "$DEVICE" ] || hdiutil detach -force "$DEVICE" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "==> Drawing the .dmg background"
swift "$ROOT/scripts/make-dmg-background.swift" "$WORK/art"
mkdir -p "$WORK/stage/.background"
tiffutil -cathidpicheck "$WORK/art/background.png" "$WORK/art/background@2x.png" \
  -out "$WORK/stage/.background/background.tiff" >/dev/null
ditto "$APP_PATH" "$WORK/stage/$APP_NAME.app"
ln -s /Applications "$WORK/stage/Applications"

echo "==> Laying out the window"
hdiutil create -volname "$APP_NAME" -srcfolder "$WORK/stage" -fs HFS+ -format UDRW -ov "$WORK/rw.dmg" >/dev/null
ATTACH="$(hdiutil attach -readwrite -noverify -noautoopen "$WORK/rw.dmg")"
DEVICE="$(echo "$ATTACH" | awk '/Apple_HFS/ { print $1; exit }')"
MOUNT="$(echo "$ATTACH" | awk -F '\t' '/Apple_HFS/ { print $NF; exit }')"
[ "$MOUNT" = "/Volumes/$APP_NAME" ] || die "the volume mounted at \"$MOUNT\" instead of /Volumes/$APP_NAME"

# Window content is 640 × 400 like the background; the extra height is the title bar.
osascript <<EOF
tell application "Finder"
  tell disk "$APP_NAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {200, 120, 840, 548}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 112
    set text size of viewOptions to 13
    set background picture of viewOptions to file ".background:background.tiff"
    set extension hidden of item "$APP_NAME.app" to true
    set position of item "$APP_NAME.app" of container window to {160, 205}
    set position of item "Applications" of container window to {480, 205}
    update without registering applications
    delay 1
    close
  end tell
end tell
EOF

# Let Finder write .DS_Store, then drop what macOS added on its own.
sync
sleep 1
rm -rf "$MOUNT/.fseventsd" "$MOUNT/.Trashes"
diskutil eject "$DEVICE" >/dev/null
DEVICE=""

echo "==> Compressing $DMG"
rm -f "$DMG"
hdiutil convert "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
