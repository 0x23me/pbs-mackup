import Darwin
import Foundation

/// File operations below a folder that are safe against concurrent symlink swaps.
/// Paths are resolved on every call, so whoever owns a folder along the way can swap in a
/// symlink between two calls; for root that's a route to anyone's files. So below the root no
/// paths are used: each folder is opened relative to its parent with O_NOFOLLOW, and items are
/// accessed by name in an open folder or, better, by their own fd, which can't change identity.
enum Tree {
    /// Finder's "Locked" and similar flags; they block changes and deletion, even by root.
    static let locks = UInt32(UF_IMMUTABLE | UF_APPEND)

    private static let folderFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    /// Opens the folder at `path`; nil if the last component is a symlink or not a folder.
    /// Earlier components are followed normally: the caller vouches for the root's location.
    static func open(_ path: String) -> Int32? {
        let fd = Darwin.open(path, folderFlags)
        return fd >= 0 ? fd : nil
    }

    /// Opens `names` one level at a time below `root`, never following symlinks. Nil if any is a
    /// symlink, not a folder, or missing. Empty `names` returns a dup of `root`.
    static func open(_ names: [String], below root: Int32) -> Int32? {
        var current = fcntl(root, F_DUPFD_CLOEXEC, 0)
        for name in names where current >= 0 {
            let next = openat(current, name, folderFlags)
            close(current)
            current = next
        }
        return current >= 0 ? current : nil
    }

    /// Opens the parent folder of `url` and returns it with `url`'s last component.
    static func parent(of url: URL) -> (folder: Int32, name: String)? {
        let name = url.lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else { return nil }
        let fd = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        return fd >= 0 ? (fd, name) : nil
    }

    /// Opens `name` in `parent` and checks it's still the item `info` describes (same dev/inode
    /// and type). A symlink is opened itself, not followed. Nil for sockets, pipes and devices
    /// (opening them has side effects) or if the item was replaced. `forcing` is for items about
    /// to be deleted: if permissions lock out the owner, they're loosened first.
    static func descriptor(of name: String, in parent: Int32, matching info: stat, forcing: Bool = false) -> Int32? {
        let kind = info.st_mode & S_IFMT
        let flags: Int32
        switch kind {
        case S_IFDIR: flags = folderFlags
        // O_SYMLINK opens a symlink itself; other files are unaffected.
        case S_IFREG, S_IFLNK: flags = O_RDONLY | O_SYMLINK | O_NONBLOCK | O_NOCTTY | O_CLOEXEC
        default: return nil
        }
        var fd = openat(parent, name, flags)
        if fd < 0, errno == EACCES, forcing, geteuid() != 0 {
            // Not root, so the owner is locked out by mode or ACL. Fix both by name, since
            // there's no fd yet; a user can only do that to their own files anyway. Root never
            // does this: a chmod by name could hit whatever has that name by then.
            if info.st_flags & locks != 0 { setFlags(info.st_flags & ~locks, of: name, in: parent) }
            removeACL(of: name, in: parent)
            fchmodat(parent, name, (info.st_mode & 0o7777) | (kind == S_IFDIR ? 0o700 : 0o400), AT_SYMLINK_NOFOLLOW)
            fd = openat(parent, name, flags)
        }
        guard fd >= 0 else { return nil }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_mode & S_IFMT == kind else {
            close(fd)
            return nil
        }
        return fd
    }

