#!/usr/bin/env bash
# Tags the current version and publishes it as a GitHub release, notes taken from CHANGELOG.md.
# Called by scripts/release.sh after a successful build; can also be run on its own.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/github-release.sh [file-to-attach ...]

Reads MARKETING_VERSION from the Xcode project (e.g. 0.3.2), then:
  1. creates the annotated tag v<version> on HEAD and pushes it
     (if the tag already exists, it must point to HEAD);
  2. creates the GitHub release "Lucarne <version>" with the CHANGELOG.md
     section "## [<version>]" as notes, marked as latest;
     if the release already exists, it is left as is;
  3. attaches the given files (e.g. build/release/Lucarne.dmg), replacing
     files of the same name.

Requires a clean working tree, HEAD pushed to origin, the gh CLI signed in,
and a CHANGELOG.md section for the version.
EOF
}

die() {
  echo "error: $*" >&2
  exit 1
}

log() {
  echo "==> $*"
}

case "${1:-}" in -h|--help) usage; exit 0 ;; esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

command -v gh >/dev/null 2>&1 || die "gh not found (brew install gh, then gh auth login)."

VERSION="$(awk -F' = ' '/MARKETING_VERSION = / { gsub(/[; ]/, "", $2); print $2; exit }' App/Lucarne.xcodeproj/project.pbxproj)"
[ -n "$VERSION" ] || die "MARKETING_VERSION not found in App/Lucarne.xcodeproj/project.pbxproj"
TAG="v$VERSION"

NOTES="$(awk -v v="$VERSION" 'index($0, "## [" v "]") == 1 { f = 1; next } /^## \[/ && f { exit } f' CHANGELOG.md)"
[ -n "$(echo "$NOTES" | tr -d '[:space:]')" ] || die "no \"## [$VERSION]\" section in CHANGELOG.md: write it before releasing."

[ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes: commit them so that $TAG matches the released build."

HEAD="$(git rev-parse HEAD)"
git fetch -q origin
git branch -r --contains "$HEAD" | grep -q . || die "HEAD is not pushed to origin: push it first."

if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  [ "$(git rev-parse "$TAG^{commit}")" = "$HEAD" ] || die "tag $TAG already exists on another commit: bump MARKETING_VERSION and add a CHANGELOG section."
else
  log "Tagging $TAG"
  git tag -a "$TAG" -m "Lucarne $VERSION"
fi
git push -q origin "refs/tags/$TAG"

if gh release view "$TAG" >/dev/null 2>&1; then
  log "GitHub release $TAG already exists"
else
  log "Creating GitHub release $TAG"
  gh release create "$TAG" --verify-tag --title "Lucarne $VERSION" --notes "$NOTES" --latest
fi

if [ "$#" -gt 0 ]; then
  log "Attaching $*"
  gh release upload "$TAG" "$@" --clobber
fi

log "Release: $(gh release view "$TAG" --json url -q .url)"
