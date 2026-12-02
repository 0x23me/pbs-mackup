import Foundation
import Security

/// File locations for the app and the run tool. In debug builds `PBS_MACKUP_HOME` moves
/// everything under one folder (used by the tests).
public enum Paths {
    /// Always nil in release builds, so env vars can't redirect the config or the Keychain.
    static var override: URL? {
        #if DEBUG
        return ProcessInfo.processInfo.environment["PBS_MACKUP_HOME"].map { URL(fileURLWithPath: $0) }
        #else
        return nil
        #endif
    }
    /// From the user database (getpwuid), not Foundation, which honours `CFFIXED_USER_HOME`.
    /// Env vars must not be able to move the config.
    static let home: URL = {
        var user = passwd(), found: UnsafeMutablePointer<passwd>?
        var text = [CChar](repeating: 0, count: 4096)
        guard getpwuid_r(getuid(), &user, &text, text.count, &found) == 0, found != nil, let folder = user.pw_dir else {
            return FileManager.default.homeDirectoryForCurrentUser
        }
        return URL(fileURLWithPath: String(cString: folder), isDirectory: true)
    }()

    public static var support: URL {
        override?.appendingPathComponent("support") ?? home.appendingPathComponent("Library/Application Support/pbs-mackup")
    }
    public static var cache: URL {
        override?.appendingPathComponent("cache") ?? home.appendingPathComponent("Library/Caches/pbs-mackup")
    }
    /// In the support folder so users can edit it by hand; `Seal` detects changes.
    public static var config: URL { support.appendingPathComponent("config.json") }
    /// Seal, state file, pause file and logs: shared between app and run tool, and no other
    /// program may change them. The state file decides when a run is due and which folders are
    /// carried over unread from the last backup; it and the logs contain file names. The group
    /// container keeps other developers' programs out. Debug builds have none and fall back to
    /// the support folder, which only guards against accidents.
    public static var guardedSupport: URL { groupContainer ?? support }
    public static var state: URL { guardedSupport.appendingPathComponent("state.json") }
    public static var logs: URL { guardedSupport.appendingPathComponent("logs") }
    public static var lock: URL { cache.appendingPathComponent("run.lock") }
    /// For data no other program may read: the mounted APFS snapshot (the whole home folder,
    /// Mail and Messages included), files restored for verification, a new key on its way into
    /// the Keychain, and file name lists (`index`, `sizes`, `changedFolders`). The cache is
    /// readable by every process of the user; the group container makes macOS ask the user
    /// before another developer's program gets in. Debug builds have none and use the cache.
    public static var guarded: URL { groupContainer ?? cache }
    public static var mount: URL { guarded.appendingPathComponent("mnt") }
    /// The client's `HOME`; see `Client.environment`.
    public static var clientHome: URL { guarded.appendingPathComponent("client") }
    /// See `Seal`.
    public static var seal: URL { guardedSupport.appendingPathComponent("seal.json") }
    private static let groupContainer: URL? = Identity.team.map { team in
        let group = "\(team).\(Identity.bundleID)"
        // Apple says to call containerURL before using the folder. Its result is ignored because
        // Foundation's home folder can be redirected by env vars; the path is built from `home`.
        _ = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        return home.appendingPathComponent("Library/Group Containers/\(group)")
    }
    /// One file per searched snapshot, listing every name in the home folder.
    public static var index: URL { guarded.appendingPathComponent("index") }
    /// Last measured size of each backed-up folder, one file each.
    public static var sizes: URL { guarded.appendingPathComponent("sizes") }
    /// Marker files a run writes to track the change log's progress; see `ChangeLog`. Every
    /// change reported in this folder is treated as a marker, not a user change, so a symlink
    /// here to the home folder would drop all changes. Hence `guarded`, and `ChangeLog` also
    /// rejects a symlink.
    public static var changeMarker: URL { guarded.appendingPathComponent("changes") }
    /// Uploaded as `settings.conf`; exists only during a run. Lists the login items.
    public static var settingsManifest: URL { guarded.appendingPathComponent("settings.json") }
    /// Folders changed since the last backup, for the client; exists only during a run.
    public static var changedFolders: URL { guarded.appendingPathComponent("changed-folders") }
    /// Files opened from a backup for preview, and Open Log's copy of a log. Emptied when the
    /// Backups window closes and when the app starts or quits. In the cache, not `guarded`,
    /// because they're opened by other developers' apps.
    public static var preview: URL { cache.appendingPathComponent("preview") }

