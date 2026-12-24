import Darwin
import Foundation

// `state.json`: how the run tool reports past and current runs to the app. Only the run tool
// writes it (atomically); the app only reads it. Runs also use it to schedule the next run and
// to decide which folders can be carried over unread, and it contains file names. So it lives
// in `Paths.guardedSupport`, mode 0600, out of reach of other developers' apps.

public enum Trigger: String, Codable, Sendable { case scheduled, manual }

public enum Outcome: String, Codable { case success, skipped, cancelled, failed }

/// The step a run failed at.
public enum Step: String, Codable { case setup, snapshot, backup, verify }

public enum Phase: String, Codable {
    case preparing, backingUp = "backing up", checking, cleaningUp = "cleaning up"
}

public struct RunRecord: Codable, Equatable {
    public var start: Date
    public var end: Date
    public var trigger: Trigger
    public var outcome: Outcome
    /// Human-readable reason for skip/failure, shown in the menu.
    public var reason: String?
    public var step: Step?
    /// The PBS snapshot, e.g. `host/my-mac/2026-11-12T08:00:00Z`.
    public var snapshot: String?
    /// False if the APFS snapshot couldn't be mounted and live folders were read instead.
    public var frozen: Bool
    public var result: BackupResult
    /// Files restored from the new snapshot and compared after upload.
    public var checkedFiles: Int?
    /// Files that differed, with what differed, and files the backup lost.
    public var mismatches: [String]?
    /// Files the check could not restore for another reason, with the error. They were not
    /// compared, so they don't count against the backup's contents.
    public var unrestored: [String]?
    /// Whether the change log was used, or why everything was read.
    public var changes: String?
    public var log: String?
    /// macOS removed the local snapshot the run was reading from (`LocalSnapshot.wasRemoved`).
    public var snapshotRemoved: Bool?

    public var duration: TimeInterval { end.timeIntervalSince(start) }
}

/// What the client reported about one backup. Sizes are strings as the client prints them.
public struct BackupResult: Codable, Equatable {
    public var totalFiles: Int?
    public var unchangedFiles: Int?
    public var changedFiles: Int?
    public var archives: [Archive] = []
    public var clientDuration: String?
    public var error: String?
    /// From the client's result record.
    public var entries: Int?
    public var bytesProcessed: Int64?
    public var bytesReused: Int64?
    public var bytesUploaded: Int64?
    /// iCloud placeholders (contents not on disk); at most 1000 listed.
    public var skippedPlaceholders: [String]?
    public var skippedPlaceholderCount: Int?
    /// Entries skipped because they're excluded from Time Machine.
    public var timeMachineExcluded: Int?
    public var warnings: [String]?
    /// Folders carried over unread from the previous backup, and folders read.
    public var carriedFolders: Int?
    public var readFolders: Int?
    /// "used", or "ignored: <reason>" if the client read everything despite a change list.
    public var changeList: String?

    public struct Archive: Codable, Equatable {
        public var name: String
        public var total: String
        public var uploaded: String
        public var reused: String?
    }
    public init() {}
}

public struct Progress: Codable, Equatable {
    public var step: Phase
    /// Formatted for the menu.
    public var processed: String?
    public var uploaded: String?
    public var elapsed: String?
    public var entries: Int?
    public var bytesProcessed: Int64?
    public var bytesUploaded: Int64?
    /// Recent upload speed, as text ("0.85 Gbit/s") and in bit/s; nil while almost idle.
    public var speed: String?
    public var bitsPerSecond: Double?
    /// Contents of new and changed files that are read and at the server so far.
    public var bytesDone: Int64?
    /// Estimated size of all new and changed files (`ChangedSize`); nil until it is counted.
    public var bytesToRead: Int64?
    /// Current entry, relative to its backup folder.
    public var path: String?
    public var updated: Date

    /// How far the run is through the new and changed files, 0 to 1. Nil while their size is not
    /// known, and once more is done than estimated: a full bar would say the run is done.
    public var fraction: Double? {
        guard let bytesDone, let bytesToRead, bytesToRead > 0, bytesDone <= bytesToRead else { return nil }
        return Double(bytesDone) / Double(bytesToRead)
    }

    /// The amounts for the menu; nil before the client's first report.
    public var amounts: String? {
        guard let processed, let uploaded else { return nil }
        let time = elapsed.map { " in \($0)" } ?? ""
        guard fraction != nil, let bytesDone, let bytesToRead else { return "\(processed) processed, \(uploaded) uploaded\(time)" }
        return "\(Progress.text(bytesDone)) of about \(Progress.text(bytesToRead)) done, \(uploaded) uploaded\(time)"
    }

