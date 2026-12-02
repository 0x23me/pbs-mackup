import Foundation

extension Paths {
    /// Exists while automatic backups are paused. Next to the state file, where other
    /// developers' programs can't create it, and not in the cache, which may get cleared.
    public static var paused: URL { guardedSupport.appendingPathComponent("paused") }
}

/// While paused, scheduled runs do nothing; manual runs still run. A separate file written
/// only by the app, so the run tool stays the state file's only writer.
public enum Pause {
    public static var isOn: Bool { FileManager.default.fileExists(atPath: Paths.paused.path) }

    public static func set(_ on: Bool) throws {
        if on {
            try FileManager.default.createDirectory(at: Paths.paused.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: Paths.paused)
        } else if isOn {
            try FileManager.default.removeItem(at: Paths.paused)
        }
    }
}
