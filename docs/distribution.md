# macOS distribution

Settings checks GitHub Releases on request and opens the release page when an update is available. Users install the new DMG. Optional EdDSA signatures and an appcast are available for external consumers.

The app enables Hardened Runtime with an empty entitlement dictionary. Core Graphics supplies window bounds. Optional Finder icon positions require macOS Accessibility consent, which users can revoke in System Settings. Checking for releases contacts api.github.com.

## Signing a notarized release

For a local release, install the Developer ID Application certificate, save an App Store Connect credential with xcrun notarytool store-credentials, and export DEVELOPER_ID_APPLICATION and NOTARY_PROFILE before running scripts/build-dmg.sh. The script signs the app and DMG, waits for notarization, staples the ticket and verifies the image.

For GitHub Actions, set the repository variable NOTARIZE_RELEASES=true. Configure these values before tagging:

| Kind | Name | Value |
| --- | --- | --- |
| Secret | DEVELOPER_ID_P12 | Base64 of the exported certificate and private key |
| Secret | DEVELOPER_ID_P12_PASSWORD | Export password |
| Secret | NOTARY_API_KEY_P8 | App Store Connect team API key in PEM format |
| Variable | DEVELOPER_ID_APPLICATION | Full signing identity |
| Variable | NOTARY_KEY_ID | API key ID |
| Variable | NOTARY_ISSUER | Team API issuer UUID |

Missing credentials or a rejected notarization stop publication when notarization is enabled. Development builds can use ad-hoc signing. The workflow computes checksums and optional Sparkle signatures after stapling. [Apple distribution guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