    /// Creates `index` or `sizes`, excluded from backups. Unlike the cache, the guarded folder
    /// is backed up, so otherwise each backup would include the previous one's name lists.
    static func createLeftOutOfBackups(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var folder = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    /// Removes the name lists and the change marker from the cache, where they were once kept.
    /// No-op when the guarded folder is the cache.
    public static func removeNamesFromCache() { removeNames(from: cache, nowIn: guarded) }

    static func removeNames(from cache: URL, nowIn guarded: URL) {
        guard guarded.path != cache.path else { return }
        // removeItem deletes a symlink itself, not its target.
        for item in [index, sizes, settingsManifest, changedFolders, changeMarker] {
            try? FileManager.default.removeItem(at: cache.appendingPathComponent(item.lastPathComponent))
        }
    }

    /// Moves the state file, pause file and logs from the support folder, where they were once
    /// kept, to `guardedSupport`, removing the old copies. No-op if they're the same folder.
    ///
    /// The app and the run tool both call this at startup, possibly concurrently, so every
    /// step is idempotent. The state file is never written over an existing one (see
    /// `writePrivately`), so a run's newer state isn't clobbered; the pause file goes to
    /// whoever unlinks the old one first.
    public static func takeOverFromSupport() { takeOver(from: support, into: guardedSupport) }

    static func takeOver(from old: URL, into new: URL, now: Date = Date()) {
        guard old.standardizedFileURL.path != new.standardizedFileURL.path else { return }
        let files = FileManager.default
        let oldLogs = old.appendingPathComponent(logs.lastPathComponent), newLogs = new.appendingPathComponent(logs.lastPathComponent)
        let oldState = old.appendingPathComponent(state.lastPathComponent), newState = new.appendingPathComponent(state.lastPathComponent)
        let oldPaused = old.appendingPathComponent(paused.lastPathComponent), newPaused = new.appendingPathComponent(paused.lastPathComponent)

        // Any program could have written the old state file, so only the fields the menu shows
        // are kept; see `State.takenOver`.
        if !exists(newState), let data = readRegularFile(oldState),
           let found = try? JSONDecoder.iso8601.decode(State.self, from: data),
           let encoded = try? State.takenOver(from: found, logs: (oldLogs, newLogs), now: now).encoded() {
            _ = try? writePrivately(encoded, to: newState, replacing: false)
        }
        try? files.removeItem(at: oldState)

        // Only whoever unlinks the old file creates the new one, so a pause the user has since
        // resumed doesn't come back.
        if unlink(oldPaused.path) == 0 {
            try? files.createDirectory(at: new, withIntermediateDirectories: true)
            let file = open(newPaused.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if file >= 0 { close(file) }
        }

        // Only regular files with log names, in a real (non-symlink) logs folder: a symlink
        // could point at any of the user's files.
        var folder = stat()
        if lstat(oldLogs.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR {
            for name in (try? files.contentsOfDirectory(atPath: oldLogs.path)) ?? [] where isLogName(name) {
                var info = stat()
                let from = oldLogs.appendingPathComponent(name), to = newLogs.appendingPathComponent(name)
                guard lstat(from.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      (try? createLogs(newLogs)) != nil, renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else { continue }
                fchmodat(AT_FDCWD, to.path, 0o600, AT_SYMLINK_NOFOLLOW)
            }
        }
        try? files.removeItem(at: oldLogs)
    }

    /// Run log names: the start time as `2026-11-12T140005.log`, with `-N` appended on a clash.
    static func isLogName(_ name: String) -> Bool {
        name.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}(-[0-9]{1,2})?\.log/#) != nil
    }

    /// Creates the logs folder with mode 0700. chmod doesn't follow a symlink here, and a run
    /// won't write a log through one (`Runner.createLog`).
    static func createLogs(_ folder: URL = logs) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        fchmodat(AT_FDCWD, folder.path, 0o700, AT_SYMLINK_NOFOLLOW)
    }

    /// The log a run's record names, if Open Log may show it: a regular file directly in the
    /// logs folder, with a run log name, not a symlink elsewhere. Otherwise nil. A copy is what
    /// gets opened; see `copyToLookAt`.
    public static func logToOpen(_ named: String?) -> URL? {
        guard let named else { return nil }
        let file = URL(fileURLWithPath: named).resolvingSymlinksInPath()
        guard file.deletingLastPathComponent().path == logs.resolvingSymlinksInPath().path, isLogName(file.lastPathComponent),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return file
    }

    /// Not the mount point: mounting creates it, so if that's refused only the mount fails.
    public static func createFolders() throws {
        for folder in [support, cache] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try createLogs()
    }
}

/// Names derived from the app's bundle ID: the run tool is signed as `.tool` (also the Keychain
/// service), the client as `.client`, and the launchd jobs are `.scheduled`, `.manual` and
/// `.helper`. Both app and run tool read the ID from the app bundle, so the build script is the
/// only place that sets it. Outside a bundle (debug builds, tests) the build script's default
/// is used.
public enum Identity {
    /// The outermost `.app` containing `executable` (the run tool has its own nested bundle;
    /// see `Scripts/bundle.sh`). Nil if not in a `Contents/MacOS`. `executable` must already
    /// have symlinks resolved.
    static func app(of executable: URL) -> URL? {
        let programs = executable.deletingLastPathComponent(), contents = programs.deletingLastPathComponent()
        var bundle = contents.deletingLastPathComponent()
        guard programs.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents", bundle.pathExtension == "app" else {
            return nil
        }
        // A bundle inside another app's `Contents` belongs to that app.
        while true {
            let contents = bundle.deletingLastPathComponent().deletingLastPathComponent()
            let around = contents.deletingLastPathComponent()
            guard contents.lastPathComponent == "Contents", around.pathExtension == "app" else { return bundle }
            bundle = around
        }
    }

    /// `Contents/MacOS/pbs-mackup-run` may be a symlink into the run tool's own bundle, so
    /// resolve it first.
    public static let app: URL? = Bundle.main.executableURL.flatMap { app(of: $0.resolvingSymlinksInPath()) }

    public static let bundleID: String = app.flatMap { Bundle(url: $0)?.bundleIdentifier } ?? "me.0x23.pbs-mackup"

    public static var toolIdentifier: String { bundleID + ".tool" }
    /// Whether the run tool has its own bundle with a versioned Info.plist. Only when built with
    /// a provisioning profile for it (see `Scripts/bundle.sh`); otherwise it's a bare binary.
    static var toolHasBundle: Bool {
        app.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Helpers/PBSMackupRun.app/Contents/Info.plist").path) } ?? false
    }
    public static var scheduledLabel: String { bundleID + ".scheduled" }
    /// For manual backups. Not a background job, so it gets the performance cores and
    /// unthrottled disk and network I/O.
    public static var manualLabel: String { bundleID + ".manual" }
    /// launchd job and XPC service the app uses for anything needing the token or key.
    public static var helperLabel: String { bundleID + ".helper" }
    public static var jobs: [String] { [scheduledLabel, manualLabel, helperLabel] }
    /// Root launchd daemon (and service) for restoring a whole home folder. Registered only
    /// during such a restore; see `RestoreService`.
    public static var restoreLabel: String { bundleID + ".restore" }
    /// Authorization right for a home folder restore. Requires admin authentication by
    /// default; admins can tighten it.
    public static var restoreRight: String { bundleID + ".restore-home" }

    /// Team ID from our own code signature. Nil unless team-signed, and always in debug builds.
    public static let team: String? = {
        #if DEBUG
        return nil
        #else
        if case .team(let team) = Signature.own { return team }
        return nil
        #endif
    }()
}

/// Code signature checks. The run tool only hands the token and key to a client signed by the
/// same team; see `Client.start`.
enum Signature {
    enum Signer: Equatable {
        case team(String)
        /// Ad hoc signed.
        case nobody
        /// Can't tell: the running code no longer matches the file on disk, or it's Apple's.
        case unknown
    }

