import Foundation
import Testing

@testable import InscribeCore

@Suite("Formatting")
struct FormattingTests {
    @Test("Bytes use decimal units like the Finder")
    func bytes() {
        #expect(Formatting.bytes(0) == ByteCountFormatter.string(fromByteCount: 0, countStyle: .file))
        #expect(Formatting.bytes(64_000_000_000).contains("64"))
        #expect(Formatting.bytes(.max).isEmpty == false)
    }

    @Test("Rates", arguments: [(0, "—"), (-1, "—"), (.infinity, "—"), (.nan, "—")] as [(Double, String)])
    func badRates(_ rate: Double, _ expected: String) {
        #expect(Formatting.rate(rate) == expected)
    }

    @Test("Rate has a per-second suffix")
    func rate() {
        #expect(Formatting.rate(25_000_000).hasSuffix("/s"))
    }

    @Test(
        "Time remaining",
        arguments: [
            (-1, "Estimating time remaining…"), (.nan, "Estimating time remaining…"),
            (.infinity, "Estimating time remaining…"), (0, "Almost done"), (4.9, "Almost done"),
            (5, "Less than a minute remaining"), (59, "Less than a minute remaining"),
            (60, "About a minute remaining"), (89, "About a minute remaining"),
            (90, "About 2 minutes remaining"), (600, "About 10 minutes remaining"),
            (3540, "About 59 minutes remaining"), (3600, "About an hour remaining"),
            (5400, "About 1.5 hours remaining"), (7200, "About 2 hours remaining"),
        ] as [(Double, String)])
    func remaining(_ seconds: Double, _ expected: String) {
        #expect(Formatting.remaining(seconds) == expected)
    }
}

@Suite("Throughput estimator")
struct ThroughputEstimatorTests {
    @Test("Needs half a second of data before estimating")
    func warmup() {
        var e = ThroughputEstimator()
        #expect(e.bytesPerSecond == nil)
        e.record(bytes: 0, at: 0)
        e.record(bytes: 1000, at: 0.2)
        #expect(e.bytesPerSecond == nil)
        #expect(e.secondsRemaining(total: 10_000) == nil)
        e.record(bytes: 5000, at: 1)
        #expect(e.bytesPerSecond == 5000)
        #expect(e.secondsRemaining(total: 10_000) == 1)
    }

    @Test("Uses a sliding window")
    func window() {
        var e = ThroughputEstimator(window: 5)
        e.record(bytes: 0, at: 0)
        e.record(bytes: 1_000_000, at: 1)  // fast start
        for t in 2...20 { e.record(bytes: 1_000_000 + UInt64(t - 1) * 100_000, at: Double(t)) }
        let rate = e.bytesPerSecond ?? 0
        #expect(abs(rate - 100_000) < 1)
    }

    @Test("Going backwards starts over")
    func reset() {
        var e = ThroughputEstimator()
        e.record(bytes: 0, at: 0)
        e.record(bytes: 1000, at: 1)
        e.record(bytes: 0, at: 2)
        #expect(e.bytesPerSecond == nil)
        e.reset()
        #expect(e.bytesPerSecond == nil)
    }

    @Test("Stalls don't produce estimates")
    func stalled() {
        var e = ThroughputEstimator()
        e.record(bytes: 500, at: 0)
        e.record(bytes: 500, at: 3)
        #expect(e.bytesPerSecond == nil)
    }

    @Test("Finished means zero remaining")
    func finished() {
        var e = ThroughputEstimator()
        e.record(bytes: 0, at: 0)
        e.record(bytes: 100, at: 1)
        #expect(e.secondsRemaining(total: 100) == 0)
        #expect(e.secondsRemaining(total: 50) == 0)
    }
}
