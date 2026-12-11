# Updated automatically by .github/workflows/release.yml after each release.
cask "menubar-ddc-control" do
  version "0.4.0"
  sha256 "c92a1612196f3ee3444bd4efef692bd2a06479175098f4922d8eab3c02ddaeda"

  url "https://github.com/ip2k/menubar-ddc-control/releases/download/v#{version}/Menubar-DDC-Control-#{version}.dmg"
  name "Menubar DDC Control"
  desc "Menu bar controls for ASUS, CORSAIR and other DDC/CI monitors"
  homepage "https://github.com/ip2k/menubar-ddc-control"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "Menubar DDC Control.app"
  binary "#{appdir}/Menubar DDC Control.app/Contents/Resources/ddc-control"

  zap trash: "~/Library/Preferences/com.ip2k.MenubarDDCControl.plist"
end
