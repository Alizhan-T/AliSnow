#!/usr/bin/env bash
# Builds a Universal (arm64 + x86_64) Release AliSnow.app, ad-hoc signs it and packages a DMG.
#
# Usage:
#   ./scripts/build-dmg.sh <version> [build-number]
#
# Environment (optional):
#   SPARKLE_PUBLIC_KEY   EdDSA public key written to Info.plist as SUPublicEDKey
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="AliSnow"
VERSION="${1:-1.0.0}"
VERSION="${VERSION#v}"

# Derive a monotonically increasing numeric build number from semver: MAJOR*10000 + MINOR*100 + PATCH
semver_to_build() {
  local core="${1%%[-+]*}"
  local major minor patch
  IFS='.' read -r major minor patch <<< "$core"
  echo $(( 10#${major:-0} * 10000 + 10#${minor:-0} * 100 + 10#${patch:-0} ))
}
BUILD_NUMBER="${2:-$(semver_to_build "$VERSION")}"
SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-}"

BUILD_DIR="$ROOT_DIR/build/ReleaseBuild"
DIST_DIR="$ROOT_DIR/dist"
STAGING_DIR="$BUILD_DIR/dmg-staging"
DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}.dmg"
APP_PATH="$BUILD_DIR/Build/Products/Release/${APP_NAME}.app"

echo "==> Building ${APP_NAME} ${VERSION} (build ${BUILD_NUMBER}) — Universal Release..."
xcodebuild \
  -project "$ROOT_DIR/${APP_NAME}.xcodeproj" \
  -scheme "$APP_NAME" \
  -configuration Release \
  -derivedDataPath "$BUILD_DIR" \
  -destination "generic/platform=macOS" \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  SPARKLE_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="" \
  build

if [ ! -d "$APP_PATH" ]; then
  echo "Error: Built app not found at $APP_PATH" >&2
  exit 1
fi

echo "==> Verifying Universal binary..."
ARCHS_FOUND="$(lipo -archs "$APP_PATH/Contents/MacOS/${APP_NAME}")"
echo "    Architectures: ${ARCHS_FOUND}"
for arch in arm64 x86_64; do
  if [[ " ${ARCHS_FOUND} " != *" ${arch} "* ]]; then
    echo "Error: ${arch} slice missing from binary" >&2
    exit 1
  fi
done

if [[ -n "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  codesign --force --options runtime --timestamp --entitlements "$ROOT_DIR/AliSnow/AliSnow.entitlements" --sign "$DEVELOPER_ID_APPLICATION" "$APP_PATH"
else
  codesign --force --options runtime --entitlements "$ROOT_DIR/AliSnow/AliSnow.entitlements" --sign - "$APP_PATH"
fi
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "==> Packaging DMG at $DMG_PATH..."
rm -rf "$STAGING_DIR" "$DMG_PATH"
mkdir -p "$STAGING_DIR" "$DIST_DIR"

cp -R "$APP_PATH" "$STAGING_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGING_DIR/Applications"

hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

rm -rf "$STAGING_DIR"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  bash "$ROOT_DIR/scripts/notarize-dmg.sh" "$DMG_PATH"
fi

echo "==> Done!"
echo "    Version: ${VERSION} (build ${BUILD_NUMBER})"
echo "    App:     $APP_PATH"
echo "    DMG:     $DMG_PATH"
echo ""
echo "To install locally right now:"
echo "    rm -rf /Applications/${APP_NAME}.app && cp -R \"$APP_PATH\" /Applications/${APP_NAME}.app"
