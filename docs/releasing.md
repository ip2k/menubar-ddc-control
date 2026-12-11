# Publishing a macOS release

Update the version in `Resources/Info.plist` and add its release notes to `CHANGELOG.md`. Merge through CI. From a checkout of the merged commit, set `version` (for example, `0.4.1`) and obtain the tested disk image from the **CI** push run on `main` for that exact commit.

```sh
commit=$(git rev-parse HEAD)
run=$(gh run list --workflow ci.yml --branch main --event push --commit "$commit" --status success --limit 1 --json databaseId --jq '.[0].databaseId')
gh run download "$run" --name dmg --dir "build/ci-$commit"
```

On the signing Mac, set `SIGNING_IDENTITY` to the Developer ID Application certificate’s SHA-1 fingerprint from `security find-identity -v -p codesigning`. Set `DEVELOPER_TEAM_ID` to its Apple team ID and `NOTARY_PROFILE` to the name of an existing notarytool Keychain profile. Export these three variables. To configure a new profile, run `xcrun notarytool store-credentials menubar-ddc-control` interactively. The public GitHub repository variable `DEVELOPER_TEAM_ID` must also match the signing team.

```sh
./scripts/sign-release.sh "build/ci-$commit/Menubar-DDC-Control-$version.dmg" "$version" "$commit"
```

This signs the CLI and app with the hardened runtime and secure timestamps. It waits for Apple’s acceptance and staples the app, repeats notarization for the signed DMG, and verifies both tickets and the contents of the final image. The final SHA-256 appears on success. If the notary service rejects a submission, use its ID with `xcrun notarytool log ID --keychain-profile "$NOTARY_PROFILE"`.

Create the tag and a draft containing only the verified image, then dispatch the Release workflow on main.

```sh
tag="v$version"
git tag "$tag" "$commit"
git push origin "refs/tags/$tag"
gh release create "$tag" "build/Menubar-DDC-Control-$version.dmg" --verify-tag --draft --title "Menubar DDC Control $version" --notes "Pending Gatekeeper verification."
gh workflow run release.yml --ref main -f tag="$tag"
```

Release checks the draft against the tag, expected signing team, Gatekeeper policy and notarization tickets on a fresh runner. It publishes the verified image and updates the tap with the SHA-256 of those bytes. Check both jobs in Actions, then run `brew update` and `brew upgrade --cask menubar-ddc-control`.
