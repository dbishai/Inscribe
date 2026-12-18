#!/bin/sh
# Packs Inscribe.app into a compressed, read-only disk image with an Applications link,
# so people can drag the app into place.
#
#   scripts/make-dmg.sh <path/to/Inscribe.app> <output.dmg>
#
# Environment:
#   SIGN_IDENTITY  A "Developer ID Application: …" identity. When set, the disk image is
#                  signed too, as notarization of a disk image expects.
set -eu

APP="$1"
DMG="$2"
[ -d "$APP" ] || { echo "error: no app at '$APP'" >&2; exit 1; }

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/Inscribe.app"
ln -s /Applications "$STAGING/Applications"

rm -f "$DMG"
# diskutil image replaces hdiutil's create/verify (deprecated in macOS 27); use whichever
# this macOS has.
if diskutil image create from --help >/dev/null 2>&1; then
    diskutil image create from --format UDZO --volumeName "Inscribe" "$STAGING" "$DMG" >/dev/null
else
    hdiutil create -volname "Inscribe" -srcfolder "$STAGING" -format UDZO -ov "$DMG" >/dev/null
fi

if [ -n "${SIGN_IDENTITY:-}" ]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
    codesign --verify --strict "$DMG"
fi
# Check the finished image: it must mount, and the app inside must still verify.
MOUNT="$STAGING/mount"
mkdir "$MOUNT"
if diskutil image attach --help >/dev/null 2>&1; then
    diskutil image attach --readOnly --nobrowse --mountPoint "$MOUNT" "$DMG" >/dev/null
else
    hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" "$DMG" >/dev/null
fi
status=0
codesign --verify --strict "$MOUNT/Inscribe.app" || status=$?
[ -L "$MOUNT/Applications" ] || status=1
diskutil eject "$MOUNT" >/dev/null 2>&1 || hdiutil detach -quiet "$MOUNT"
[ "$status" -eq 0 ] || { echo "error: $DMG doesn't contain a valid Inscribe.app" >&2; exit 1; }
echo "Built $DMG"
