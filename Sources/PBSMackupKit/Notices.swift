import Foundation

/// Decides when to notify the user that backups aren't happening: after 3 consecutive failures,
/// and after 3 days without a success. Each fires once until the next success. Skipped runs
/// don't count as failures, so a Mac away from the server over a weekend stays quiet. Failed
/// runs retry early with growing backoff (`State.nextRun`), so 3 failures in a row span most of
/// an hour unless the backup interval is shorter.
public struct Notices: Codable, Equatable {
    public struct Notice: Equatable {
        public let title: String
        public let body: String
    }

    /// End of the last success when each notice was posted; a newer success re-arms it.
    var failingReportedAfter: Date?
    var staleReportedAfter: Date?

    public init() {}

    /// The notice to post now, if any. Returns nil when called again with the same state.
    public mutating func check(_ state: State, now: Date = Date()) -> Notice? {
        let lastSuccess = state.lastSuccess?.end ?? .distantPast
        if state.consecutiveFailures >= 3, failingReportedAfter != lastSuccess {
            failingReportedAfter = lastSuccess
            let reason = state.last?.reason.map { " " + $0 } ?? ""
            return Notice(title: "Backups are failing", body: "The last \(state.consecutiveFailures) backups failed.\(reason)")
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
