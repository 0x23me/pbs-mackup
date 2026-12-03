#!/usr/bin/env bash
# Builds, signs and notarizes VERSION into dist/: PBSMackup-VERSION.zip, its .sha256, and the
# Homebrew cask (dist/pbs-mackup.rb, copy into the tap's Casks folder). The app is built with
# in-app updates on; Scripts/feed.sh then signs the feed for the zip (dist/appcast.xml), which
# belongs on the GitHub release next to it.
# Notarization: an App Store Connect API key if PBS_MACKUP_NOTARY_KEY is set to its .p8 (plus
# PBS_MACKUP_NOTARY_KEY_ID and PBS_MACKUP_NOTARY_ISSUER; used by the release workflow), else the
# notarytool keychain profile PBS_MACKUP_NOTARY_PROFILE (default "pbs-mackup"), created once with:
#   xcrun notarytool store-credentials pbs-mackup --apple-id ... --team-id ...
# PBS_MACKUP_REPOSITORY: GitHub repo the zip is attached to as release vVERSION.
# PBS_MACKUP_RUN_TOOL_PROFILE is required (see bundle.sh): releases must use the data protection
# keychain.
set -euo pipefail
cd "$(dirname "$0")/.."
version="${1:?usage: release.sh VERSION, as 0.1.0}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "VERSION is MAJOR.MINOR.PATCH, not $version" >&2; exit 1; }
if [ -n "${PBS_MACKUP_NOTARY_KEY:-}" ]; then
    notary=(--key "$PBS_MACKUP_NOTARY_KEY" --key-id "${PBS_MACKUP_NOTARY_KEY_ID:?}" --issuer "${PBS_MACKUP_NOTARY_ISSUER:?}")
else
    notary=(--keychain-profile "${PBS_MACKUP_NOTARY_PROFILE:-pbs-mackup}")
fi
repository="${PBS_MACKUP_REPOSITORY:-0x23me/pbs-mackup}"
[ -n "${PBS_MACKUP_RUN_TOOL_PROFILE:-}" ] || {
    echo "a release needs the run tool's provisioning profile: name it in PBS_MACKUP_RUN_TOOL_PROFILE" >&2; exit 1; }
PBS_MACKUP_VERSION="$version" PBS_MACKUP_UPDATES=1 PBS_MACKUP_REPOSITORY="$repository" ./Scripts/bundle.sh
app=.build/PBSMackup.app
id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")"
# Team ID names the group container, which the cask's zap stanza removes.
team="$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=\([A-Z0-9]*\)$/\1/p')"
[ -n "$team" ] || { echo "the app is not signed by a developer; a release has to be" >&2; exit 1; }
mkdir -p dist
zip="dist/PBSMackup-$version.zip"
rm -f "$zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
xcrun notarytool submit "$zip" "${notary[@]}" --wait
xcrun stapler staple "$app"
spctl --assess --type execute --verbose=2 "$app"
rm "$zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
(cd dist && shasum -a 256 "PBSMackup-$version.zip" > "PBSMackup-$version.zip.sha256")
sha="$(cut -d' ' -f1 "dist/PBSMackup-$version.zip.sha256")"

# The shell fills in the variables below, and would also run anything between backticks or in
# \$( ): keep both out of the cask's text, comments included.
cat > dist/pbs-mackup.rb <<CASK
cask "pbs-mackup" do
  version "$version"
  sha256 "$sha"

  url "https://github.com/$repository/releases/download/v#{version}/PBSMackup-#{version}.zip"
  name "PBS Mackup"
  desc "Home folder backups to a Proxmox Backup Server"
  homepage "https://github.com/$repository"

  # The app updates itself, so "brew upgrade" leaves it alone unless asked with --greedy.
  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "PBSMackup.app"

  uninstall launchctl: [
              "$id.helper",
              "$id.manual",
              "$id.restore",
              "$id.scheduled",
            ],
            quit:      "$id"

  # The restore daemon cleans up its authorization right, state and staging folder after a
  # restore; script and delete cover an uninstall mid-restore. The /Users staging folder holds
  # only restored data. Kept on purpose: <home>.before-restore (the user's original files) and
  # the Keychain (holds the encryption key).
  zap script: {
        executable:   "/usr/bin/security",
        args:         ["authorizationdb", "remove", "$id.restore-home"],
        must_succeed: false,
        sudo:         true,
      },
      delete: [
        "/Library/Application Support/$id",
        "/Users/.pbs-mackup-restore-*",
      ],
      trash:  [
        "~/Library/Application Support/pbs-mackup",
        "~/Library/Caches/$id",
        "~/Library/Caches/pbs-mackup",
        "~/Library/Group Containers/$team.$id",
        "~/Library/HTTPStorages/$id",
        "~/Library/Preferences/$id.plist",
      ]

  caveats <<~EOS
    Switch on Full Disk Access for PBS Mackup in System Settings.
  EOS
end
CASK
echo "notarized: $zip"
echo "cask:      dist/pbs-mackup.rb"
echo "next:      ./Scripts/feed.sh $version < the private key for updates, then attach dist/appcast.xml to the release"
