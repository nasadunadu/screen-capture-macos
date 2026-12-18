cask "screencapture" do
  version "0.6.0"
  sha256 "1bde7c4e1ca2b4ced0b8accc834a006fc3a77bc5cd03f831f3a27bf42a0e15ce"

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
