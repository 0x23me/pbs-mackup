import Foundation

/// Upload speed of a running backup, from the client's bytes-sent counter. The counter moves in
/// whole chunks (a few MB), so speed is averaged over a window; between two readings it would
/// jump between zero and a burst.
public struct UploadSpeed {
    private var readings: [(time: Double, bytes: Int64)] = []
    /// Seconds.
    static let window = 10.0

    public init() {}

    /// `time` is seconds since the backup began. Returns bits/s, or nil until there's enough data.
    public mutating func add(bytes: Int64, at time: Double) -> Double? {
        // Counter went backwards: a new upload, start over.
        if let last = readings.last, bytes < last.bytes || time < last.time { readings = [] }
        readings.append((time, bytes))
        // Keep one reading older than the window so the full window is always covered.
        while readings.count > 2, readings[1].time <= time - UploadSpeed.window { readings.removeFirst() }
        guard let first = readings.first, time - first.time >= 2 else { return nil }
        return Double(bytes - first.bytes) * 8 / (time - first.time)
    }

    /// Menu text: Gbit/s from 0.1 Gbit/s up, Mbit/s below. nil under 0.5 Mbit/s, which is what
    /// reading unchanged files looks like.
    public static func text(_ bitsPerSecond: Double) -> String? {
        let megabits = bitsPerSecond / 1_000_000
        if megabits < 0.5 { return nil }
        if megabits < 100 { return String(format: megabits < 10 ? "%.1f Mbit/s" : "%.0f Mbit/s", megabits) }
        return String(format: megabits < 10_000 ? "%.2f Gbit/s" : "%.1f Gbit/s", megabits / 1000)
    }
}
