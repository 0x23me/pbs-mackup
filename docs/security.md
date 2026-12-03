# What is protected

- From the server and the network: what is in the backups, file names included, is encrypted
  on the Mac with a key the server never sees. The server does see the name of each archive,
  which is the name of the folder it holds (`me.pxar` gives your short user name away), the
  name of this Mac's backups (the Mac's own name, unless you changed it), when each backup was
  made and how big it is, and whether it has a settings blob. The token can add backups and
  fetch this Mac's own, still encrypted; it can't delete or prune.
- The backups and the key, from other programs on the Mac: macOS hands the token and the key
  only to the app's run tool, and lets no other developer's program read, replace or delete
  them. The run tool takes requests only from the app, which macOS
  checks by its signature. Started by anything else, at a terminal say, it asks for Touch ID or
  your password before it lists or restores anything or changes the settings, the token or the
  key. It gives the key to nothing but the client it came with, checked by its signature too,
  and before it exports or replaces the key it asks even when it is the app that wants it.
- What is backed up and where to, from other programs: a run goes only by settings the app
  saved and by a key the app stored. It notes both in a folder where macOS asks you before it
  lets another developer's program in. When `config.json` or the key in the Keychain is not what
  was noted, nothing is backed up or read, and the menu says why. The same when nothing is
  noted, as after that folder was removed: what happens to be there is not taken over. Done in
  Settings notes the settings again, importing the recovery copy notes the key.
- The frozen snapshot, which holds a copy of Mail, Messages and everything else in your home
  folder, the files a run restores to check them, the lists of file names that searching a
  backup and measuring a folder leave behind, and the state file and the logs, which name
  files as well: all are in that same folder. So are the pause and what a run goes by to read
  only the folders that changed, which no other program can rewrite to have changes left out.
- Not from a program that runs as you and only wants to be in the way. It can change
  `config.json` or stop the app's launchd jobs. Backups then stop or fail, and the menu says
  so, or a notification after three days without a backup; nothing gets out.
- Not what you are looking at: a file opened from the Backups window is an ordinary copy in the
  cache until the window closes, and so is the log that Open Log shows, until that window
  closes or the app quits.
- Not from the versions before 0.2 as long as their Keychain items exist: those handed the key
  to whoever asked. Delete those items ([coming from 0.1](setup.md#coming-from-01)). If an earlier
  version ran on a Mac you don't trust, make a new key.
- Not from anything that has Full Disk Access or is root, and not from a program you let in
  when macOS asks.
- What the app turns into when it [updates itself](updates.md): it takes an update only from a
  feed and a zip that carry a signature made with the project's update key. For installed
  copies that key alone decides: Sparkle, which installs the update, checks this signature and
  not who code-signed the new app or whether Apple notarized it. So the key is kept away from
  everything else. In the release workflow only one job has it, only in a run for a release's
  tag that the owner approved, and that job signs nothing but the zip the build made, after
  checking the app in it for the project's Developer ID signature and its notarization ticket.
  Someone who had the Developer ID certificate but not this key could not get an update
  accepted. Someone who had this key and could put files on the project's GitHub releases
  could. Not from that.
