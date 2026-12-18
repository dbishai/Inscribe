import Foundation

public enum Formatting {
    /// Decimal units, as Finder shows drive and file sizes.
    public static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "—" }
        return "\(bytes(UInt64(bytesPerSecond)))/s"
    }

    /// "About 3 minutes remaining", rounded the way the Finder copy window does.
    public static func remaining(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "Estimating time remaining…" }
        if seconds < 5 { return "Almost done" }
        if seconds < 60 { return "Less than a minute remaining" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return minutes == 1 ? "About a minute remaining" : "About \(minutes) minutes remaining" }
        let hours = Double(seconds) / 3600
        let rounded = (hours * 2).rounded() / 2
        let text = rounded.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(rounded)) : String(rounded)
        return rounded == 1 ? "About an hour remaining" : "About \(text) hours remaining"
    }
}

/// Estimates throughput over a sliding window so the time remaining doesn't jump around.
public struct ThroughputEstimator: Sendable {
    public var window: TimeInterval
    private var samples: [(time: TimeInterval, bytes: UInt64)] = []

    public init(window: TimeInterval = 5) { self.window = window }

    public mutating func reset() { samples.removeAll() }

    public mutating func record(bytes: UInt64, at time: TimeInterval) {
        if let last = samples.last, bytes < last.bytes || time < last.time {
            samples.removeAll()  // A new phase started.
        }
        samples.append((time, bytes))
        while let first = samples.first, time - first.time > window, samples.count > 2 {
            samples.removeFirst()
        }
    }

    /// Bytes per second, or nil until there's at least half a second of data.
    public var bytesPerSecond: Double? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let elapsed = last.time - first.time
        guard elapsed >= 0.5, last.bytes > first.bytes else { return nil }
        return Double(last.bytes - first.bytes) / elapsed
    }

    public func secondsRemaining(total: UInt64) -> Double? {
        guard let rate = bytesPerSecond, rate > 0, let last = samples.last else { return nil }
        guard total > last.bytes else { return 0 }
        return Double(total - last.bytes) / rate
    }
}
