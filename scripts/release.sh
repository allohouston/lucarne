#!/usr/bin/env bash
# Local release script: archive, Developer ID export, notarization, DMG.
# Reads its settings from the environment. No secret is stored in the repository.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/release.sh [--appstore] [--no-github] [--any-branch] [--help]

Builds a Release archive of the app and produces a notarized, stapled .dmg
(Developer ID distribution). All outputs go to build/release/.

Environment variables:
  TEAM_ID         Apple Developer team ID (required, e.g. ABCDE12345).
  NOTARY_PROFILE  Keychain profile created with `xcrun notarytool store-credentials`
                  (required unless --appstore is used).
  SCHEME          Xcode scheme to archive (default: Lucarne).
  APP_NAME        Name of the .app and .dmg, without extension
                  (default: read from the archive).

Default flow (Developer ID):
  1. xcodebuild archive (Release)
  2. export with method developer-id
  3. notarytool submit --wait, then stapler staple on the .app
  4. build the laid-out .dmg (scripts/make-dmg.sh), sign it, notarize it and staple it

Options:
  --appstore  App Store Connect flow instead of Developer ID: archive, then
              `xcodebuild -exportArchive` with method app-store-connect and
              destination upload, which sends the build to App Store Connect
              (TestFlight). Uses the Apple account signed in to Xcode. No
              notarization and no .dmg. NOTARY_PROFILE is not needed.
  --no-github Do not tag the version nor publish the GitHub release.
  --any-branch
              Build from the current branch instead of release/<MARKETING_VERSION>
              (a local trial; never for a build sent to testers).
  --help      Show this help.

Releases are built from a release branch, never from main or a feature branch:
  git switch -c release/<version> main   # bump MARKETING_VERSION, write CHANGELOG.md
  git push -u origin release/<version>
  TEAM_ID=... scripts/release.sh --appstore
  # once testers are happy: open a pull request release/<version> → main
Fixes found during the beta are committed on the release branch, with a new
version, then merged back into main with it.

After a successful build, scripts/github-release.sh tags v<MARKETING_VERSION>
on HEAD and publishes the GitHub release with its CHANGELOG.md section as
notes (and the .dmg attached in the Developer ID flow).

One-time setup of the notarization profile (prompts for the credentials,
stores them in the login keychain):
  xcrun notarytool store-credentials "<profile-name>" \
      --apple-id "<apple-id>" --team-id "<TEAM_ID>"

Example:
  TEAM_ID=ABCDE12345 NOTARY_PROFILE=my-notary scripts/release.sh
  TEAM_ID=ABCDE12345 scripts/release.sh --appstore
EOF
}

die() {
  echo "error: $*" >&2
  exit 1
}

log() {
  echo "==> $*"
}

APPSTORE=0
GITHUB=1
ANY_BRANCH=0
for arg in "$@"; do
  case "$arg" in
    --appstore) APPSTORE=1 ;;
    --no-github) GITHUB=0 ;;
    --any-branch) ANY_BRANCH=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $arg" ;;
  esac
done

# --- Preflight: stop early with a clear message --------------------------------

if [ -z "${TEAM_ID:-}" ]; then
  die "TEAM_ID is not set.
Set it to your Apple Developer team ID (Apple Developer account > Membership), e.g.:
  TEAM_ID=ABCDE12345 NOTARY_PROFILE=<profile> scripts/release.sh"
fi

# A build for testers comes from release/<MARKETING_VERSION>, so that main only gets it through a pull request.
VERSION="$(awk -F' = ' '/MARKETING_VERSION = / { gsub(/[; ]/, "", $2); print $2; exit }' "$(dirname "$0")/../App/Lucarne.xcodeproj/project.pbxproj")"
BRANCH="$(git -C "$(dirname "$0")/.." rev-parse --abbrev-ref HEAD)"
if [ "$ANY_BRANCH" -eq 0 ] && [ "$BRANCH" != "release/$VERSION" ]; then
  die "releases are built from the branch release/$VERSION (now on $BRANCH).
Create it from main, with the version bumped and its CHANGELOG.md section written:
  git switch -c release/$VERSION main && git push -u origin release/$VERSION
For a local trial only: scripts/release.sh --any-branch"
fi
if [ "$ANY_BRANCH" -eq 1 ]; then GITHUB=0; fi

SCHEME="${SCHEME:-Lucarne}"
APP_NAME="${APP_NAME:-}"

command -v xcodebuild >/dev/null 2>&1 || die "xcodebuild not found. Install Xcode and run: xcode-select --switch /Applications/Xcode.app"

if [ "$APPSTORE" -eq 0 ]; then
  if [ -z "${NOTARY_PROFILE:-}" ]; then
    die "NOTARY_PROFILE is not set.
Create a notarytool keychain profile once with:
  xcrun notarytool store-credentials \"<profile-name>\" --apple-id \"<apple-id>\" --team-id \"$TEAM_ID\"
then run: NOTARY_PROFILE=<profile-name> TEAM_ID=$TEAM_ID scripts/release.sh"
  fi
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    die "notarytool profile \"$NOTARY_PROFILE\" is missing or invalid.
Create it with:
  xcrun notarytool store-credentials \"$NOTARY_PROFILE\" --apple-id \"<apple-id>\" --team-id \"$TEAM_ID\"
(it prompts for an app-specific password, generated at appleid.apple.com)"
  fi
fi

# --- Paths -----------------------------------------------------------------------

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
PROJECT="App/Lucarne.xcodeproj"
OUT="$ROOT/build/release"
ARCHIVE="$OUT/$SCHEME.xcarchive"
EXPORT_DIR="$OUT/export"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/release.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$OUT"
rm -rf "$ARCHIVE" "$EXPORT_DIR"

