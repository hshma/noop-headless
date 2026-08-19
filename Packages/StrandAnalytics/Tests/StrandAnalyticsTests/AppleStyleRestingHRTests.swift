import XCTest
@testable import StrandAnalytics

/// Apple-Watch-style resting HR: lowest 30-minute in-bed average.
final class AppleStyleRestingHRTests: XCTestCase {

    private let start = 1_700_000_000   // a fixed night onset (unix seconds)

    /// A 1 Hz night: `base` bpm everywhere except `dips` (offset-seconds → duration-seconds → bpm)
    /// overwritten with their own level. Returns the raw sample array.
    private func night(at onset: Int = 1_700_000_000, startSeconds: Int, endSeconds: Int,
                       base: Double, dips: [(Int, Int, Double)] = []) -> [(ts: Int, bpm: Double)] {
        var samples: [(ts: Int, bpm: Double)] = []
        var dipRanges: [(Int, Int)] = dips.map { (onset + $0.0, onset + $0.0 + $0.1) }
        for ts in onset + startSeconds..<onset + endSeconds {
            let bpm = dipRanges.first { ts >= $0.0 && ts < $0.1 }.map { _ in
                dips.first { ts >= onset + $0.0 && ts < onset + $0.0 + $0.1 }!.2
            } ?? base
            samples.append((ts, bpm))
        }
        return samples
    }

    private func result(_ spans: [AppleStyleRestingHR.Span], _ samples: [(ts: Int, bpm: Double)],
                        spacing: Int = 1) -> Double? {
        AppleStyleRestingHR.nightRestingHR(spans: spans, samples: samples, sampleSpacingSeconds: spacing)
    }

    func testFlatNightReturnsItsLevel() {
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        let samples = night(startSeconds: 0, endSeconds: 8 * 3600, base: 58)
        XCTAssertEqual(result([s], samples), 58.0)
    }

    func testRecoversSingleInjectedLowWindow() {
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        // A 30-minute 48 bpm window inside an otherwise 62 bpm night.
        let samples = night(startSeconds: 0, endSeconds: 8 * 3600, base: 62,
                            dips: [(2 * 3600, 30 * 60, 48)])
        XCTAssertEqual(result([s], samples), 48.0)
    }

    func testRecoversMultipleDistinctInjectedLevels() {
        // Two nights, two different low levels — the method must TRACK the input, not match one
        // lucky value (the #194 trap: a single "matched" figure is not validation).
        let levels: [Double] = [48, 55, 63]
        for level in levels {
            let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
            let samples = night(startSeconds: 0, endSeconds: 8 * 3600, base: 72,
                                dips: [(3 * 3600, 30 * 60, level)])
            XCTAssertEqual(result([s], samples), level, "expected to recover injected \(level) bpm")
        }
    }

    func testSlidingWindowCatchesMisalignedDip() {
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        // Dip starting 10 minutes after a 5-minute grid line (offset 150 s into the 300 s grid):
        // every 5-min tumbling window straddles its edge, so a TUMBLING method misses it — but the
        // Apple-style definition is a WINDOW average, not a floor, and slides with each sample.
        let samples = night(startSeconds: 0, endSeconds: 8 * 3600, base: 64,
                            dips: [(2 * 3600 + 150, 30 * 60, 50)])
        XCTAssertEqual(result([s], samples), 50.0)
    }

    func testLowNearSplitWindowsSkippedWhenCoverageThin() {
        // Only the FIRST 10 minutes of the night carry data; no 30-minute window reaches half
        // coverage, so nothing may be reported — Apple requires "sufficient background readings".
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        let samples = night(startSeconds: 0, endSeconds: 10 * 60, base: 58)
        XCTAssertNil(result([s], samples))
    }

    func testGapInsideWindowBlocksLowMean() {
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        // A 20-minute interior gap isolates a 5-minute 45 bpm stretch: no 30-minute window holds
        // half its wall time in data there, so the sparse low stretch must NOT manufacture a low
        // average — the covered 60 bpm blocks are what answer.
        var samples: [(ts: Int, bpm: Double)] = []
        samples += night(startSeconds: 0, endSeconds: 5 * 3600, base: 60)
        samples += night(startSeconds: 5 * 3600 + 20 * 60, endSeconds: 5 * 3600 + 25 * 60, base: 45)
        samples += night(startSeconds: 5 * 3600 + 45 * 60, endSeconds: 8 * 3600, base: 60)
        XCTAssertEqual(result([s], samples), 60.0)
    }

