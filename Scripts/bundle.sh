#!/usr/bin/env bash
# Builds and signs .build/PBSMackup.app: menu bar app, run tool, launchd jobs and client.
# The client comes from ../proxmox-backup-macos and must be built from the commit in
# client.commit; PBS_MACKUP_CLIENT points at another binary and skips that check.
#
#   PBS_MACKUP_SIGN_IDENTITY     signing identity (default "Developer ID Application")
#   PBS_MACKUP_BUNDLE_ID         bundle ID; run tool, client, Keychain service and launchd jobs
#                                are named after it
#   PBS_MACKUP_VERSION           version (default: contents of VERSION)
#   PBS_MACKUP_RUN_TOOL_PROFILE  Developer ID provisioning profile for <bundle ID>.tool with
#                                Keychain Sharing. With it, the run tool gets its own bundle in
#                                the app and keeps the token and key in the data protection
#                                keychain, out of reach of other developers' apps. Without it,
#                                the run tool sits in Contents/MacOS and uses the login keychain.
#   PBS_MACKUP_UPDATES           1: the app updates itself through Sparkle (release.sh sets it).
#                                Without it the app has no feed and no key, starts no updater
#                                and contacts nobody; that absence is the only thing that keeps
#                                a development build from replacing itself with a release.
#   PBS_MACKUP_REPOSITORY        GitHub repository whose latest release holds the update feed
#                                (default 0x23me/pbs-mackup; release.sh uses it for the cask too)
#   PBS_MACKUP_FEED_URL          another feed, for testing an update. Sparkle reads only HTTP(S);
#                                http://127.0.0.1:<port>/… serves one from this Mac
#   PBS_MACKUP_SPARKLE_PUBLIC_KEY  another key to check updates with, for testing
set -euo pipefail
cd "$(dirname "$0")/.."
# The public half of the key that signs updates (docs/updates.md). Every installed copy accepts
# only feeds and archives signed with the private half, so this never changes without the steps
# described there.
sparkle_public_key="9a6p2HCB3YinSztXrXo2ZDcNktb0jTdQjdtDI3Fcwpg="
identity="${PBS_MACKUP_SIGN_IDENTITY:-Developer ID Application}"
id="${PBS_MACKUP_BUNDLE_ID:-me.0x23.pbs-mackup}"
version="${PBS_MACKUP_VERSION:-$(cat VERSION)}"
profile="${PBS_MACKUP_RUN_TOOL_PROFILE:-}"
[ -z "$profile" ] || [ -f "$profile" ] || { echo "no provisioning profile at $profile" >&2; exit 1; }
client="${PBS_MACKUP_CLIENT:-../proxmox-backup-macos/native-target/release/proxmox-backup-client}"
[ -x "$client" ] || { echo "no client at $client" >&2; exit 1; }
# What the client says of itself: {"client":{"release":"15","repoid":"<commit>","version":"4.2"}}.
# The About tab shows it, from the Info.plist below; what a client does not say is left out.
client_says="$(env -u PBS_REPOSITORY "$client" version --output-format json || true)"
built="$(sed -n 's/.*"repoid":"\([^"]*\)".*/\1/p' <<<"$client_says")"
client_version="$(sed -n 's/.*"version":"\([0-9.]*\)".*/\1/p' <<<"$client_says").$(sed -n 's/.*"release":"\([0-9]*\)".*/\1/p' <<<"$client_says")"
about=""
[[ ! "$client_version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || about="<key>PBSMackupClientVersion</key><string>${client_version}</string>"
[[ ! "$built" =~ ^[0-9a-f]{40}(-dirty)?$ ]] || about="$about<key>PBSMackupClientCommit</key><string>${built}</string>"
if [ -z "${PBS_MACKUP_CLIENT:-}" ]; then
    pinned="$(tr -d '[:space:]' < client.commit)"
    [ "$built" = "$pinned" ] || {
        echo "the client is built from ${built:-an unknown commit}, the app is pinned to $pinned" >&2
        echo "check out that commit in ../proxmox-backup-macos and run 'just build' there, or update client.commit" >&2
        exit 1
    }
fi
# The app must run without Homebrew: the client may only link system libraries and must have
# no rpath.
foreign="$(otool -L "$client" | tail -n +2 | awk '{print $1}' | grep -v -e '^/usr/lib/' -e '^/System/' || true)"
[ -z "$foreign" ] || { echo "the client loads libraries a Mac does not have by itself:" >&2; echo "$foreign" >&2; exit 1; }
! otool -l "$client" | grep -q LC_RPATH || { echo "the client has a library search path" >&2; exit 1; }

# Update settings for Info.plist; empty without PBS_MACKUP_UPDATES. Checked before building.
updates=""
if [ "${PBS_MACKUP_UPDATES:-}" = 1 ]; then
    feed="${PBS_MACKUP_FEED_URL:-https://github.com/${PBS_MACKUP_REPOSITORY:-0x23me/pbs-mackup}/releases/latest/download/appcast.xml}"
    key="${PBS_MACKUP_SPARKLE_PUBLIC_KEY:-$sparkle_public_key}"
    [ "$(printf '%s' "$key" | base64 -d 2>/dev/null | wc -c | tr -d ' ')" = 32 ] || {
        echo "a build with updates needs the public key that checks them: 32 bytes in base64, in sparkle_public_key above or PBS_MACKUP_SPARKLE_PUBLIC_KEY (docs/updates.md)" >&2; exit 1; }
    # HTTPS, or plain HTTP from this Mac itself for a test. Also nothing that would need
    # escaping in the Info.plist below.
    feed_pattern='^(https://|http://(127\.0\.0\.1|localhost)(:[0-9]+)?/)[^[:space:]<>&"]+$'
    [[ "$feed" =~ $feed_pattern ]] || { echo "the update feed is not an HTTPS URL: $feed" >&2; exit 1; }
    local_feed=""
    # macOS lets an app load plain HTTP only if it says so, here for this Mac alone.
    [[ "$feed" != http://* ]] || local_feed="
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>"
    # The feed must be signed and is never accepted unsigned, also not after failing for a while
    # (interval 0). The archive is checked against its signature before it is unpacked. Sparkle
    # sends no system profile. Left out on purpose: SUEnableAutomaticChecks, SUAutomaticallyUpdate
    # and SUAllowsAutomaticUpdates, so that Sparkle asks the owner at the second launch and
    # keeps the answers.
    updates="<key>SUFeedURL</key><string>${feed}</string>
  <key>SUPublicEDKey</key><string>${key}</string>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SURequireSignedFeed</key><true/>
  <key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>
  <key>SUEnableSystemProfiling</key><false/>${local_feed}"
fi

./Scripts/sparkle.sh
swift build -c release
bin="$(swift build -c release --show-bin-path)"
app=".build/PBSMackup.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources" "$app/Contents/Library/LaunchAgents" "$app/Contents/Library/LaunchDaemons" "$app/Contents/Frameworks"
cp "$bin/PBSMackup" "$app/Contents/MacOS/"
# Sparkle, which the app links (Package.swift). ditto keeps the framework's links. Its XPC
# services are for sandboxed apps; this one is not, so they stay out.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
ditto .build/sparkle/Sparkle.framework "$sparkle"
sparkle_code="$sparkle/Versions/$(readlink "$sparkle/Versions/Current")"
rm -rf "$sparkle_code/XPCServices" "$sparkle/XPCServices"
cp .build/sparkle/LICENSE "$app/Contents/Resources/Sparkle-LICENSE"
helpers="$app/Contents/Helpers"
cp "$client" "$helpers/proxmox-backup-client"
# The run tool. A keychain access group needs a provisioning profile, and macOS looks for it in
# the bundle whose main executable the process is. So with a profile the run tool gets its own
# bundle in Contents/Helpers; launchd starts it there, and Contents/MacOS/pbs-mackup-run (the
# path users type) is a symlink to it with the same rights. Without a profile it lives in
# Contents/MacOS directly.
if [ -n "$profile" ]; then
    run="$helpers/PBSMackupRun.app"
    program="Contents/Helpers/PBSMackupRun.app/Contents/MacOS/pbs-mackup-run"
    mkdir -p "$run/Contents/MacOS"
    cp "$bin/pbs-mackup-run" "$run/Contents/MacOS/"
    cp "$profile" "$run/Contents/embedded.provisionprofile"
    ln -s "../Helpers/PBSMackupRun.app/Contents/MacOS/pbs-mackup-run" "$app/Contents/MacOS/pbs-mackup-run"
    # Must match the run tool's signing identifier and the profile.
    cat > "$run/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>${id}.tool</string>
  <key>CFBundleName</key><string>PBS Mackup</string>
  <key>CFBundleExecutable</key><string>pbs-mackup-run</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>${version}</string>
  <key>CFBundleShortVersionString</key><string>${version}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
else
    run="$app/Contents/MacOS/pbs-mackup-run"
    program="Contents/MacOS/pbs-mackup-run"
    cp "$bin/pbs-mackup-run" "$run"
fi
cp Resources/AppIcon.icns "$app/Contents/Resources/"
cp LICENSE THIRD_PARTY.md "$app/Contents/Resources/"

# Minimum macOS 15, as in Package.swift; the client is built for it too (its cargo.sh).
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>${id}</string>
  <key>CFBundleName</key><string>PBS Mackup</string>
  <key>CFBundleExecutable</key><string>PBSMackup</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>${version}</string>
  <key>CFBundleShortVersionString</key><string>${version}</string>
  ${about}
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSHumanReadableCopyright</key><string>BSD-3-Clause. The client inside is AGPL-3.0, from Proxmox Backup. Not a Proxmox product.</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>PBS Mackup records the apps that open at login with each backup and adds them back after a restore, and logs you out at the end of a restore from a backup, so that your restored home folder can take the place of this one.</string>
  ${updates}
</dict></plist>
PLIST

# launchd jobs, all running the run tool at $program. Job labels follow the run tool's signing
# identifier: launchd binds a label to the program it first ran and won't accept another, so a
# renamed run tool needs new labels (before 0.2 there was a single ".run" job).
# `scheduled`: started every 5 minutes; backs up if the configured interval has passed, else
# exits. As a Background job it (and the client it starts) gets efficiency cores and throttled
# disk/network I/O, which suits an unattended backup.
agents="$app/Contents/Library/LaunchAgents"
cat > "$agents/${id}.scheduled.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>${id}.scheduled</string>
  <key>BundleProgram</key><string>${program}</string>
  <key>StartInterval</key><integer>300</integer>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityBackgroundIO</key><true/>
</dict></plist>
PLIST
# `manual`: Back Up Now. Interactive, since the user is waiting and Background throttling cuts
# throughput a lot on fast networks.
cat > "$agents/${id}.manual.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>${id}.manual</string>
  <key>BundleProgram</key><string>${program}</string>
  <key>ProgramArguments</key><array><string>pbs-mackup-run</string><string>--manual</string></array>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
# `helper`: XPC service for everything in the app that needs the token or key. Started on demand;
# accepts only the app.
cat > "$agents/${id}.helper.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>${id}.helper</string>
  <key>BundleProgram</key><string>${program}</string>
  <key>ProgramArguments</key><array><string>pbs-mackup-run</string><string>serve</string></array>
  <key>MachServices</key><dict><key>${id}.helper</key><true/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST

# `restore`: the run tool as root. Restores a whole home folder and swaps it in after the user
# logs out. Registered by the app only during a full restore. RunAtLoad so a restore waiting for
# logout survives a reboot.
cat > "$app/Contents/Library/LaunchDaemons/${id}.restore.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>${id}.restore</string>
  <key>BundleProgram</key><string>${program}</string>
  <key>ProgramArguments</key><array><string>pbs-mackup-run</string><string>restore-daemon</string></array>
  <key>MachServices</key><dict><key>${id}.restore</key><true/></dict>
  <key>RunAtLoad</key><true/>
  <key>AssociatedBundleIdentifiers</key><array><string>${id}</string></array>
</dict></plist>
PLIST

# Sensitive files (mounted snapshot, check restores, keys in transit) go in the app group
# container, where macOS prompts before another developer's app gets in. App, run tool and client
# claim the group, so they aren't prompted. The group name starts with the Team ID, read from a
# first signature; ad-hoc signatures have none, and such builds use the cache instead.
codesign --force --sign "$identity" "$helpers/proxmox-backup-client"
team="$(codesign -dv "$helpers/proxmox-backup-client" 2>&1 | sed -n 's/^TeamIdentifier=\([A-Z0-9]*\)$/\1/p')"
groups=""
group=""
if [ -n "$team" ]; then
    groups="<key>com.apple.security.application-groups</key><array><string>${team}.${id}</string></array>"
    group="--entitlements .build/groups.entitlements"
fi
# Validate the profile here: macOS kills a process at launch if it claims a keychain access group
# its profile doesn't grant, and we'd rather fail the build than the user's Mac.
tool_group="$group"
if [ -n "$profile" ]; then
    wrong() { echo "the provisioning profile $profile $1" >&2; exit 1; }
    [ -n "$team" ] || wrong "needs a developer's signing identity, and \"$identity\" names no team"
    security cms -D -i "$profile" > .build/profile.plist 2>/dev/null || wrong "cannot be read"
    entitlement() { /usr/libexec/PlistBuddy -c "Print :Entitlements:$1" .build/profile.plist 2>/dev/null || true; }
    made_for="$(entitlement com.apple.application-identifier)"
    [ "$made_for" = "${team}.${id}.tool" ] || wrong "is for ${made_for:-nothing}, the run tool is ${team}.${id}.tool"
    entitlement keychain-access-groups | sed 's/^ *//' | grep -q -x -F -e "${team}.*" -e "${team}.${id}" \
        || wrong "does not allow the keychain access group ${team}.${id}"
    [ "$(plutil -extract ExpirationDate raw -o - .build/profile.plist)" \> "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ] || wrong "has expired"
    # The signing certificate must be among the profile's DeveloperCertificates.
    rm -f .build/signer-*
    codesign -d --extract-certificates=.build/signer- "$helpers/proxmox-backup-client" 2>/dev/null
    signer="$(base64 -i .build/signer-0)"
    named=""
    for ((n = 0; n < $(plutil -extract DeveloperCertificates raw -o - .build/profile.plist); n++)); do
        [ "$(plutil -extract "DeveloperCertificates.$n" raw -o - .build/profile.plist)" != "$signer" ] || named=yes
    done
    [ -n "$named" ] || wrong "does not go with the certificate of \"$identity\""
    tool_group="--entitlements .build/tool.entitlements"
fi
for name in groups tool app; do
    more=""
    # The app sends Apple events: to loginwindow (log out after a restore) and to System Events
    # (login items). The run tool reads login items too, but macOS attributes it to the app.
    [ "$name" = app ] && more="<key>com.apple.security.automation.apple-events</key><true/>"
    # With a profile, the run tool alone (not even the app) joins the keychain access group that
    # holds the token and key (`Keychain.place`).
    [ "$name" = tool ] && [ -n "$profile" ] && more="<key>com.apple.application-identifier</key><string>${team}.${id}.tool</string>
  <key>com.apple.developer.team-identifier</key><string>${team}</string>
  <key>keychain-access-groups</key><array><string>${team}.${id}</string></array>"
    cat > ".build/$name.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  ${groups}
  ${more}
</dict></plist>
PLIST
done
# Hardened runtime everywhere (required for notarization), which includes library validation:
# only libraries signed by Apple or our team can load. $group is deliberately unquoted (0 or 2 words).
codesign --force --options runtime --timestamp --sign "$identity" -i "${id}.client" $group "$helpers/proxmox-backup-client"
# The run tool signs as ".tool". Login keychain ACLs trust this identifier + team, not a version,
# so every run tool ever shipped under it can read those items forever; that's why the profile
# build keeps nothing there. Before 0.2 it signed as ".run" and gave the key to any caller, hence
# the rename; never reuse ".tool" for a build that does that. Profile and launchd jobs use this
# name too. $run is the tool or its bundle; nested code is signed before the app.
codesign --force --options runtime --timestamp --sign "$identity" -i "${id}.tool" $tool_group "$run"
# Sparkle's own code, inside out and without the app's entitlements: the program that installs
# an update, the app that shows its progress, then the framework. Signed by the same team as the
# app, the installer may swap the old app for the new one in one step.
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle_code/Autoupdate"
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle_code/Updater.app"
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle"
app_entitlements="--entitlements .build/app.entitlements"
codesign --force --options runtime --timestamp --sign "$identity" $app_entitlements "$app"
codesign --verify --deep --strict "$app"
if [ -n "$profile" ]; then
    # Smoke test: macOS must launch the tool with its entitlements, also via the symlink. An
    # unknown command prints usage and exits 64 without side effects.
    status=0
    "$app/Contents/MacOS/pbs-mackup-run" usage > /dev/null 2>&1 || status=$?
    [ "$status" = 64 ] || { echo "the run tool does not start with its provisioning profile ($status)" >&2; exit 1; }
    echo "built $app ($version, $id; the run tool keeps its secrets in the data protection keychain)"
else
    echo "built $app ($version, $id; the run tool keeps its secrets in the login keychain)"
fi
