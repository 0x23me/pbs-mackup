import Darwin
import Foundation

/// Adds up the files a backup will read from disk: those new or changed since the previous
/// backup. That is 100% of the progress bar; the client reports how much of it it has read.
///
/// An estimate. The client compares a file's stored metadata, this goes by the change time, which
/// also moves for things a backup doesn't store. Exclusions are matched as in `LeaveOut`, and
/// `.pxarexclude` files aren't read.
final class ChangedSize: @unchecked Sendable {
    /// One backed-up folder.
    struct Source {
        /// Where the run reads it, below the snapshot's mount point if there is one.
        var folder: String
        /// Files changed at or after this count; nil counts all (the folder is new to the backup).
        var since: Date?
    }

    private let lock = NSLock()
    private var cancelled = false
    private var total: Int64?
    private let done = DispatchGroup()

    /// Nil until everything is counted.
    var bytes: Int64? { lock.withLock { total } }

    /// Starts counting in the background. `changes` names what to look at, with paths as the
    /// change log has them and `prefix` in front on disk; nil looks at everything.
    init(_ sources: [Source], changes: ChangeLog.Changes?, prefix: String, excludes: [String]) {
        DispatchQueue.global(qos: .utility).async(group: done) { [self] in
            var links = Set<UInt64>()
            var sum: Int64 = 0
            for source in sources {
                sum += count(source, changes: changes, prefix: prefix, rules: Config.defaultExcludes + excludes, links: &links)
            }
            lock.withLock { if !cancelled { total = sum } }
        }
    }

    /// Stops counting and returns once no folder is open any more, so the snapshot can be unmounted.
    func stop() {
        lock.withLock { cancelled = true }
        done.wait()
    }

    /// For tests.
    func wait() -> Int64? { done.wait(); return bytes }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func count(_ source: Source, changes: ChangeLog.Changes?, prefix: String, rules: [String], links: inout Set<UInt64>) -> Int64 {
        guard let changes else { return walk(source.folder, in: source, deep: true, rules: rules, links: &links) }
        func isInside(_ path: String) -> Bool { path == source.folder || path.hasPrefix(source.folder + "/") }
        func hasParent(_ path: String, in folders: Set<String>) -> Bool {
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > 1 {
                if folders.contains(parent) { return true }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return false
        }
        var sum: Int64 = 0
        // A folder below one that is read with everything in it is counted there.
        for (paths, deep) in [(changes.subtrees, true), (changes.folders.subtracting(changes.subtrees), false)] {
            for path in paths where isInside(prefix + path) && !hasParent(path, in: changes.subtrees) {
                if isCancelled { return sum }
                if isLeftOut(prefix + path, in: source, rules: rules) { continue }
                sum += walk(prefix + path, in: source, deep: deep, rules: rules, links: &links)
            }
        }
        return sum
    }

    /// Whether the backup leaves out `path` or a folder above it, up to the backed-up folder.
    private func isLeftOut(_ path: String, in source: Source, rules: [String]) -> Bool {
        var item = source.folder, relative = ""
        for name in path.dropFirst(source.folder.count).split(separator: "/") {
            item += "/" + name
            relative += (relative.isEmpty ? "" : "/") + name
            var info = stat()
            guard lstat(item, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else { return true }
            if isExcluded(item, relative: relative, rules: rules) { return true }
        }
        return false
    }

    private func isExcluded(_ path: String, relative: String, rules: [String]) -> Bool {
        rules.contains { LeaveOut.matches($0, relative: relative) }
            || getxattr(path, SampleCheck.timeMachineExclusion, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    private func walk(_ top: String, in source: Source, deep: Bool, rules: [String], links: inout Set<UInt64>) -> Int64 {
        guard let name = strdup(top) else { return 0 }
        defer { free(name) }
        var roots: [UnsafeMutablePointer<CChar>?] = [name, nil]
        guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return 0 }
        defer { fts_close(tree) }
        let since = source.since?.timeIntervalSince1970
        var sum: Int64 = 0
        while let entry = fts_read(tree) {
            if isCancelled { return sum }
            let kind = Int32(entry.pointee.fts_info)
            guard kind == FTS_D || kind == FTS_F, entry.pointee.fts_level > 0, let info = entry.pointee.fts_statp?.pointee else { continue }
            if kind == FTS_D {
                // Listing a folder that exists only in iCloud would make macOS download it.
                if !deep || info.st_flags & UInt32(SF_DATALESS) != 0 { fts_set(tree, entry, FTS_SKIP); continue }
            } else {
                let changed = Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1e9
                if info.st_size == 0 || info.st_flags & UInt32(SF_DATALESS) != 0 { continue }
                if let since, changed < since { continue }
            }
            let path = String(cString: entry.pointee.fts_path)
            if isExcluded(path, relative: String(path.dropFirst(source.folder.count + 1)), rules: rules) {
                if kind == FTS_D { fts_set(tree, entry, FTS_SKIP) }
                continue
            }
            // A file with several names is stored once.
            if kind == FTS_F, info.st_nlink == 1 || links.insert(info.st_ino).inserted { sum += info.st_size }
        }
        return sum
    }
}
