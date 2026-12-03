# Updates

PBS Mackup updates itself with [Sparkle](https://sparkle-project.org). The app looks for a new
version on GitHub, shows what is new, and replaces itself when you say so, or by itself if you
ask for that.

## What you see

Nothing is looked up until you agree. The second time you open the app it asks whether to check
for updates automatically, with a box for downloading and installing them too. Both answers can
be changed in Settings under **Updates**, which also shows when the app last checked, why that
failed if it did, and has **Check Now**.

Which version is installed is in Settings under **About**, together with the version of the
Proxmox Backup client inside the app and the commit of
[0x23me/proxmox-backup-macos](https://github.com/0x23me/proxmox-backup-macos) it was built from.

When a check finds a new version and installing by itself is off, the menu gets a row,
**Update available**. It opens a window with the release notes and three choices: Install
Update, Remind Me Later, Skip This Version. A skipped version isn't offered again by the checks
the app makes on its own; **Check for Updates…** in the menu still shows it.

The app checks only while it is open in the menu bar. Backups run without it, so a Mac whose
menu bar app was never opened after a restart makes backups but doesn't look for updates.

## When an install waits

An update is never installed under something the app is doing:

- **During a backup** the install waits for the run to end. The menu says "installs after the
  backup". This holds for an install you chose and for an automatic one.
- **While files are restored** from the Backups window, or the app does other work through its
  run tool, the same.
- **An automatic install** also waits until the app's windows are closed.
- **Quit** during a backup, with an update already downloaded: the app stays open and quits when
  the run has ended, because Sparkle installs a downloaded update at quit. Logging out,
  restarting and shutting down aren't held up; macOS stops the run then anyway.
- **A full restore** doesn't start while an update is being looked for, waits, or is downloaded:
  the restore window asks you to install it or choose Remind Me Later first. For an update
  that is downloaded and only waits for the app's windows, it has **Install Update Now**. From
  then until Finish nothing is checked or installed. A restore ends with a logout, and an
  update installed at that moment would replace the app under the restore helper.

After an update the app registers its backup jobs again, the ones that carry runs only once no
run is in progress.

The first backup after an update reads everything instead of only the folders that changed,
because the client in the app is a new file ([when a run reads everything](reference.md#when-a-run-reads-everything)).

## What is checked

Each release publishes `appcast.xml`, the feed, next to its zip on the GitHub release. The app
reads `https://github.com/0x23me/pbs-mackup/releases/latest/download/appcast.xml`.

- The feed's address is the one built into the app. A saved setting can't point the app at
  another feed.
- The feed carries a signature, and the app takes no feed without a valid one, also not after
  it has failed for a while.
- The feed names the zip's length and signature. The zip is checked against them before it is
  unpacked.
- Both signatures are Ed25519, made with a key that exists only as a secret of the release
  workflow and in an offline copy. The app has the public half built in.

The app sends nothing about the Mac, and asks for nothing but the feed and the zip it names.
What this protects against, and what not, is in [What is protected](security.md).

Development builds (`just run`, `just install`) have no feed and no key. They show no update
items, say so in Settings, and contact nobody.

## The key

Whoever has the private key decides what installed copies install. It is made once:

```sh
swift Scripts/appcast.swift key --output ~/pbs-mackup-update-key
```

This prints the public key and writes the private key to a new file only you can read. Then:

1. Put the public key into `sparkle_public_key` in `Scripts/bundle.sh`.
2. On GitHub, in the repository's Settings under Environments, make the environment `updates`.
   Under "Deployment branches and tags" choose "Selected branches and tags" and add the tag
   rule `v*`. Add yourself as required reviewer.
3. Store the private key as that environment's secret `SPARKLE_PRIVATE_KEY`:
   `gh secret set SPARKLE_PRIVATE_KEY --repo 0x23me/pbs-mackup --env updates < ~/pbs-mackup-update-key`
4. Keep a second copy somewhere that is not this Mac and not GitHub.
5. Delete the file.

GitHub never shows a secret again, so the second copy is the only way to get the key back.

The key is the environment's secret and not the repository's, because every workflow run in a
repository can read the repository's secrets, from any branch. The environment lets in only a
run for a tag `v…`, and that one only after you approved it: each release waits at the job
`appcast` until you do, on the run's page on GitHub.

**If the key is lost,** no release can be signed for the copies that are out there. They keep
working and keep looking, and find nothing they accept. Make a new key, release with it, and
tell people to download that release by hand; from there on updates work again.

**If the key may have leaked,** installed copies can't be told to stop trusting it. Change to a
new key in two steps, so that copies move over by themselves:

1. Make a new key. In `Scripts/bundle.sh` put in the new public key and give the feed a new file
   name (`appcast-2.xml`), in `Scripts/feed.sh` and the release workflow too. Release this
   version, and sign its feed **twice**: as `appcast-2.xml` with the new key, and as
   `appcast.xml` with the old one. Copies with the old key read the old feed, install this
   version, and from then on read the new feed with the new key.
2. Keep publishing the old feed, signed with the old key and pointing to that same release, for
   as long as old copies should find their way. Then drop it and the old key.

## How a release signs

`Scripts/release.sh` builds the app with updates on. `Scripts/feed.sh VERSION` then signs the
feed for `dist/PBSMackup-VERSION.zip`, with the private key on standard input, and writes
`dist/appcast.xml`. It signs only what the release made: the zip its `.sha256` names, with an
app that carries this project's Developer ID signature, passes the signature check and has its
notarization ticket stapled. In the release workflow this is the job `appcast`, which has the
key and nothing else; the job that signs and notarizes the app never sees it. The job runs in
the environment `updates` (see [The key](#the-key)).

Signing is done by `Scripts/appcast.swift`, about two hundred lines with CryptoKit, instead of
Sparkle's own tools: those are other people's code and would hold the key.

## Sparkle itself

The app links Sparkle as the framework from Sparkle's own release, not as a Swift package, so
that the job with the signing secrets builds none of its code. `sparkle.version` names the
release and `sparkle.sha256` the SHA-256 of its tarball; `Scripts/sparkle.sh` downloads it,
refuses a tarball that doesn't match, and unpacks the framework into `.build/sparkle`. The
recipes in the `justfile` and `bundle.sh` call it.

To move to a newer Sparkle:

```sh
gh release view --repo sparkle-project/Sparkle --json tagName,assets \
  --jq '.tagName, (.assets[] | select(.name | endswith(".tar.xz")) | .digest)'
```

Put the version into `sparkle.version` and the digest (without `sha256:`) into `sparkle.sha256`,
then run

```sh
just test
just update-test
```

`just update-test` is the check that matters here: a small app updates itself through that
Sparkle from a feed `Scripts/appcast.swift` signed, must refuse the update once a byte of
the feed or of the zip is changed, and must pass over a version that needs a newer macOS. Read Sparkle's release notes for changes to what it expects
of a feed, a signature or its settings in `Info.plist`.

## Trying an update

Two builds and a feed on one Mac, without GitHub. Sparkle downloads only over HTTP, so a web
server on the same Mac serves the files:

```sh
swift Scripts/appcast.swift key --output /tmp/test-key        # prints the public key
export PBS_MACKUP_UPDATES=1 PBS_MACKUP_SPARKLE_PUBLIC_KEY=<that public key>
export PBS_MACKUP_FEED_URL=http://127.0.0.1:8000/appcast.xml
PBS_MACKUP_VERSION=9.0.0 ./Scripts/bundle.sh                  # the older build: keep a copy
PBS_MACKUP_VERSION=9.0.1 ./Scripts/bundle.sh                  # the newer one
ditto -c -k --sequesterRsrc --keepParent .build/PBSMackup.app served/PBSMackup-9.0.1.zip
swift Scripts/appcast.swift sign --zip served/PBSMackup-9.0.1.zip \
  --url http://127.0.0.1:8000/PBSMackup-9.0.1.zip --notes /dev/null \
  --public-key "$PBS_MACKUP_SPARKLE_PUBLIC_KEY" --output served/appcast.xml < /tmp/test-key
(cd served && python3 -m http.server --bind 127.0.0.1 8000)
```

Run the older build in a VM: it is a real PBS Mackup and uses the settings of the one that is
installed. A build with a feed on `127.0.0.1` is for this only; the app takes plain HTTP from no
other address.

`Scripts/update-test/vm` does all of this on a fresh copy of the UI test's VM
([Scripts/ui-test/README.md](../Scripts/ui-test/README.md)) and goes through the update in the
app's own windows: the question at the second launch, the row in the menu, an install that
waits for a backup, a quit that waits for one, and the app being replaced under a running
backup.

`Scripts/update-test/restore` covers a whole-home restore with updates on, on such a copy too,
one step at a time: an update that waits holds the restore back, no check runs from the
restore's start to Finish although one is due, the restore window comes back after the login
with the token and key stored again, and after Finish the update installs. It needs a person
once, to log in again after the restore's logout; its head says what else to expect.

`Scripts/update-test/released` tests what nothing above can: an update from one published
release to the next, through the feed on GitHub. It installs a release from GitHub on such a
copy, and once the next one is published, a check that is due offers it in the menu, it
installs, and the new version backs up.