    static func names(in folder: Int32) -> [String] {
        // closedir closes the fd, so give it a dup.
        let copy = fcntl(folder, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { return [] }
        guard let listing = fdopendir(copy) else { close(copy); return [] }
        defer { closedir(listing) }
        rewinddir(listing)
        var names: [String] = []
        while let entry = readdir(listing) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    /// Sets file flags by name, for items that can't be opened. Doesn't follow symlinks.
    @discardableResult
    static func setFlags(_ flags: UInt32, of name: String, in parent: Int32) -> Bool {
        var list = attrlist(bitmapcount: UInt16(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: attrgroup_t(ATTR_CMN_FLAGS),
                            volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0)
        var flags = flags
        return setattrlistat(parent, name, &list, &flags, MemoryLayout<UInt32>.size, UInt32(FSOPT_NOFOLLOW)) == 0
    }

    /// Removes the ACL of an item that can't be opened. There's no *at() variant, so this uses
    /// the folder's current path; only safe for a user on their own files. Root ignores ACLs
    /// and never calls this.
    private static func removeACL(of name: String, in parent: Int32) {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard geteuid() != 0, fcntl(parent, F_GETPATH, &buffer) == 0, let none = acl_init(0) else { return }
        acl_set_link_np(buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } + "/" + name, ACL_TYPE_EXTENDED, none)
        acl_free(UnsafeMutableRawPointer(none))
    }

    // MARK: - Walking

    struct Item {
        /// Open parent folder and the item's name in it.
        let parent: Int32
        let name: String
        /// Path relative to the walk's root, which is ".".
        let path: String
        let info: stat
        /// Already-open fd for folders the walk descends into.
        fileprivate let opened: Int32?

        /// Socket, pipe or device: no fd to work with.
        var isSpecial: Bool {
            let kind = info.st_mode & S_IFMT
            return kind != S_IFDIR && kind != S_IFREG && kind != S_IFLNK
        }

        /// Runs `body` with an fd for the item (see `descriptor`); nil if none can be opened.
        @discardableResult
        func withDescriptor<T>(_ body: (Int32) -> T) -> T? {
            if let opened { return body(opened) }
            guard let fd = Tree.descriptor(of: name, in: parent, matching: info) else { return nil }
            defer { close(fd) }
            return body(fd)
        }
    }

    /// Calls `body` for `root` and everything below it, pre-order, without following symlinks
    /// or crossing volumes.
    static func walk(_ root: URL, _ body: (Item) -> Void) {
        guard let (parent, name) = parent(of: root) else { return }
        defer { close(parent) }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        visit(name, in: parent, at: ".", volume: info.st_dev, body)
    }

    private static func visit(_ name: String, in parent: Int32, at path: String, volume: dev_t, _ body: (Item) -> Void) {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        // A mount point is reported but not entered.
        let enter = info.st_mode & S_IFMT == S_IFDIR && info.st_dev == volume
        let fd = enter ? descriptor(of: name, in: parent, matching: info) : nil
        defer { if let fd { close(fd) } }
        body(Item(parent: parent, name: name, path: path, info: info, opened: fd))
        guard let fd else { return }
        for child in names(in: fd) {
            visit(child, in: fd, at: path == "." ? child : path + "/" + child, volume: volume, body)
        }
    }

    // MARK: - Removing

    /// Recursively deletes `name` in `parent` (`itself: false` empties a folder but keeps it).
    /// Clears whatever blocks deletion first: lock flags, ACLs, a folder without owner write
    /// access. Symlinks are removed, not followed; other volumes aren't entered. Failures are
    /// recorded in `left` under `path`. Returns whether everything is gone.
    @discardableResult
    static func remove(_ name: String, in parent: Int32, at path: String, itself: Bool = true, left: inout Leftovers) -> Bool {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        // Only a folder can be emptied; a symlink in its place is left alone.
        guard itself || info.st_mode & S_IFMT == S_IFDIR else { return false }
        return remove(name, in: parent, at: path, info, itself: itself, volume: info.st_dev, left: &left)
    }

    private static func remove(_ name: String, in parent: Int32, at path: String, _ info: stat, itself: Bool, volume: dev_t,
                               left: inout Leftovers) -> Bool {
        guard info.st_mode & S_IFMT == S_IFDIR else {
            if unlinkat(parent, name, 0) == 0 { return true }
            // Probably a lock flag or ACL; clear them and retry. Sockets, pipes and devices have
            // no fd, so clear both by name.
            let kind = info.st_mode & S_IFMT
            if let fd = descriptor(of: name, in: parent, matching: info, forcing: true) {
                unlock(fd, info)
                close(fd)
            } else if kind != S_IFREG, kind != S_IFLNK {
                if info.st_flags & locks != 0 { setFlags(info.st_flags & ~locks, of: name, in: parent) }
                removeACL(of: name, in: parent)
            }
            if unlinkat(parent, name, 0) == 0 { return true }
            left.add(path)
            return false
        }
        guard info.st_dev == volume, let fd = descriptor(of: name, in: parent, matching: info, forcing: true) else {
            left.add(path)
            return false
        }
        unlock(fd, info)
        if info.st_mode & 0o700 != 0o700 { fchmod(fd, (info.st_mode & 0o7777) | 0o700) }
        var emptied = true
        for child in names(in: fd) {
            var below = stat()
            guard fstatat(fd, child, &below, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if !remove(child, in: fd, at: path + "/" + child, below, itself: true, volume: volume, left: &left) { emptied = false }
        }
        close(fd)
        // Don't report a non-empty folder; its leftover contents are already reported.
        guard emptied else { return false }
        if !itself || unlinkat(parent, name, AT_REMOVEDIR) == 0 { return true }
        left.add(path)
        return false
    }

    /// Clears lock flags and the ACL. Flags first: a locked item's ACL can't be changed.
    private static func unlock(_ fd: Int32, _ info: stat) {
        if info.st_flags & locks != 0 { fchflags(fd, info.st_flags & ~locks) }
        if let none = acl_init(0) {
            acl_set_fd_np(fd, none, ACL_TYPE_EXTENDED)
            acl_free(UnsafeMutableRawPointer(none))
        }
    }
}

/// Items that couldn't be removed: the total count and the first 10 paths.
public struct Leftovers: Sendable, Equatable {
    public private(set) var count = 0
    public private(set) var paths: [String] = []
    public var isEmpty: Bool { count == 0 }

    public init() {}

    mutating func add(_ path: String) {
        count += 1
        if paths.count < 10 { paths.append(path) }
    }
}
