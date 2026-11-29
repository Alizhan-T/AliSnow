cask "alisnow" do
  version "1.2.0"
  sha256 "REPLACE_WITH_SHA256_FROM_RELEASE_SHA256SUMS"

  url "https://github.com/Alizhan-T/AliSnow/releases/download/v#{version}/AliSnow-#{version}.dmg"
  name "AliSnow"
  desc "Native macOS Metal atmospheric weather overlay with Menu Bar HUD"
  homepage "https://github.com/Alizhan-T/AliSnow"

  depends_on macos: ">= :sonoma"

  app "AliSnow.app"

  zap trash: [
    "~/Library/Preferences/com.alisnow.AliSnow.plist",
    "~/Library/Caches/com.alisnow.AliSnow",
  ]

  caveats <<~EOS
    AliSnow is ad-hoc signed and not notarized by Apple (open-source project without a paid Apple Developer Program membership).

    If macOS blocks the first launch:
      1. Open System Settings -> Privacy & Security and click "Open Anyway" next to AliSnow.
      2. Or remove the quarantine attribute in Terminal:
           xattr -dr com.apple.quarantine /Applications/AliSnow.app
  EOS
end
