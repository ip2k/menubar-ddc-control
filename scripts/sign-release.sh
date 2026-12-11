#!/bin/zsh
# Sign a tested CI build using the release Mac's Keychain, then verify the final image.
set -euo pipefail
input="${1:A}"
version="${2:?usage: sign-release.sh CI.dmg version commit}"
commit="${3:?supply the CI commit SHA}"
: "${SIGNING_IDENTITY:?set the Developer ID Application identity}" "${NOTARY_PROFILE:?set the notarytool profile}" "${DEVELOPER_TEAM_ID:?set the signing team}"
cd "${0:A:h}/.."
mkdir -p build
stage="$(mktemp -d build/sign.XXXXXXXX)"
stage="${stage:A}"
mount="$stage/mount"
mkdir "$mount"
mounted=false
cleanup() {
  if $mounted; then hdiutil detach -quiet "$mount" || return; fi
  rm -rf "$stage"
}
trap cleanup EXIT
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$input"
mounted=true
app="$stage/Menubar DDC Control.app"
ditto "$mount/Menubar DDC Control.app" "$app"
hdiutil detach -quiet "$mount"
mounted=false
plist="$app/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == com.ip2k.MenubarDDCControl ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" == "$version" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :DDCGitCommit' "$plist")" == "$commit" ]]
codesign --verify --deep --strict "$app"
for executable in "$app/Contents/Resources/ddc-control" "$app"; do
  codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$executable"
done
notarize() {
  local item="$1" result="$stage/submission.json"
  xcrun notarytool submit "$item" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$result"
  cat "$result"
  [[ "$(plutil -extract status raw -o - "$result")" == Accepted ]]
}
ditto -c -k --keepParent "$app" "$stage/application.zip"
notarize "$stage/application.zip"
xcrun stapler staple "$app"
dmg="$(./scripts/make-dmg.sh "$app")"
codesign --timestamp --sign "$SIGNING_IDENTITY" "$dmg"
notarize "$dmg"
xcrun stapler staple "$dmg"
./scripts/verify-release.sh "$dmg" "$version" "$commit"
shasum -a 256 "$dmg"
