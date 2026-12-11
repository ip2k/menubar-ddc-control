#!/bin/zsh
# Sign a tested CI build using the release Mac's Keychain, then verify the final image.
set -euo pipefail
version="${1:?usage: sign-release.sh version commit}"
commit="${2:?supply the merged CI commit SHA}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$commit" =~ ^[0-9a-f]{40}$ ]] || exit 1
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
repo=ip2k/menubar-ddc-control
run="$(gh run list -R "$repo" --workflow ci.yml --branch main --event push --commit "$commit" --status success --limit 1 --json databaseId --jq '.[0].databaseId // empty')"
[[ -n "$run" ]] || { echo "No successful CI build on main for $commit" >&2; exit 1; }
gh run download "$run" -R "$repo" --name dmg --dir "$stage/ci"
name="Menubar-DDC-Control-$version.dmg"
input="$stage/ci/$name"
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
[[ "$(/usr/libexec/PlistBuddy -c 'Print :DDCBuildOrigin' "$plist")" == "GitHub Actions run $run" ]]
codesign --verify --deep --strict "$app"
for executable in "$app/Contents/Resources/ddc-control" "$app"; do
  codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$executable"
done
notarize() {
  local item="$1" result="$stage/submission.json"
  if ! xcrun notarytool submit "$item" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$result"; then
    cat "$result" >&2
    return 1
  fi
  cat "$result"
  [[ "$(plutil -extract status raw -o - "$result")" == Accepted ]]
}
ditto -c -k --keepParent "$app" "$stage/application.zip"
notarize "$stage/application.zip"
xcrun stapler staple "$app"
dmg="$(./scripts/make-dmg.sh "$app" "$stage/$name")"
codesign --timestamp --sign "$SIGNING_IDENTITY" "$dmg"
notarize "$dmg"
xcrun stapler staple "$dmg"
./scripts/verify-release.sh "$dmg" "$version" "$commit"
mv -f "$dmg" "build/$name"
shasum -a 256 "build/$name"