    static func requirement(_ text: String) -> SecRequirement? {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    /// Minimum peer version in connection requirements: the run tool (as helper or root)
    /// requires it of the app, and the app of a bundled run tool. Without it, every release
    /// ever signed with the same identifier stays trusted forever, including one with a bug
    /// that lets foreign code run as the app. 0.2.0 is the first release where the run tool
    /// only answers the app.
    /// - Raise it to the release that fixes such a bug, never above the built version, or the
    ///   app can't reach its own run tool.
    /// - Compared numerically per component (kCFCompareNumerically), so 0.10.0 > 0.9.0.
    static let lowestVersion = "0.2.0"

    /// Minimum version to require of peer `identifier`, or nil. A bare run tool has no
    /// Info.plist, and a requirement on a missing key never passes, so it gets none.
    static func lowestVersion(of identifier: String) -> String? {
        if identifier == Identity.bundleID { return lowestVersion }
        if identifier == Identity.toolIdentifier, Identity.toolHasBundle { return lowestVersion }
        return nil
    }

    /// Code requirement text for Team ID `team`, optionally pinning `identifier` and a minimum
    /// CFBundleShortVersionString.
    static func requirementText(team: String, identifier: String? = nil, fromVersion version: String? = nil) -> String? {
        // All three are interpolated into the requirement, so allow only alphanumerics (plus
        // `.-` in the identifier and `.` in the version).
        func plain(_ text: String, also: String = "") -> Bool {
            !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || also.contains($0)) }
        }
        guard plain(team), identifier.map({ plain($0, also: ".-") }) ?? true, version.map({ plain($0, also: ".") }) ?? true else {
            return nil
        }
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
            + (identifier.map { " and identifier \"\($0)\"" } ?? "")
            + (version.map { " and info[CFBundleShortVersionString] >= \"\($0)\"" } ?? "")
    }

