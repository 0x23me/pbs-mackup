#!/usr/bin/env bash
# Signs the update feed for a release: reads dist/PBSMackup-VERSION.zip and writes
# dist/appcast.xml, which Sparkle in every installed copy checks before it updates.
#
#   ./Scripts/feed.sh VERSION < private key
#
# The private key (see docs/updates.md) comes on standard input. For installed copies it is the
# root of trust: Sparkle installs whatever archive it signs, whoever code-signed that archive and
# notarized or not. So this script signs only what release.sh made: the zip its .sha256 names,
# holding an app that is signed with this project's Developer ID, passes the signature check
# and has its notarization ticket stapled. Anything else ends here without a feed.
#
#   PBS_MACKUP_REPOSITORY     GitHub repository the zip is downloaded from (default 0x23me/pbs-mackup)
#   PBS_MACKUP_TEAM           Developer ID team the app must be signed by (default: the project's)
#   PBS_MACKUP_RELEASE_NOTES  Markdown file with the release notes (default: none)
#   PBS_MACKUP_DOWNLOAD_URL   where the zip is downloaded from, for testing an update
set -euo pipefail
cd "$(dirname "$0")/.."
version="${1:?usage: feed.sh VERSION < private key}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "VERSION is MAJOR.MINOR.PATCH, not $version" >&2; exit 1; }
repository="${PBS_MACKUP_REPOSITORY:-0x23me/pbs-mackup}"
team="${PBS_MACKUP_TEAM:-33C888LZ98}"
notes="${PBS_MACKUP_RELEASE_NOTES:-/dev/null}"
url="${PBS_MACKUP_DOWNLOAD_URL:-https://github.com/$repository/releases/download/v$version/PBSMackup-$version.zip}"
# Taken off standard input first, so that no tool below reads it by accident. It goes on to the
# signing script through a pipe, never as an argument.
IFS= read -r private_key || true
[ -n "$private_key" ] || { echo "no private key on standard input" >&2; exit 1; }

zip="dist/PBSMackup-$version.zip"
[ -f "$zip" ] && [ -f "$zip.sha256" ] || { echo "no $zip with its .sha256; release.sh makes them" >&2; exit 1; }
(cd dist && shasum -a 256 -c "PBSMackup-$version.zip.sha256" > /dev/null) || { echo "$zip is not the file its .sha256 names" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ditto -x -k "$zip" "$work"
app="$work/PBSMackup.app"
[ -d "$app" ] || { echo "$zip holds no PBSMackup.app" >&2; exit 1; }
refuse() { echo "no feed for $zip: $1" >&2; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" = "$version" ] || refuse "the app in it is not version $version"
codesign --verify --deep --strict "$app" 2>/dev/null || refuse "the app's code signature is not valid"
# A Developer ID Application certificate of this team, issued by Apple.
requirement="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
codesign --verify --deep --strict -R="$requirement" "$app" 2>/dev/null || refuse "the app is not signed with the Developer ID of team $team"
xcrun stapler validate -q "$app" > /dev/null 2>&1 || refuse "the app has no notarization ticket stapled"
key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$app/Contents/Info.plist" 2>/dev/null)" || refuse "the app has no key to check updates with; build it with PBS_MACKUP_UPDATES=1"

rm -f dist/appcast.xml
printf '%s\n' "$private_key" | swift Scripts/appcast.swift sign --zip "$zip" --url "$url" --notes "$notes" --public-key "$key" --output dist/appcast.xml
