import Darwin
import Foundation

// From <membership.h>. Declared by hand because not every SDK exports them via `Darwin` (the
// macos-26 runner's doesn't); libSystem has them regardless.
@_silgen_name("mbr_uid_to_uuid")
private func membershipUUID(ofUID uid: uid_t, _ uuid: UnsafeMutablePointer<UInt8>) -> Int32
@_silgen_name("mbr_uuid_to_id")
private func membershipID(ofUUID uuid: UnsafePointer<UInt8>, _ id: UnsafeMutablePointer<id_t>, _ kind: UnsafeMutablePointer<Int32>) -> Int32

/// Restores a whole home folder onto a freshly set up Mac, as root. Used by `pbs-mackup-run
/// restore-home` (run from another admin account) and by the restore daemon (`RestoreService`,
/// while the user stays logged in). The folder is restored on the same volume as the current
/// home so owners, modes, ACLs and flags survive, then swapped in by rename. The current home
/// is kept under another name.
///
/// The restored files belong to the user from the start, but root still has work to do in
/// them. So the restore goes into a root-only folder (`Places.staging`) until the swap, and root
/// works on it via fds, never paths (`Tree`), so whoever owns folders along the way can't
/// redirect it.
public enum HomeRestore {
    public struct Account: Sendable {
        public let name: String
        public let uid: uid_t
        public let home: URL
    }

    /// Paths used by a restore of `home`.
    public struct Places: Equatable, Sendable {
        public let home: URL
        /// Root-only folder next to `home`: same volume, so the swap is a rename.
        public let staging: URL
        /// The restored folder, inside `staging` until the swap.
        public let restored: URL
        /// Where the previous home folder is kept after the swap, until the user deletes it.
        public let aside: URL

        public init(home: URL) {
            let home = home.standardizedFileURL
            self.home = home
            staging = home.deletingLastPathComponent().appendingPathComponent(".pbs-mackup-restore-\(home.lastPathComponent)")
            restored = staging.appendingPathComponent(home.lastPathComponent)
            aside = URL(fileURLWithPath: home.path + ".before-restore")
        }
    }

    /// Checks that no unfinished restore is in the way and the disk has room for the snapshot.
    public static func preflight(_ places: Places, size: Int64?) throws {
        if exists(places.staging) { try checkStaging(places.staging) }
        guard !exists(places.restored) else {
            throw Failure(description: "\(places.restored.path) is there already, from an earlier restore that did not finish. "
                + "Remove \(places.staging.path) first, as root.")
        }
        guard !exists(places.aside) else {
            throw Failure(description: "\(places.aside.path) is there already, from an earlier restore. Move it out of the way first.")
        }
        if let size, let free = freeBytes(at: places.home.deletingLastPathComponent()), free < size + size / 10 {
            throw Failure(description: "The snapshot takes \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), "
                + "and the disk has \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free.")
        }
    }

    /// Creates the staging folder, or reuses an existing one if it passes `checkStaging`.
    static func makeStaging(_ folder: URL) throws {
        let made = mkdir(folder.path, 0o700) == 0
        guard made || errno == EEXIST else {
            throw Failure(description: "\(folder.path) could not be made: \(String(cString: strerror(errno))).")
        }
        try checkStaging(folder, made: made)
    }

    /// Throws unless `folder` is owned by the effective user (root), mode 700, with no ACL.
    /// A freshly `made` folder is fixed up first; an existing one is only checked.
    static func checkStaging(_ folder: URL, made: Bool = false) throws {
        let refused = Failure(description: "\(folder.path) is not a folder that only \(geteuid() == 0 ? "root" : "its owner") can open. "
            + "Remove it, then restore again.")
        guard let fd = Tree.open(folder.path) else { throw refused }
        defer { close(fd) }
        if made {
            // Drop ACLs inherited from the parent and undo the umask.
            if let none = acl_init(0) {
                acl_set_fd_np(fd, none, ACL_TYPE_EXTENDED)
                acl_free(UnsafeMutableRawPointer(none))
            }
            fchmod(fd, 0o700)
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw refused }
        var named = false
        forEachQualifier(fd) { _, _ in named = true; return true }
        if named { throw refused }
    }

    /// Removes the staging folder and the restored folder in it. Leaves it alone if it isn't
    /// root-only, since then it isn't ours.
    public static func discard(_ places: Places) {
        guard (try? checkStaging(places.staging)) != nil else { return }
        removeRestored(places.staging)
    }

