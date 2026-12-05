import Foundation

/// Decides when to notify the user that backups aren't happening: after 3 consecutive failures,
/// after 3 days without a success, and at once when macOS took a run's snapshot away because the
/// disk is nearly full, which only the user can do something about. Each fires once until the
/// next success. Skipped runs
/// don't count as failures, so a Mac away from the server over a weekend stays quiet. Failed
/// runs retry early with growing backoff (`State.nextRun`), so 3 failures in a row span most of
/// an hour unless the backup interval is shorter.
public struct Notices: Codable, Equatable {
    public struct Notice: Equatable, Sendable {
        public let title: String
        public let body: String
    }

    /// End of the last success when each notice was posted; a newer success re-arms it.
    var failingReportedAfter: Date?
    var staleReportedAfter: Date?
    var snapshotRemovedReportedAfter: Date?

    public init() {}

    /// The notice to post now, if any. Returns nil when called again with the same state.
    public mutating func check(_ state: State, now: Date = Date()) -> Notice? {
        let lastSuccess = state.lastSuccess?.end ?? .distantPast
        if state.consecutiveFailures >= 3, failingReportedAfter != lastSuccess {
            failingReportedAfter = lastSuccess
            let reason = state.last?.reason.map { " " + $0 } ?? ""
            return Notice(title: "Backups are failing", body: "The last \(state.consecutiveFailures) backups failed.\(reason)")
        }
        if let last = state.last, last.outcome == .failed, last.snapshotRemoved == true, snapshotRemovedReportedAfter != lastSuccess {
            snapshotRemovedReportedAfter = lastSuccess
            return Notice(title: "The backup was interrupted", body: last.reason ?? "macOS removed the snapshot of the disk the backup was reading from.")
        }
        // No success yet: count from the first recorded run.
        guard let since = state.lastSuccess?.end ?? state.history.first?.start,
              now.timeIntervalSince(since) > 3 * 86400, staleReportedAfter != lastSuccess else { return nil }
        staleReportedAfter = lastSuccess
        let when = state.lastSuccess.map { "The last backup was on \($0.end.formatted(date: .abbreviated, time: .shortened))." }
            ?? "No backup has succeeded yet."
        return Notice(title: "No backup for three days", body: when)
    }
}
