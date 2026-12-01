cask "unibuds" do
  version "0.4.1"
  sha256 :no_check

  url "https://github.com/amitdeb9/unibuds/releases/download/v#{version}/UniBuds.dmg"
  name "UniBuds"
  desc "macOS menu bar app for wireless earbuds: battery, noise control, EQ presets, and shortcuts"
  homepage "https://github.com/amitdeb9/unibuds"

  depends_on macos: ">= :ventura"

  app "UniBuds.app"

  zap trash: [
    "~/Library/Preferences/com.unifiedbuds.app.plist",
  ]
end
