# The UI test

`just ui-test` tests the app end to end through its user interface, with no one at the
keyboard: it builds the signed app, starts a fresh copy of a prepared VM, sets the app up,
backs up to the PBS server, restores a file, pauses, resumes and cancels, and ends with PASS or
FAIL and the step that failed. The tests are XCUITest, in `UITests/`.

## Running it

```
PBS_MACKUP_RUN_TOOL_PROFILE=~/Downloads/PBS_Mackup_run_tool.provisionprofile just ui-test
```

The test backs up to a real PBS server, which has to be named first: see [The server](#the-server).
A run takes about four minutes. Options go after the recipe name, for example
`just ui-test --tests smoke`:

| Option | What it does | Default |
| --- | --- | --- |
| `--tests <which>` | `journeys`, `smoke` (the menu opens; the token arrives), or one test such as `JourneyTests/test1SetUp` | `journeys` |
| `--host <address>` | run on a Mac that is already up, instead of a fresh clone | |
| `--base <name>` | the UTM VM to clone | `mackup-uitest-base` |
| `--vm-host <ssh host>` | the Mac whose UTM holds the base VM, see [VMs on another Mac](#vms-on-another-mac) | `$PBS_MACKUP_UITEST_VM_HOST`, else this Mac |
| `--keep` | keep the clone when the run failed, to look at it | |
| `--repository <repo>` | the PBS repository, `user@realm!token@host:datastore` | `$PBS_MACKUP_UITEST_REPOSITORY` |
| `--namespace <name>` | the namespace the test backs up to | `$PBS_MACKUP_UITEST_NAMESPACE` |
| `--token-from <command>` | a shell command that prints the API token's secret | `$PBS_MACKUP_UITEST_TOKEN_FROM` |
| `--no-server-cleanup` | leave the run's backups on the server | |

The four journeys run in order and each builds on the one before; after the first failure the
rest are skipped.

1. **Set up**: one folder to back up (`~/MackupUITest`) in place of the home folder,
   repository, namespace, backup name, token, a new key with its recovery file.
2. **Back up and check**: Back Up Now, and the menu shows a successful, checked backup.
3. **Browse and restore**: a changed file is restored from Browse Backups and matches again.
4. **Pause, resume and cancel**: automatic backups pause and resume; a running backup is
   cancelled, and the next one succeeds. The backup to cancel gets a 64 GB file that is one
   hole: it takes long enough to read, and no room on the disk or the server.

The whole-home restore is not part of it: it logs the user out, which ends the session the
tests run in. `Scripts/restore-test` covers it by hand.

To see that a failing backup is reported as one, run with `PBS_MACKUP_UITEST_BREAK=backup`:
journey 2 then takes the test folder away first, and the run must end with FAIL at that
journey, the later journeys skipped and the run tool's log among the results.

## What the host needs

- The signing identity and the run tool's provisioning profile (`PBS_MACKUP_RUN_TOOL_PROFILE`),
  as for `Scripts/bundle.sh`: the test runs the build users get.
- The client, built from the commit in `client.commit` (or `PBS_MACKUP_CLIENT`).
- Xcode, and XcodeGen (`brew install xcodegen`) to make the test project from
  `UITests/project.yml`.
- UTM 5 with the base VM, stopped.
- An SSH key the base VM accepts, usable without a passphrase prompt.

Results add up: each run leaves about 150 MB in `.build/ui-test`. Delete old ones when they
are in the way.

### VMs on another Mac

The VMs can run on another Mac, a Mac mini say, while this Mac builds the app and the tests:
`--vm-host <ssh host>`, or `PBS_MACKUP_UITEST_VM_HOST`. The clone is made and started there,
and this Mac reaches it through that Mac (`ProxyJump`). That Mac needs:

- UTM 5 with the base VM, stopped, and this Mac's SSH key in its `authorized_keys`.
- A user logged in at its screen, and Terminal allowed to control UTM. macOS asks for that
  the first time a script in Terminal controls UTM; `make-base-vm` run in Terminal there
  asks it. From SSH, utmctl gets error -1743, so `Scripts/ui-test/utm` passes the calls to a
  Terminal window it opens there, which closes after ten minutes without a call.
- The base VM made there, with this Mac's public key too:
  `PBS_MACKUP_UITEST_PUBKEY=<file with both keys> Scripts/ui-test/make-base-vm <image.ipsw>`,
  in Terminal on that Mac. Full Disk Access is then granted from this Mac, the same way, with
  `PBS_MACKUP_UITEST_VM_HOST` set.

macOS runs two macOS VMs at a time on one Mac. A run needs one; a second run, or a base VM
being made, can take the other.

## The server

The scripts name no server of their own. Say which one to test against in your shell's profile,
or with the options of the same names:

```
export PBS_MACKUP_UITEST_REPOSITORY='user@realm!token@host:datastore'
export PBS_MACKUP_UITEST_NAMESPACE=uitest
export PBS_MACKUP_UITEST_TOKEN_FROM='security find-generic-password -s <Keychain item> -w'
```

The last one is a command that prints the token's secret, so the secret itself is in no file
of this repository and in no command line. `Scripts/update-test/vm` and
`Scripts/update-test/restore` read the same three. Use a namespace made for the test, with a
token that has rights in that namespace alone, not the one your own backups are in.

Each run backs up under a name of its own, `uitest-<date>-<time>`, and deletes that backup
group at the end, along with `uitest-…` groups older than a day that killed runs left behind. `server-cleanup` refuses any other name before
it makes a request. Deleting needs a token that may prune its own backups in the namespace
(`Datastore.Prune`); a token that may only back up gets "permission check failed" and the run
fails at that step. `--no-server-cleanup` leaves the backups where they are instead.

The token never appears in the tests, their arguments or their results: the host pipes it into
the test Mac's pasteboard, the test pastes it into Settings and clears the pasteboard, and at
the end the host searches everything it collected for it.

## Results

Each run leaves a folder `.build/ui-test/<date>-<time>/`, whether it passed or failed:

| | |
| --- | --- |
| `xcodebuild.log` | the tests' output: every step with its time |
| `result.xcresult` | the result bundle; open it in Xcode for the steps with their screenshots |
| `screenshots/` | the screenshots, one per step; after a failure also one of that moment, and the app's element tree as the tests saw it |
| `logs/`, `state.json` | the run tool's log of every backup, and its state file |
| `expected-runs.txt` | the backups the tests started, and how each should have ended |
| `log-check.txt` | the outcome of checking the logs against that |
| `system-log.txt` | what the app and the run tool wrote to the system log, and the system's errors about them |
| `run.log` | what the run printed |
| `launchd-jobs.txt` | the state of the app's launchd jobs |
| `bundle.log`, `build-tests.log`, `test-mac.txt` | the builds, and the test Mac's macOS and Xcode versions |

## The base VM

`mackup-uitest-base` is a macOS VM in UTM that stays switched off. Every run clones it, runs
on the clone and deletes the clone, so each run starts from the same Mac. It holds:

- the user `test`, logged in automatically, **without a password**; FileVault off. The app
  asks for Touch ID or the login password before it writes the key's recovery file, and an
  account without a password is the one case where macOS has nothing to ask for. So the tests
  can go through that step, and the confirmation itself is not tested.
- Remote Login, with the host's public key in `authorized_keys` (SSH takes no empty password,
  only the key), and `sudo` without a password (the tests run in the desktop session, which
  only root can enter from SSH)
- no sleep, screen saver, screen lock or automatic updates
- Xcode, copied from the host, with its license accepted, developer mode on and UI automation
  allowed without a password prompt
- Full Disk Access for PBS Mackup, with the app itself removed again

It never holds the app's configuration, key or token.

Notification banners still appear in it: macOS has no command that turns on Do Not Disturb.
The tests click by position because of that, which keeps a banner sliding in from closing the
menu. If runs still fail around banners, turn on Do Not Disturb by hand in the base VM.

### Rebuilding it

When macOS or Xcode in it are too old, or it is lost:

1. Get a restore image of macOS 27 or later (an `.ipsw`), for example from UTM's "New VM"
   dialog or Apple's download servers.
2. Delete the old VM in UTM, then run `Scripts/ui-test/make-base-vm <image.ipsw>`. It
   installs macOS, creates the user without Setup Assistant, makes the settings above, copies
   Xcode in and shuts the VM down. About 40 minutes, unattended. Run again after a failure, it
   goes on where it stopped.
3. **Full Disk Access (once per base VM)**: macOS takes it only from the screen, in System
   Settings. A UI test does that the way a person would: it opens the list from the app's
   menu, switches on PBS Mackup and confirms. macOS asks for the login password there; the
   test user has none, so the test only presses the button.
   1. Start `mackup-uitest-base` in UTM and wait for its desktop:
      `utmctl start mackup-uitest-base`, then `utmctl ip-address mackup-uitest-base`.
   2. `Scripts/ui-test/run --host <address> --tests BaseVMTests/testGrantFullDiskAccess`
      installs the signed app in it and runs that one test. It passes when the app's menu no
      longer shows the Full Disk Access row.
   3. `Scripts/ui-test/install-for-access --remove` quits the app, removes it with its
      preferences and group container, and shuts the VM down.

   macOS remembers the permission for the app's signature, so later builds signed the same way
   have it too. By hand it is `Scripts/ui-test/install-for-access`, then the app's menu,
   "Open Full Disk Access Settings", and the switch for PBS Mackup.
4. `just ui-test --tests smoke` checks the new base: it passes when a clone boots to the
   desktop and the tests can open the app's menu.
