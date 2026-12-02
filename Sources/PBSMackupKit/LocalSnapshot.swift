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

    /// No-op unless `date` passes `isDate`.
    public static func delete(_ date: String) {
        guard isDate(date) else { return }
        tool("/usr/bin/tmutil", ["deletelocalsnapshots", date])
    }
}