    public static func account(_ name: String) throws -> Account {
        guard let entry = getpwnam(name) else {
            throw Failure(description: "This Mac has no user “\(name)”. Make the account first, with the short name it had on the old Mac.")
        }
        let home = URL(fileURLWithPath: String(cString: entry.pointee.pw_dir))
        guard home.path.hasPrefix("/Users/"), home.pathComponents.count == 3 else {
            throw Failure(description: "\(name)'s home folder is \(home.path), not a folder in /Users.")
        }
        return Account(name: name, uid: entry.pointee.pw_uid, home: home)
    }

    /// Whether any process runs as `uid`. A logged-in user (even fast-user-switched away) has
    /// dozens.
    public static func hasPrograms(uid: uid_t) -> Bool { !programs(uid: uid).isEmpty }

    static func programs(uid: uid_t) -> [pid_t] {
        var request: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: uid)]
        var size = 0
        guard sysctl(&request, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var found = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 8)
        size = found.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&request, 4, &found, &size, nil, 0) == 0 else { return [] }
        return found.prefix(size / MemoryLayout<kinfo_proc>.stride).map(\.kp_proc.p_pid)
    }

    /// `requested` if given, else the newest snapshot holding `archive` in group `host/<from>`.
    /// Without `from`, exactly one group may hold the archive; two Macs with the same home
    /// folder name throw rather than guess.
    public static func choose(from snapshots: [Client.Snapshot], archive: String, requested: String?, group from: String?) throws -> Client.Snapshot {
        if let requested {
            guard let snapshot = snapshots.first(where: { $0.name == requested }) else {
                throw Failure(description: "The namespace has no snapshot \(requested).")
            }
            guard snapshot.archives.contains(archive) else {
                throw Failure(description: "\(requested) has no \(archive); it has \(snapshot.archives.joined(separator: ", ")).")
            }
            return snapshot
        }
        let holding = snapshots.filter { $0.archives.contains(archive) && (from == nil || group(of: $0.name) == "host/\(from!)") }
        guard let newest = holding.max(by: { $0.time < $1.time }) else {
            let seen = Set(snapshots.flatMap(\.archives)).sorted()
            throw Failure(description: "No snapshot\(from.map { " of host/\($0)" } ?? "") holds \(archive)."
                + (seen.isEmpty ? "" : " The archives there: \(seen.joined(separator: ", ")). Name one with --archive."))
        }
        let groups = Set(holding.map { group(of: $0.name) }).sorted()
        guard groups.count == 1 else {
            throw Failure(description: "Backups of more than one Mac hold \(archive): \(groups.joined(separator: ", ")). Say which with --from, as in --from \(groups[0].dropFirst(5)).")
        }
        return newest
    }

    /// `host/<id>` of `host/<id>/<time>`.
    static func group(of snapshot: String) -> String {
        snapshot.split(separator: "/").prefix(2).joined(separator: "/")
    }

    public static func freeBytes(at url: URL) -> Int64? {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return nil }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    /// Restores `archive` into `places.restored` (must not exist), streaming client output to
    /// `output`. On failure, cleans up everything.
    public static func restore(_ client: Client, snapshot: String, archive: String, into places: Places,
                               output: (Data) -> Void) throws {
        try Client.check(snapshot: snapshot, archives: [archive])
        let folder = places.restored
        try makeStaging(places.staging)
        guard !exists(folder) else { throw Failure(description: "\(folder.path) is there already, from an earlier try. Remove it first.") }
        do {
            let result = try client.start(["restore", snapshot, archive, folder.path], mergingErrors: true).finish(output: output)
            guard result.status == 0 else {
                throw Failure(description: "The client could not restore \(archive) (exit status \(result.status)); nothing was changed.")
            }
            guard exists(folder) else { throw Failure(description: "The client restored nothing into \(folder.path).") }
        } catch {
            discard(places)
            throw error
        }
    }

    /// What to do with a restored item, based on its mode.
    enum Admission: Equatable {
        case keep
        /// Setuid/setgid regular file: keep it with this mode (bits stripped).
        case clear(mode_t)
        /// Device file: delete it.
        case remove
    }

    /// The client restores owners, modes and device nodes as archived, and anyone with the
    /// encryption key can craft an archive. A root-owned setuid file, a setgid-admin file or a
    /// disk device node would land in the home folder as-is (the volume honours them) and give
    /// a standard user a path to root. Home folders have no legitimate use for them, so:
    /// - regular files lose setuid/setgid, even user-owned ones (a privileged group is as bad);
    /// - char and block devices are removed;
    /// - directories keep their bits: on macOS setgid on a dir is a no-op (new items inherit
    ///   the dir's group anyway) and setuid is ignored;
    /// - pipes, sockets and symlinks are left alone.
    static func admission(of mode: mode_t) -> Admission {
        switch mode & S_IFMT {
        case S_IFCHR, S_IFBLK: return .remove
        case S_IFREG where mode & (S_ISUID | S_ISGID) != 0: return .clear(mode & 0o7777 & ~(S_ISUID | S_ISGID))
        default: return .keep
        }
    }

    /// Result of `settle`.
    struct Settled {
        /// Items chowned from the old uid to the new one, and those that failed.
        var reowned = 0
        var notReowned: [String] = []
        /// Files with setuid/setgid stripped, and device files removed.
        var cleared = Leftovers()
        var removed = Leftovers()
        /// Setuid/setgid files and devices root could not fix.
        var unsafe = Leftovers()
        /// ACL ids unknown on this Mac. From another Mac that is the old owner: ACLs name users
        /// by GeneratedUID, which a new account gets fresh. Default home ACLs only name group
        /// everyone (known everywhere); `Public/Drop Box` names the owner.
        var strangers: Set<UUID> = []
    }

    /// Single pass over everything below `root` (can be millions of items): applies
    /// `admission`, chowns `old` to `new` (nil if the uid didn't change), and collects ACL ids
    /// unknown on this Mac.
    static func settle(_ root: URL, from old: uid_t?, to new: uid_t) -> Settled {
        var settled = Settled()
        let group = gid_t(bitPattern: -1)
        Tree.walk(root) { item in
            let admission = admission(of: item.info.st_mode)
            let reowning = item.info.st_uid == old
            if admission == .remove {
                // Devices can't be opened as an fd; unlink by name relative to the parent fd.
                var left = Leftovers()
                if Tree.remove(item.name, in: item.parent, at: item.path, left: &left) {
                    settled.removed.add(item.path)
                } else {
                    settled.unsafe.add(item.path)
                }
                return
            }
            if item.isSpecial {
                // Socket or pipe: no fd either.
                guard reowning else { return }
                if fchownat(item.parent, item.name, new, group, AT_SYMLINK_NOFOLLOW) == 0 {
                    settled.reowned += 1
                } else {
                    settled.notReowned.append(item.path)
                }
                return
            }
            // Via the fd we act on the same item whose mode and owner we just checked.
            let opened: Void? = item.withDescriptor { fd in
                if admission != .keep || reowning {
                    _ = unlocked(fd, item.info) {
                        // Strip bits before chown, so the file is never user-owned with them set.
                        if case .clear(let mode) = admission {
                            if fchmod(fd, mode) == 0 { settled.cleared.add(item.path) } else { settled.unsafe.add(item.path) }
                        }
                        if reowning {
                            if fchown(fd, new, group) == 0 { settled.reowned += 1 } else { settled.notReowned.append(item.path) }
                        }
                        return true
                    }
                }
                forEachQualifier(fd) { id, _ in
                    if !isKnown(id) { settled.strangers.insert(id) }
                    return false
                }
            }
            if opened == nil {
                if admission != .keep { settled.unsafe.add(item.path) }
                if reowning { settled.notReowned.append(item.path) }
            }
        }
        return settled
    }

    public static func replaceInACLs(_ root: URL, _ old: UUID, with new: UUID) -> (changed: Int, failed: [String]) {
        var changed = 0, failed: [String] = []
        Tree.walk(root) { item in
            item.withDescriptor { fd in
                guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return }
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                var touched = false
                forEachEntry(acl) { entry in
                    guard let qualifier = acl_get_qualifier(entry) else { return }
                    defer { acl_free(qualifier) }
                    let guid = qualifier.assumingMemoryBound(to: guid_t.self)
                    guard UUID(uuid: guid.pointee.g_guid) == old else { return }
                    var replacement = guid_t(g_guid: new.uuid)
                    if acl_set_qualifier(entry, &replacement) == 0 { touched = true }
                }
                guard touched else { return }
                if unlocked(fd, item.info, { acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 }) { changed += 1 } else { failed.append(item.path) }
            }
        }
        return (changed, failed)
    }

    public static func generatedUID(of uid: uid_t) -> UUID? {
        var id = UUID().uuid
        let status = withUnsafeMutableBytes(of: &id) { membershipUUID(ofUID: uid, $0.baseAddress!.assumingMemoryBound(to: UInt8.self)) }
        return status == 0 ? UUID(uuid: id) : nil
    }

    /// iCloud Drive / File Provider data and state, left out of a restore. It syncs back after
    /// sign-in; restoring a stale copy with stale state would leave the provider to reconcile.
    public static let cloudFolders = ["Library/Mobile Documents", "Library/CloudStorage", "Library/Application Support/CloudDocs",
                                      "Library/Application Support/FileProvider",
                                      "Library/Containers/com.apple.CloudDocs.iCloudDriveFileProvider",
                                      "Library/Containers/com.apple.CloudDocs.iCloudDriveFileProviderManaged"]

    /// Post-restore fixups before the swap: apply `admission`, remap the old owner to `account`
    /// in owners and ACLs, drop the cloud folders. Returns user-facing notes. Throws if any
    /// setuid/setgid file or device remains, so the folder is never swapped in.
    public static func adapt(_ restored: URL, to account: Account) throws -> [String] {
        var notes: [String] = []
        var info = stat()
        let old = lstat(restored.path, &info) == 0 && info.st_uid != account.uid ? info.st_uid : nil
        let settled = settle(restored, from: old, to: account.uid)
        guard settled.unsafe.isEmpty else {
            throw Failure(description: "\(settled.unsafe.count.formatted()) \(settled.unsafe.count == 1 ? "item" : "items") of the restored folder "
                + "would run as another user or reach a device, and could not be changed: \(settled.unsafe.paths.joined(separator: ", ")). "
                + "The restored folder is not put in place.")
        }
        if !settled.cleared.isEmpty {
            let count = settled.cleared.count
            notes.append("\(count.formatted()) \(count == 1 ? "file was" : "files were") set to run as their owner or group (setuid, setgid); "
                + "that was taken off, as a home folder has no use for it: \(settled.cleared.paths.joined(separator: ", "))")
        }
        if !settled.removed.isEmpty {
            let count = settled.removed.count
            notes.append("\(count.formatted()) device \(count == 1 ? "file was" : "files were") left out, as a home folder has no use for them: "
                + settled.removed.paths.joined(separator: ", "))
        }
        if let old {
            notes.append("\(settled.reowned.formatted()) files are now owned by your account on this Mac (uid \(old) on the old Mac, \(account.uid) here).")
            if !settled.notReowned.isEmpty { notes.append("These still belong to uid \(old): \(settled.notReowned.prefix(10).joined(separator: ", "))") }
        }
        let strangers = settled.strangers
        if strangers.count == 1, let stranger = strangers.first, let new = generatedUID(of: account.uid) {
            let replaced = replaceInACLs(restored, stranger, with: new)
            notes.append("Sharing permissions that named you on the old Mac now name your account here (\(replaced.changed) \(replaced.changed == 1 ? "item" : "items")).")
            if !replaced.failed.isEmpty { notes.append("These ACLs could not be changed: \(replaced.failed.prefix(10).joined(separator: ", "))") }
        } else if strangers.count > 1 {
            notes.append("ACLs name \(strangers.count) users or groups this Mac does not know; they were left as they are.")
        }
        if removeCloudFolders(from: restored) {
            notes.append("iCloud Drive and other cloud storage were left out. They sync again once you sign in.")
        }
        return notes
    }

    /// Removes `cloudFolders`; returns whether any existed. Walks component by component via
    /// fds without following symlinks: a backup could put a symlink at `Library` pointing
    /// anywhere.
    static func removeCloudFolders(from restored: URL) -> Bool {
        guard let root = Tree.open(restored.path) else { return false }
        defer { close(root) }
        var found = false
        for folder in cloudFolders {
            let names = folder.split(separator: "/").map(String.init)
            guard let name = names.last, let parent = Tree.open(Array(names.dropLast()), below: root) else { continue }
            defer { close(parent) }
            var info = stat(), left = Leftovers()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            Tree.remove(name, in: parent, at: folder, left: &left)
            found = true
        }
        return found
    }

    /// Empties the aside folder, called by the app at Finish, running as the user. Not done by
    /// the daemon: the user can modify that folder, and root deleting inside a user-writable
    /// tree can be redirected to other files. Returns what couldn't be deleted. The empty folder
    /// itself stays; it's in /Users, so the daemon rmdirs it on finish.
    public static func emptyAside(of state: RestoreState) -> Leftovers {
        guard state.phase == .done, state.uid == getuid() else { return Leftovers() }
        return empty(URL(fileURLWithPath: state.aside))
    }

    /// Removes the contents of `folder`, not the folder.
    static func empty(_ folder: URL) -> Leftovers {
        var left = Leftovers()
        guard let (parent, name) = Tree.parent(of: folder) else { return left }
        defer { close(parent) }
        Tree.remove(name, in: parent, at: folder.path, itself: false, left: &left)
        return left
    }

    /// Whether `name` has any login session (console, fast-user-switched, or remote), per utmpx.
    public static func isLoggedIn(_ name: String) -> Bool {
        setutxent()
        defer { endutxent() }
        while let entry = getutxent() {
            guard entry.pointee.ut_type == USER_PROCESS else { continue }
            let user = withUnsafeBytes(of: entry.pointee.ut_user) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if user == name { return true }
        }
        return false
    }

    /// Kills what macOS keeps running for a logged-out user: boots out their launchd domain
    /// (some agents hold home files open, e.g. the Messages database), then SIGTERM and, after
    /// 5 s, SIGKILL to anything still running as them (e.g. `languageassetd`). Call only when
    /// the user has no login session. Returns whether no process is left.
    public static func endBackgroundSession(uid: uid_t) -> Bool {
        tool("/bin/launchctl", ["bootout", "user/\(uid)"])
        if waitUntilGone(uid: uid, seconds: 10) { return true }
        for signal in [SIGTERM, SIGKILL] {
            programs(uid: uid).forEach { kill($0, signal) }
            if waitUntilGone(uid: uid, seconds: 5) { return true }
        }
        return false
    }

    private static func waitUntilGone(uid: uid_t, seconds: Int) -> Bool {
        for _ in 0..<(seconds * 4) {
            if !hasPrograms(uid: uid) { return true }
            usleep(250_000)
        }
        return !hasPrograms(uid: uid)
    }

    /// Moves home to `aside`, then restored to home; rolls back the first rename if the second
    /// fails. Removes the then-empty staging folder.
    public static func swap(_ places: Places) throws {
        let (home, restored, aside) = (places.home, places.restored, places.aside)
        // If others could get into staging, its contents can't be trusted.
        try checkStaging(places.staging)
        guard exists(restored) else { throw Failure(description: "The restored folder is no longer at \(restored.path).") }
        guard !exists(aside) else { throw Failure(description: "\(aside.path) is there already. Move it out of the way first.") }
        let hadHome = exists(home)
        if hadHome, rename(home.path, aside.path) != 0 {
            throw Failure(description: "\(home.path) could not be moved aside: \(String(cString: strerror(errno)))."
                + (errno == EPERM ? " Give Terminal Full Disk Access in System Settings and run the command again." : ""))
        }
        if rename(restored.path, home.path) != 0 {
            let reason = String(cString: strerror(errno))
            if hadHome { rename(aside.path, home.path) }
            throw Failure(description: "The restored folder could not take the place of \(home.path): \(reason). It is still at \(restored.path).")
        }
        rmdir(places.staging.path)
    }

    // MARK: - Owners and ACLs

    /// Runs `change` with `Tree.locks` (e.g. Finder's lock) cleared, since they block even root
    /// from changing owner or ACL, then restores them.
    static func unlocked(_ fd: Int32, _ info: stat, _ change: () -> Bool) -> Bool {
        let locked = info.st_flags & Tree.locks != 0
        if locked { fchflags(fd, info.st_flags & ~Tree.locks) }
        defer { if locked { fchflags(fd, info.st_flags) } }
        return change()
    }

    static func forEachEntry(_ acl: acl_t, _ body: (acl_entry_t) -> Void) {
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, which, &entry) == 0, let current = entry {
            which = ACL_NEXT_ENTRY.rawValue
            body(current)
        }
    }

    /// Calls `body` with each ACL entry's qualifier until it returns true.
    static func forEachQualifier(_ fd: Int32, _ body: (UUID, acl_entry_t) -> Bool) {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var stop = false
        forEachEntry(acl) { entry in
            guard !stop, let qualifier = acl_get_qualifier(entry) else { return }
            defer { acl_free(qualifier) }
            stop = body(UUID(uuid: qualifier.assumingMemoryBound(to: guid_t.self).pointee.g_guid), entry)
        }
    }

    /// Whether `id` resolves to a user or group on this Mac.
    static func isKnown(_ id: UUID) -> Bool {
        var uuid = id.uuid, found = id_t(), kind: Int32 = 0
        return withUnsafeBytes(of: &uuid) { membershipID(ofUUID: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), &found, &kind) } == 0
    }
}