# --- Helpers -----------------------------------------------------------------------

# write_export_options <method> <destination>
write_export_options() {
  cat > "$TMP/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>$1</string>
  <key>destination</key>
  <string>$2</string>
  <key>teamID</key>
  <string>$TEAM_ID</string>
  <key>signingStyle</key>
  <string>$3</string>
$4</dict>
</plist>
EOF
}

# notarize <file>: submit, wait, fail unless Accepted.
notarize() {
  local file="$1" result="$TMP/notary.txt" id
  log "Notarizing $(basename "$file") (this can take several minutes)"
  xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1 | tee "$result"
  if ! grep -q "status: Accepted" "$result"; then
    id="$(awk '/^ *id:/ { print $2; exit }' "$result")"
    die "notarization of $(basename "$file") was not accepted.
Inspect the log with: xcrun notarytool log ${id:-<submission-id>} --keychain-profile \"$NOTARY_PROFILE\""
  fi
}

# staple <path>: attach the notarization ticket and check it.
staple() {
  log "Stapling $(basename "$1")"
  xcrun stapler staple "$1"
  xcrun stapler validate "$1"
}

# publish_github_release [file ...]: tag the version and publish the GitHub release (scripts/github-release.sh).
# The build is already done at this point: a failure here is reported without failing the release.
publish_github_release() {
  [ "$GITHUB" -eq 1 ] || return 0
  "$ROOT/scripts/github-release.sh" "$@" || echo "warning: GitHub release not published; fix the error above, then run scripts/github-release.sh $*" >&2
}

# --- Archive -----------------------------------------------------------------------

# The project signs with the self-signed "MongoExplorer Local" identity, used by
# scripts/install-local.sh. A release overrides it: Developer ID signs manually
# (the entitlements need no provisioning profile), and the App Store flow lets
# Xcode manage certificates and profiles.
if [ "$APPSTORE" -eq 1 ]; then
  SIGNING=(CODE_SIGN_STYLE=Automatic "CODE_SIGN_IDENTITY=Apple Development" -allowProvisioningUpdates)
else
  SIGNING=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=Developer ID Application" PROVISIONING_PROFILE_SPECIFIER=)
fi

# Each upload to App Store Connect needs a build number of its own: the date and time, always increasing.
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"

log "Archiving scheme $SCHEME (Release), build $BUILD_NUMBER"
xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination "generic/platform=macOS" \
  -archivePath "$ARCHIVE" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  "${SIGNING[@]}"

# --- App Store Connect -------------------------------------------------------------

if [ "$APPSTORE" -eq 1 ]; then
  # Xcode signs the Swift packages' resource bundles at archive time with the development certificate and the
  # export does not sign them again: App Store Connect then refuses the build (ITMS-90284). Sign them with the
  # distribution certificate first; the export signs the app around them.
  DISTRIBUTION="$(security find-identity -v -p codesigning | awk -v team="($TEAM_ID)" '/Apple Distribution/ && index($0, team) { print $2; exit }')"
  [ -n "$DISTRIBUTION" ] || die "no \"Apple Distribution\" certificate for team $TEAM_ID in the keychain (Xcode > Settings > Accounts > Manage Certificates)."
  for bundle in "$ARCHIVE"/Products/Applications/*.app/Contents/Resources/*.bundle; do
    [ -d "$bundle" ] || continue
    codesign --force --sign "$DISTRIBUTION" --timestamp=none "$bundle"
  done
  write_export_options "app-store-connect" "upload" "automatic" ""
  log "Exporting and uploading to App Store Connect"
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportOptionsPlist "$TMP/ExportOptions.plist" \
    -exportPath "$EXPORT_DIR" \
    -allowProvisioningUpdates
  log "Upload sent. Check the build in App Store Connect > TestFlight."
  publish_github_release
  exit 0
fi

# --- Developer ID export -------------------------------------------------------------

write_export_options "developer-id" "export" "manual" "  <key>signingCertificate</key>
  <string>Developer ID Application</string>
"
log "Exporting with Developer ID"
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$TMP/ExportOptions.plist" \
  -exportPath "$EXPORT_DIR"

if [ -z "$APP_NAME" ]; then
  APP_PATH="$(find "$EXPORT_DIR" -maxdepth 1 -name '*.app' | head -n 1)"
  [ -n "$APP_PATH" ] || die "no .app found in $EXPORT_DIR"
  APP_NAME="$(basename "$APP_PATH" .app)"
else
  APP_PATH="$EXPORT_DIR/$APP_NAME.app"
  [ -d "$APP_PATH" ] || die "$APP_PATH not found. Check APP_NAME (the .app in $EXPORT_DIR is named differently)."
fi

# --- Notarize the app ----------------------------------------------------------------

ditto -c -k --keepParent "$APP_PATH" "$TMP/$APP_NAME.zip"
notarize "$TMP/$APP_NAME.zip"
# The zip is only the upload container: the ticket is stapled to the .app itself.
staple "$APP_PATH"
spctl --assess --type execute --verbose "$APP_PATH"

# --- DMG -----------------------------------------------------------------------------

DMG="$OUT/$APP_NAME.dmg"
log "Creating $DMG"
"$ROOT/scripts/make-dmg.sh" "$APP_PATH" "$DMG"

IDENTITY="$(security find-identity -v -p codesigning | awk -v team="($TEAM_ID)" '/Developer ID Application/ && index($0, team) { print $2; exit }')"
[ -n "$IDENTITY" ] || die "no \"Developer ID Application\" certificate for team $TEAM_ID in the keychain, cannot sign the .dmg."
codesign --force --timestamp --sign "$IDENTITY" "$DMG"

notarize "$DMG"
staple "$DMG"

log "Done: $DMG"
publish_github_release "$DMG"