    static func text(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

public struct Running: Codable, Equatable {
    public var pid: Int32
    /// So a later run can kill an orphaned client if the run tool died.
    public var clientPID: Int32?
    public var start: Date
    public var trigger: Trigger
    public var progress: Progress

    /// Whether the run tool that wrote this is still running. After a crash or reboot the record
    /// can linger for up to five minutes, and the pid may have been reused.
    public var isLive: Bool { Running.isProcess(pid, program: "pbs-mackup-run", startedBy: start) }

    /// True if `pid` runs `program` and started no later than `date`; a later start means the
    /// pid was reused.
    static func isProcess(_ pid: Int32, program: String, startedBy date: Date) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        var buffer = [CChar](repeating: 0, count: 4096)   // PROC_PIDPATHINFO_MAXSIZE
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            guard buffer.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }).hasSuffix("/" + program) else { return false }
        } else {
            // No path: the program's file was deleted while it runs, as when an update replaced
            // the app under a run. The kernel still has the name it was started under (cut to
            // the length of its field).
            func text<Field>(_ field: Field) -> String {
                withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            }
            let name = text(info.pbi_name), short = text(info.pbi_comm)
            // pbi_comm holds 16 bytes (MAXCOMLEN), so a longer name arrives cut off.
            guard name == program || name.isEmpty && program.hasPrefix(short) && (short == program || short.utf8.count == 16) else { return false }
        }
        // Whole seconds, matching the precision of `start` in the state file.
        return Double(info.pbi_start_tvsec) <= date.timeIntervalSince1970
    }
}

/// Lets the next run read only what changed: the change log position before the last
/// successful run's snapshot, and the backup it made.
public struct ChangeBase: Codable, Equatable {
    public var position: ChangeLog.Position
    public var snapshot: String
    /// Digest of the settings that shaped that backup (folders, exclusions, client). If it
    /// changes, the next run reads everything.
    public var settings: String
}

public struct State: Codable, Equatable {
    public var version = 1
    public var running: Running?
    /// Date of the APFS snapshot the current run created. Saved before mounting so the next run
    /// can delete it after a crash.
    public var localSnapshot: String?
    public var last: RunRecord?
    public var lastSuccess: RunRecord?
    public var consecutiveFailures = 0
    public var changeBase: ChangeBase?
    /// Start of the last successful full read. Nil in older state files (treated as never).
    public var lastFullRead: Date?
    public var history: [RunRecord] = []

    public init() {}

    public static func load(from url: URL = Paths.state) -> State {
        guard let data = readRegularFile(url), let state = try? JSONDecoder.iso8601.decode(State.self, from: data) else {
            return State()
        }
        return state
    }

    public func save(to url: URL = Paths.state) throws {
        try writePrivately(encoded(), to: url)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder.iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// What is kept of a state file from the support folder, which any process of the user
    /// could have written (see `Paths.takeOver`): nothing beyond what the menu shows.
    /// - Records only if they're in the past; a future start would delay the next backup.
    /// - Not `changeBase`/`lastFullRead`: the next run reads everything.
    /// - Not `running`: its pid could be anyone's.
    /// - `localSnapshot` only if it's a `tmutil`-style date.
    /// - Log paths are remapped to the new logs folder.
    static func takenOver(from old: State, logs: (old: URL, new: URL), now: Date) -> State {
        func fromThePast(_ record: RunRecord?) -> RunRecord? {
            guard var record, record.start <= now, record.end <= now else { return nil }
            record.log = record.log.flatMap { log in
                let file = URL(fileURLWithPath: log)
                guard file.deletingLastPathComponent().standardizedFileURL.path == logs.old.standardizedFileURL.path,
                      Paths.isLogName(file.lastPathComponent) else { return nil }
                return logs.new.appendingPathComponent(file.lastPathComponent).path
            }
            return record
        }
        var state = State()
        state.last = fromThePast(old.last)
        state.lastSuccess = fromThePast(old.lastSuccess)
        state.consecutiveFailures = max(0, old.consecutiveFailures)
        state.history = Array(old.history.compactMap(fromThePast).suffix(100))
        state.localSnapshot = old.localSnapshot.flatMap { LocalSnapshot.isDate($0) ? $0 : nil }
        return state
    }

    /// When the run began whose backup the client compares `archive` with. Nil if that backup
    /// doesn't have it. A backup that failed its check counts: it is on the server.
    func previousBackup(of archive: String) -> Date? {
        guard let previous = [last, lastSuccess].compactMap({ $0 }).first(where: { $0.snapshot != nil }) else { return nil }
        // An archive is split in two on the server: `x.pxar` is `x.mpxar` and `x.ppxar`.
        let contents = archive.dropLast("pxar".count) + "ppxar"
        return previous.result.archives.contains { $0.name == contents } ? previous.start : nil
    }

    public mutating func finish(_ record: RunRecord) {
        running = nil
        last = record
        switch record.outcome {
        case .success: lastSuccess = record; consecutiveFailures = 0
        case .failed: consecutiveFailures += 1
        case .skipped, .cancelled: break
        }
        history = Array((history + [record]).suffix(100))
    }

    /// When the next scheduled run is due (used by the run tool and the app's "Next backup").
    /// - Normally one interval after the last successful run started.
    /// - Skipped: no change, so launchd retries in five minutes.
    /// - Failed: retry 15 min after it ended, doubling per consecutive failure, capped at the
    ///   interval.
    /// - Cancelled: wait a full interval so it doesn't restart right after the user stopped it.
    public func nextRun(intervalMinutes: Int) -> Date {
        let interval = Double(intervalMinutes * 60)
        var next = lastSuccess?.start.addingTimeInterval(interval) ?? .distantPast
        guard let last else { return next }
        switch last.outcome {
        case .failed:
            let wait = min(interval, 900 * pow(2, Double(min(max(consecutiveFailures, 1), 16) - 1)))
            next = max(next, last.end.addingTimeInterval(wait))
        case .cancelled:
            next = max(next, last.start.addingTimeInterval(interval))
        case .success, .skipped:
            break
        }
        return next
    }
}
