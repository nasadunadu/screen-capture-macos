cask "screencapture" do
  version "0.6.1"
  sha256 "87597ffadf709f49360c727223586ef6a12e9d0c4f7a81ff450e4f667d289850"

  url "https://github.com/nasadunadu/screen-capture-macos/releases/download/v#{version}/ScreenCapture-#{version}-macos-arm64.dmg"
  name "Screen Capture"
  desc "Native, private-by-design screenshot and scrolling long-capture utility"
  homepage "https://github.com/nasadunadu/screen-capture-macos"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"
  depends_on arch: :arm64

  app "ScreenCapture.app"

  zap trash: [
    "~/Library/Preferences/com.nasa.ScreenCapture.plist",
  ]
end
