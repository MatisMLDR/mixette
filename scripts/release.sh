#!/bin/zsh
# Build a release of Mixette: Release build signed with the Developer ID, a DMG with the app and an
# Applications link, notarized and stapled. With --publish, also tag the version and publish a
# GitHub release with the DMG attached and the CHANGELOG section as notes.
#
# Usage: scripts/release.sh [--publish]
#
# Before running it:
#   1. Set the version in project.yml (CFBundleShortVersionString, and raise CFBundleVersion).
#   2. Add a "## [x.y.z]" section to CHANGELOG.md. It becomes the release notes.
#   3. Commit both.
#
# Notarization uses a notarytool keychain profile, NOTARY_PROFILE (default: notary), created once with:
#   xcrun notarytool store-credentials notary --apple-id <Apple ID> --team-id D9FCRQ6TA6
# SKIP_NOTARIZE=1 builds a DMG that is signed but not notarized, for local tests only.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

PUBLISH=0
[[ "${1:-}" == "--publish" ]] && PUBLISH=1
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"
SIGN_ID="Developer ID Application"
VERSION=$(awk -F'"' '/CFBundleShortVersionString/ {print $2; exit}' project.yml)
TAG="v$VERSION"
APP=build/release/Build/Products/Release/Mixette.app
DMG="dist/Mixette-$VERSION.dmg"

die() { print -u2 "error: $*"; exit 1; }

[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || die "no x.y.z version in project.yml"
# The CHANGELOG section for this version, without its heading.
NOTES=$(awk -v v="$VERSION" '
  $0 ~ "^## \\[" v "\\]" { on = 1; next }
  on && /^## \[/ { exit }
  on { print }' CHANGELOG.md | sed -e '/./,$!d')
[[ -n "$NOTES" ]] || die "CHANGELOG.md has no section for $VERSION"
if (( PUBLISH )); then
  [[ -z "$(git status --porcelain)" ]] || die "commit your changes first"
  git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists"
  [[ "${SKIP_NOTARIZE:-0}" == 1 ]] && die "a published DMG must be notarized"
fi

print "→ Building Mixette $VERSION"
xcodegen generate --quiet
# Notarization needs a secure timestamp: the project signs without one to keep local builds offline.
xcodebuild -project Mixette.xcodeproj -scheme Mixette -configuration Release \
  -derivedDataPath build/release -destination 'platform=macOS,arch=arm64' \
  OTHER_CODE_SIGN_FLAGS="--timestamp" build \
  | grep -E "error:|warning:|BUILD (SUCCEEDED|FAILED)" | grep -v "appintentsmetadataprocessor"
codesign --verify --deep --strict "$APP"
codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -q "get-task-allow" \
  && die "the app has the get-task-allow entitlement, notarization would reject it"

print "→ Packaging $DMG"
STAGE=$(mktemp -d)
trap 'hdiutil detach -quiet "$STAGE/mnt" 2>/dev/null || true; rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/root/.background" dist
ditto "$APP" "$STAGE/root/Mixette.app"
ln -s /Applications "$STAGE/root/Applications"
cp Packaging/dmg-background.tiff "$STAGE/root/.background/background.tiff"
hdiutil create -quiet -volname Mixette -srcfolder "$STAGE/root" -fs HFS+ -format UDRW -ov "$STAGE/rw.dmg"
mkdir "$STAGE/mnt"
hdiutil attach -quiet -readwrite -noverify -noautoopen -mountpoint "$STAGE/mnt" "$STAGE/rw.dmg"
# Window layout, saved in the volume's .DS_Store. Finder asks once for the Automation grant.
if ! osascript - "$STAGE/mnt" <<'APPLESCRIPT'
on run argv
  tell application "Finder"
    set dmg to (POSIX file (item 1 of argv) as alias)
    open dmg
    set win to container window of dmg
    set current view of win to icon view
    set toolbar visible of win to false
    set statusbar visible of win to false
    set pathbar visible of win to false
    set bounds of win to {200, 120, 860, 520}
    set opts to icon view options of win
    set arrangement of opts to not arranged
    set icon size of opts to 128
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff" of dmg
    set position of item "Mixette.app" of dmg to {180, 190}
    set position of item "Applications" of dmg to {480, 190}
    -- Closing and reopening makes Finder write the window size to .DS_Store.
    close win
    open dmg
    update dmg without registering applications
    delay 2
    close container window of dmg
  end tell
end run
APPLESCRIPT
then
  print -u2 "warning: Finder layout skipped, the DMG opens with the default view"
fi
chflags hidden "$STAGE/mnt/.background" 2>/dev/null || true
sync
hdiutil detach -quiet "$STAGE/mnt"
rm -f "$DMG"
hdiutil convert -quiet "$STAGE/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG"
codesign --sign "$SIGN_ID" --timestamp "$DMG"

if [[ "${SKIP_NOTARIZE:-0}" == 1 ]]; then
  print -u2 "warning: not notarized, macOS will block the first launch on other Macs"
else
  print "→ Notarizing (a few minutes)"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature -v "$DMG"
fi
shasum -a 256 "$DMG"

if (( PUBLISH )); then
  print "→ Publishing $TAG"
  git tag -a "$TAG" -m "Mixette $VERSION"
  git push origin HEAD "$TAG"
  gh release create "$TAG" "$DMG" --title "Mixette $VERSION" --notes "$NOTES"
fi
print "→ $DMG"
