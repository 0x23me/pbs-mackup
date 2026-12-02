import CoreServices
import Foundation

/// Incremental backups via FSEvents. A run saves the event position before taking its
/// snapshot; the next run asks for changes since then and reads only those folders.
///
/// Any sign of a gap in the log returns `unusable`, and the run reads everything.
public enum ChangeLog {
    public struct Position: Codable, Equatable, Sendable {
        public var event: UInt64
        /// FSEvents UUID of the volume; changes when macOS resets the volume's log.
        public var log: String
    }

    /// Current position of the log for the volume containing `path`.
    public static func position(of path: String) -> Position? {
        var info = stat()
        guard stat(path, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev),
              let text = CFUUIDCreateString(nil, uuid) else { return nil }
        return Position(event: FSEventsGetCurrentEventId(), log: text as String)
    }

    public struct Changes: Equatable, Sendable {
        /// Folders whose direct entries changed; re-read non-recursively.
        public var folders: Set<String> = []
        /// Folders re-read recursively: created, renamed or replaced folders, and those FSEvents
        /// flags with MustScanSubDirs.
        public var subtrees: Set<String> = []

        /// Format for the client's `--changed-dirs`: `d` or `r` plus a path, NUL-terminated.
        /// `prefix` (the snapshot's mount point) is prepended to every path.
        public func records(prefix: String = "") -> Data {
            var data = Data()
            for (kind, paths) in [("r", subtrees), ("d", folders.subtracting(subtrees))] {
                for path in paths.sorted() {
                    data.append(contentsOf: Array((kind + prefix + path).utf8) + [0])
                }
            }
            return data
        }
    }

    public enum Answer: Equatable, Sendable {
        case changes(Changes)
        case unusable(String)
    }

    /// What changed at or below `roots` since `since`. `marker` is a private folder on the same
    /// volume: we create a file there, and since events arrive in order, the answer is complete
    /// once that file's event shows up.
    ///
    /// FSEvents only logs a content change when the writer closes the file or exits, and never
    /// logs writes through mmap. So the folders of files currently open for writing (`writing`)
    /// are added too. Called after the snapshot, so any file written before it is either still
    /// open or already logged before the marker.
    public static func changes(below roots: [String], since: Position, marker: URL, timeout: TimeInterval = 120,
                               writing: () -> Set<String> = filesOpenForWriting) -> Answer {
        guard let first = roots.first, let now = position(of: first) else { return .unusable("this volume keeps no change log") }
        guard now.log == since.log else { return .unusable("macOS started its change log over") }
        guard since.event <= now.event else { return .unusable("the remembered position is ahead of the change log") }
        do { try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true) } catch {
            return .unusable("no marker folder: \(error.localizedDescription)")
        }
        if let problem = markerProblem(marker, roots: roots) { return .unusable(problem) }
        guard let markerPath = realPath(marker.path) else { return .unusable("no marker folder") }