    /// Pass `identifier` to tell apart the team's programs, which are trusted with
    /// different things.
    static func requirement(team: String, identifier: String? = nil) -> SecRequirement? {
        requirementText(team: team, identifier: identifier).flatMap(requirement)
    }

    /// Checks the file on disk, including that it's unmodified.
    static func isSigned(_ file: URL, as requirement: SecRequirement) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    static func running(_ pid: pid_t) -> SecCode? {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess else { return nil }
        return code
    }

    /// Checks the running code, which closes the window where the file is swapped between
    /// the check on disk and launch.
    static func isSigned(_ code: SecCode, as requirement: SecRequirement) -> Bool {
        SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// Nil for unsigned/ad hoc code.
    static func team(in code: SecStaticCode) -> String? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess else { return nil }
        return (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    static func signer(of code: SecCode) -> Signer {
        // Read the team from the file on disk, then confirm it against the running code.
        var onDisk: SecStaticCode?
        if SecCodeCopyStaticCode(code, [], &onDisk) == errSecSuccess, let onDisk, let team = team(in: onDisk),
           let requirement = requirement(team: team), isSigned(code, as: requirement) {
            return .team(team)
        }
        if let adHoc = requirement("! anchor apple generic"), isSigned(code, as: adHoc) { return .nobody }
        return .unknown
    }

    static let own: Signer = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return .unknown }
        return signer(of: code)
    }()
}
