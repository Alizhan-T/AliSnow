cask "alisnow" do
  version "1.3.2"
  sha256 "d6aabb656f884a046b8c9be03108899de5c37fa35711c0bed13826760c1bef31"

  url "https://github.com/Alizhan-T/AliSnow/releases/download/v#{version}/AliSnow-#{version}.dmg"
  name "AliSnow"
  desc "Desktop weather and snow physics for macOS"
  homepage "https://github.com/Alizhan-T/AliSnow"

  depends_on macos: ">= :sonoma"
  app "AliSnow.app"

  zap trash: [
    "~/Library/Caches/com.alisnow.AliSnow",
    "~/Library/Preferences/com.alisnow.AliSnow.plist",
  ]
end