    func testGapWindowStillPassesJammedFormatWhenCoverageRecovers() {
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        // Same 20-minute gap, but a FULL 30-minute low window sits after it: the gap window fails,
        // the covered low window answers — coverage is per-window, not per-night-global.
        var samples: [(ts: Int, bpm: Double)] = []
        samples += night(startSeconds: 0, endSeconds: 5 * 3600, base: 60)
        samples += night(startSeconds: 5 * 3600 + 20 * 60, endSeconds: 5 * 3600 + 25 * 60, base: 60)
        samples += night(startSeconds: 5 * 3600 + 45 * 60, endSeconds: 5 * 3600 + 45 * 60 + 30 * 60, base: 47)
        samples += night(startSeconds: 5 * 3600 + 105 * 60, endSeconds: 8 * 3600, base: 60)
        XCTAssertEqual(result([s], samples), 47.0)
    }

    func testOutOfBedSamplesIgnored() {
        // A loud daytime 140 bpm stretch right outside the in-bed span must not leak in.
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        var samples = night(startSeconds: 0, endSeconds: 8 * 3600, base: 61)
        samples += night(startSeconds: -3600, endSeconds: -60, base: 140)  // hour before bed
        samples += night(startSeconds: 8 * 3600, endSeconds: 9 * 3600, base: 128)  // hour after wake
        XCTAssertEqual(result([s], samples), 61.0)
    }

    func testMultipleSpansMinIsTaken() {
        // Nap (62) + night (55): the day's resting rate is the lowest sustained window across
        // every in-bed span, so the night answers.
        let nap = AppleStyleRestingHR.Span(start: start - 3 * 3600, end: start - 2 * 3600)
        let nightSpan = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        let napHr = night(at: start - 3 * 3600, startSeconds: 0, endSeconds: 3600, base: 64,
                          dips: [(600, 30 * 60, 62)])
        let nightHr = night(startSeconds: 0, endSeconds: 8 * 3600, base: 59,
                            dips: [(4 * 3600, 30 * 60, 55)])
        XCTAssertEqual(result([nap, nightSpan], napHr + nightHr), 55.0)
    }

    func testLowerNapWinsOverNight() {
        // A nap with a sustained 46 bpm window beats a 55 bpm night — the lowest 30-minute
        // average is the definition, wherever it sits.
        let nap = AppleStyleRestingHR.Span(start: start - 3 * 3600, end: start - 2 * 3600)
        let nightSpan = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        let napHr = night(at: start - 3 * 3600, startSeconds: 0, endSeconds: 3600, base: 52,
                          dips: [(600, 30 * 60, 46)])
        let nightHr = night(startSeconds: 0, endSeconds: 8 * 3600, base: 59,
                            dips: [(4 * 3600, 30 * 60, 55)])
        XCTAssertEqual(result([nap, nightSpan], napHr + nightHr), 46.0)
    }

    func testEmptyInputsReturnNil() {
        XCTAssertNil(AppleStyleRestingHR.nightRestingHR(spans: [], samples: []))
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        XCTAssertNil(result([s], []))
        XCTAssertNil(result([], night(startSeconds: 0, endSeconds: 3600, base: 60)))
        // Samples entirely outside any span.
        let outside = night(at: start - 5 * 3600, startSeconds: 0, endSeconds: 3600, base: 60)
        XCTAssertNil(result([s], outside))
    }

    func testBucketSpacingGivesSameAnswer() {
        // The bridge feeds 60-second hrBuckets; resampling a flat+dip night to buckets must
        // produce the same recovered level as raw 1 Hz (coverage gate is cadence-agnostic).
        let s = AppleStyleRestingHR.Span(start: start, end: start + 8 * 3600)
        let raw = night(startSeconds: 0, endSeconds: 8 * 3600, base: 62, dips: [(2 * 3600, 30 * 60, 48)])
        let buckets: [(ts: Int, bpm: Double)] = stride(from: 0, to: 8 * 3600, by: 60).map { b in
            let bin = raw.filter { $0.ts >= start + b && $0.ts < start + b + 60 }
            return (start + b, bin.isEmpty ? 62 : bin.reduce(0) { $0 + $1.bpm } / Double(bin.count))
        }
        XCTAssertEqual(result([s], buckets, spacing: 60), 48.0)
    }
}