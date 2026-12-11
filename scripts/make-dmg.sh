#!/bin/zsh
# Package a built app and Applications shortcut into a compressed APFS disk image.
set -euo pipefail
cd "${0:A:h}/.."
app="${1:-build/Menubar DDC Control.app}"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
dmg="${2:-build/Menubar-DDC-Control-$version.dmg}"
stage="$(mktemp -d build/dmg.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/root"
ditto "$app" "$stage/root/Menubar DDC Control.app"
ln -s /Applications "$stage/root/Applications"
hdiutil create -quiet -srcfolder "$stage/root" -volname "Menubar DDC Control $version" -fs APFS -format UDZO "$stage/release.dmg"
mv -f "$stage/release.dmg" "$dmg"
echo "$dmg"
