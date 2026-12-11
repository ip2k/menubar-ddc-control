#!/bin/zsh
# Validate the exact disk image that will be served by GitHub and Homebrew.
set -euo pipefail
dmg="${1:?supply the signed disk image}"
version="${2:?supply the expected version}"
commit="${3:?supply the expected commit}"
team="${DEVELOPER_TEAM_ID:?supply the expected signing team}"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || exit 1
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
codesign --verify --strict -R="$requirement" "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
mount="$(mktemp -d)"
trap 'hdiutil detach -quiet "$mount" || true; rmdir "$mount"' EXIT
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$dmg"
app="$mount/Menubar DDC Control.app"
[[ "$(readlink "$mount/Applications")" == /Applications ]]
[[ -z "$(find "$mount" -mindepth 1 -maxdepth 1 ! -name 'Menubar DDC Control.app' ! -name Applications -print)" ]]
plist="$app/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == com.ip2k.MenubarDDCControl ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" == "$version" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :DDCGitCommit' "$plist")" == "$commit" ]]
codesign --verify --deep --strict -R="$requirement" "$app"
codesign --verify --strict -R="$requirement" "$app/Contents/Resources/ddc-control"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"