        let collector = Collector(roots: roots, marker: markerPath)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(collector).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            let collector = Unmanaged<Collector>.fromOpaque(info!).takeUnretainedValue()
            guard let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] else { return }
            for index in 0..<count { collector.take(paths[index], Int(flags[index])) }
        }
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
        guard let stream = FSEventStreamCreate(nil, callback, &context, (roots + [markerPath]) as CFArray, since.event, 0,
                                               FSEventStreamCreateFlags(flags)) else {
            return .unusable("the change log cannot be read")
        }
        let queue = DispatchQueue(label: "pbs-mackup.changes")
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
            return .unusable("the change log cannot be read")
        }
        defer {
            FSEventStreamStop(stream); FSEventStreamInvalidate(stream)
            // The stream holds the collector unretained and Swift may free it after its last
            // use. Keep it alive until the stream has stopped and in-flight callbacks are done.
            queue.sync {}
            withExtendedLifetime(collector) {}
            FSEventStreamRelease(stream)
        }

        let deadline = Date().addingTimeInterval(timeout)
        func wait(until done: () -> Bool) -> Bool {
            while !queue.sync(execute: done) {
                if Date() > deadline { return false }
                usleep(20_000)
            }
            return true
        }
        guard wait(until: { collector.historyDone || collector.failure != nil }) else { return .unusable("the change log did not answer in time") }
        let open = writing()
        queue.sync { for path in open { collector.takeOpen(path) } }
        // Recent events may still be pending. Create a marker file; once its event arrives,
        // everything before it has been delivered.
        let file = marker.appendingPathComponent(UUID().uuidString)
        queue.sync { collector.waitingFor = markerPath + "/" + file.lastPathComponent }
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { return .unusable("no marker file") }
        defer { try? FileManager.default.removeItem(at: file) }
        FSEventStreamFlushAsync(stream)
        guard wait(until: { collector.markerSeen || collector.failure != nil }) else { return .unusable("the change log did not answer in time") }
        return queue.sync { collector.failure.map { .unusable($0) } ?? .changes(collector.changes) }
    }

    /// Why `marker` can't be used, or nil. All events at or below it are dropped, so it must not
    /// be a symlink (could point into a backed-up folder), a backed-up folder, or an ancestor of
    /// one.
    static func markerProblem(_ marker: URL, roots: [String]) -> String? {
        var info = stat()
        guard lstat(marker.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            return "the marker folder \(marker.path) is a link or no folder"
        }
        guard let path = realPath(marker.path) else { return "no marker folder" }
        for root in roots {
            for name in Set([root, realPath(root) ?? root]) where path == "/" || name == path || name.hasPrefix(path + "/") {
                return "the marker folder \(path) holds the backed-up folder \(root)"
            }
        }
        return nil
    }

    private final class Collector {
        let roots: [String]
        let marker: String
        var changes = Changes()
        var historyDone = false
        var waitingFor: String?
        var markerSeen = false
        var failure: String?

        init(roots: [String], marker: String) {
            self.roots = roots
            self.marker = marker
        }

        func take(_ reported: String, _ flags: Int) {
            if flags & kFSEventStreamEventFlagHistoryDone != 0 { historyDone = true; return }
            let path = reported.count > 1 && reported.hasSuffix("/") ? String(reported.dropLast()) : reported
            if path == marker || path.hasPrefix(marker + "/") {
                if path == waitingFor { markerSeen = true }
                return
            }
            if flags & (kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped) != 0 {
                failure = "the change log lost events"; return
            }
            if flags & kFSEventStreamEventFlagEventIdsWrapped != 0 { failure = "the change log started its numbering over"; return }
            if flags & kFSEventStreamEventFlagRootChanged != 0 { failure = "a backed-up folder was moved"; return }
            if flags & (kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0 { return }
            let inside = roots.contains { path == $0 || path.hasPrefix($0 + "/") }
            if flags & kFSEventStreamEventFlagMustScanSubDirs != 0 {
                // At or above a root this means rescan everything.
                guard inside else { failure = "the change log has a gap"; return }
                if roots.contains(path) { failure = "the change log has a gap"; return }
                changes.subtrees.insert(path)
                return
            }
            guard inside else { return }
            let parent = roots.contains(path) ? path : (path as NSString).deletingLastPathComponent
            let isFolder = flags & kFSEventStreamEventFlagItemIsDir != 0
            let isOther = flags & (kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsSymlink
                                   | kFSEventStreamEventFlagItemIsHardlink | kFSEventStreamEventFlagItemIsLastHardlink) != 0
            changes.folders.insert(parent)
            if isFolder {
                // A created, moved-in or replacing folder may contain anything; no events were
                // reported for its contents.
                let appeared = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved
                if flags & appeared != 0 { changes.subtrees.insert(path) }
            } else if !isOther {
                // Unknown type: treat it as a folder whose entries changed.
                changes.folders.insert(path)
            }
        }

        /// Marks the folder of a file open for writing as changed.
        func takeOpen(_ reported: String) {
            // Map firmlinked paths on the Data volume back to their usual form.
            let data = "/System/Volumes/Data"
            let path = reported.hasPrefix(data + "/") ? String(reported.dropFirst(data.count)) : reported
            guard !roots.contains(path), roots.contains(where: { path.hasPrefix($0 + "/") }) else { return }
            changes.folders.insert((path as NSString).deletingLastPathComponent)
        }
    }

    /// Paths of files that the user's processes have open for writing or mapped writable.
    /// Processes of other users and the system can't be inspected; their writes show up in the
    /// log once they close the file.
    public static func filesOpenForWriting() -> Set<String> {
        var found = Set<String>()
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return found }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let listed = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        for pid in pids.prefix(Int(max(listed, 0))) where pid > 0 {
            // fds open for writing.
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 16)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.stride))
            guard got > 0 else { continue }
            for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
                var info = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
                      info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
                let path = cString(info.pvip.vip_path)
                if !path.isEmpty { found.insert(path) }
            }
            // Writable mappings, which outlive their fd. Private (copy-on-write) mappings are
            // included: telling them apart isn't worth the risk, and an extra folder read is cheap.
            var address: UInt64 = 0
            while true {
                var region = proc_regionwithpathinfo()
                let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
                guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size) == size else { break }
                let range = region.prp_prinfo
                if range.pri_max_protection & UInt32(VM_PROT_WRITE) != 0 {
                    let path = cString(region.prp_vip.vip_path)
                    if !path.isEmpty { found.insert(path) }
                }
                guard range.pri_size > 0 else { break }
                address = range.pri_address + range.pri_size
            }
        }
        return found
    }

    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
