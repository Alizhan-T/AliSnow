"""Render the tap formula using the exact digest of a published DMG."""
import re
import sys

version, digest = sys.argv[1:]
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
    sys.exit("Expected a stable x.y.z version")
if not re.fullmatch(r"[0-9a-f]{64}", digest):
    sys.exit("Expected a lowercase SHA-256 digest")
print(f'''cask "alisnow" do
  version "{version}"
  sha256 "{digest}"

  url "https://github.com/Alizhan-T/AliSnow/releases/download/v#{{version}}/AliSnow-#{{version}}.dmg"
  name "AliSnow"
  desc "Desktop weather and snow physics for macOS"
  homepage "https://github.com/Alizhan-T/AliSnow"

  depends_on macos: ">= :sonoma"
  app "AliSnow.app"

  zap trash: [
    "~/Library/Caches/com.alisnow.AliSnow",
    "~/Library/Preferences/com.alisnow.AliSnow.plist",
  ]
end''')
