#!/usr/bin/env bash
# The build machine must have a Developer ID Application identity in its keychain.
set -euo pipefail
dmg="$1"
: "${NOTARY_PROFILE:?Set the notarytool keychain profile name}"
: "${DEVELOPER_ID_APPLICATION:?Set the signing identity}"
codesign --force --timestamp --sign "$DEVELOPER_ID_APPLICATION" "$dmg"
xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
