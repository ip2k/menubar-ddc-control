# Updated automatically by .github/workflows/release.yml after each release.
cask "menubar-ddc-control" do
  version "0.5.0"
  sha256 "662119f8f2e7b4497e310ebe7970214a977ad032203a972e134ff707e9a68a57"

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
