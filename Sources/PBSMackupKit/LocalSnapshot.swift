import Foundation

/// Local APFS snapshot of the Data volume that a run reads from: created with `tmutil`, mounted
/// read-only, deleted by date. Only deletes snapshots created here, never Time Machine's.
public enum LocalSnapshot {
    public struct Failure: Error, CustomStringConvertible {
        public let step: String
        public let message: String
        public var description: String { "\(step): \(message)" }
    }

    /// Whether `text` is exactly a `tmutil` snapshot date, e.g. `2026-11-12-080005`. Only such
    /// values reach `tmutil` and `mount_apfs`: `tmutil deletelocalsnapshots /` deletes every
    /// local snapshot including Time Machine's, and the date may come from a tampered state file.
    static func isDate(_ text: String) -> Bool {
        text.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}/#) != nil
    }

    /// Returns the snapshot's date, used to mount and delete it.
    public static func create() throws -> String {
        let result = tool("/usr/bin/tmutil", ["localsnapshot"])
        guard result.status == 0, let range = result.output.range(of: "date: ") else {
            throw Failure(step: "snapshot", message: result.output)
        }
        let date = String(result.output[range.upperBound...].prefix(while: { $0.isNumber || $0 == "-" }))
        // A date we can't validate is one `delete` would refuse, leaking the snapshot.
        guard isDate(date) else { throw Failure(step: "snapshot", message: "tmutil named no date: \(result.output)") }
        return date
    }

    /// Needs Full Disk Access; without it `mount_apfs` fails with "Operation not permitted".
    public static func mount(_ date: String, at mountPoint: URL) throws {
        guard isDate(date) else { throw Failure(step: "mount", message: "\(date) is not a snapshot's date") }
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let result = tool("/sbin/mount_apfs", ["-o", "ro,nobrowse", "-s", "com.apple.TimeMachine.\(date).local",
                                              "/System/Volumes/Data", mountPoint.path])
        guard result.status == 0 else { throw Failure(step: "mount", message: result.output) }
    }

    public static func isMounted(_ mountPoint: URL) -> Bool {
        var info = statfs()
        guard statfs(mountPoint.path, &info) == 0 else { return false }
        let on = withUnsafePointer(to: &info.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return on == realPath(mountPoint.path)
    }

    public static func unmount(_ mountPoint: URL) {
        guard isMounted(mountPoint) else { return }
        if tool("/sbin/umount", [mountPoint.path]).status != 0 {
            tool("/usr/sbin/diskutil", ["unmount", "force", mountPoint.path])
        }
    }

    // MARK: - A snapshot macOS took away

    /// The dates of the local snapshots in what `tmutil listlocalsnapshotdates` printed.
    static func dates(in output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter(isDate)
    }

    /// Whether the snapshot a run reads from is gone. Local snapshots are purgeable: when the
    /// disk is nearly full macOS deletes them (`deleted`, through Time Machine), a mounted one
    /// too, which it unmounts first. What reads from it then fails on whatever file comes next,
    /// with an error that says nothing of this (EPERM, EBADF, ENOENT). If `tmutil` cannot say
    /// which snapshots there are, a mount that is gone counts.
    public static func wasRemoved(_ date: String, mountedAt mountPoint: URL) -> Bool {
        let listed = tool("/usr/bin/tmutil", ["listlocalsnapshotdates", "/"])
        guard listed.status == 0 else { return !isMounted(mountPoint) }
        return !dates(in: listed.output).contains(date)
    }

    /// Bytes free on the Data volume, not counting what macOS could purge.
    public static func freeSpace() -> Int64? {
        let values = try? URL(fileURLWithPath: "/System/Volumes/Data").resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    static func gigabytes(_ bytes: Int64) -> String {
        String(format: "%.1f GB", locale: Locale(identifier: "en_US_POSIX"), Double(bytes) / 1_000_000_000)
    }

    /// What a run was doing with the snapshot when macOS removed it.
    public enum Use { case backup, check }

    /// The reason a run gives when macOS removed its snapshot, for the menu and the notice.
    public static func removedReason(during use: Use, freeAtStart: Int64?) -> String {
        let free = freeAtStart.map { " (\(gigabytes($0)) were free at the start)" } ?? ""
        let why = "which it does when the disk is nearly full\(free)."
        let advice = "Make room on this Mac; the next backup tries again."
        switch use {
        case .backup:
            return "macOS removed the snapshot of the disk this backup was reading from, \(why) \(advice)"
        case .check:
            return "macOS removed the snapshot of the disk before the backup could be checked against it, \(why) "
                + "The backup is on the server, unchecked. \(advice)"
        }
    }

    /// No-op unless `date` passes `isDate`.
    public static func delete(_ date: String) {
        guard isDate(date) else { return }
        tool("/usr/bin/tmutil", ["deletelocalsnapshots", date])
    }
}
