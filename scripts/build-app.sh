#!/bin/sh
# Builds Inscribe.app from Inscribe.xcodeproj: a universal (Apple silicon and Intel)
# Release build, with its icon and Info.plist from the app target.
#
#   scripts/build-app.sh [version] [build-number]
#
# Environment:
#   SIGN_IDENTITY  A "Developer ID Application: …" identity to sign with, using the hardened
#                  runtime and a secure timestamp (needed for notarization). Without it the
#                  app is signed ad hoc, which runs on this Mac but is blocked by Gatekeeper
#                  elsewhere.
#   OUT            Output folder. Defaults to .build/app.
set -eu
cd "$(dirname "$0")/.."

VERSION="${1:-0.0.0}"
BUILD="${2:-1}"
OUT="${OUT:-.build/app}"
APP="$OUT/Inscribe.app"
DERIVED=".build/xcode"

case "$VERSION" in
    *[!0-9A-Za-z.+-]* | "") echo "error: bad version '$VERSION'" >&2; exit 1 ;;
esac
case "$BUILD" in
    *[!0-9.]* | "") echo "error: bad build number '$BUILD'" >&2; exit 1 ;;
esac

echo "Building Inscribe $VERSION ($BUILD)…"
xcodebuild build \
    -project Inscribe.xcodeproj -scheme Inscribe -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
    ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
    MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
    -quiet

rm -rf "$APP"
mkdir -p "$OUT"
ditto "$DERIVED/Build/Products/Release/Inscribe.app" "$APP"

if [ -n "${SIGN_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
    echo "warning: SIGN_IDENTITY not set; signing ad hoc. Gatekeeper will block this build on other Macs." >&2
    codesign --force --options runtime --sign - "$APP"
fi
codesign --verify --strict "$APP"

lipo -archs "$APP/Contents/MacOS/Inscribe"
echo "Built $APP"
