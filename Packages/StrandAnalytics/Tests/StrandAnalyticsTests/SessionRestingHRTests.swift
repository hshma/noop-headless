import XCTest
import WhoopProtocol
@testable import StrandAnalytics

/// Pins the #686 artifact gates on the SESSION resting-HR floor. `SleepStager.sessionRestingHR` used
/// to take the minimum over ALL 5-min bin means ungated, so one dropout beat alone in a bin (mean =
/// that beat) became the night's resting HR and fed Karvonen Effort / Charge z-terms — while the
/// hardened implementation sat production-dead in `RecoveryScorer.restingHR`. The session floor now
/// DELEGATES to it: same definition, gates included.
final class SessionRestingHRTests: XCTestCase {
    private let start = 1_787_440_000
    private var end: Int { start + 3 * 300 }   // three 5-min bins

    /// One sample per bin at a plausible rate.
    private func populatedBins(_ bpm: Int, bins: Int = 3) -> [HRSample] {
        (0..<bins).flatMap { b in
            (0..<5).map { i in HRSample(ts: start + b * 300 + i * 50, bpm: bpm) }
        }
    }

    /// A single dropout beat ALONE in its bin must NOT become the night's floor: that bin's only
    /// sample is its own "mean" (12), far below the two well-populated 48 bpm bins. The #686 gate
    /// bars the thin bin from winning; the ungated legacy floor returned 12 here.
    func testDropoutArtifactBin_doesNotWinTheFloor() {
        var hr = populatedBins(48, bins: 2)                            // bins 0–1: 5×48 each
        hr.append(HRSample(ts: start + 2 * 300 + 10, bpm: 12))         // bin 2: the lone artifact
        XCTAssertEqual(SleepStager.sessionRestingHR(start: start, end: end, hr: hr), 48)
    }

    /// A sub-physiological but WELL-POPULATED bin still can't win the plausible gate; with NO
    /// qualifying bins anywhere, the legacy fallback ladder applies (lowest of all bin means).
    func testNoQualifyingBins_fallsBackToLegacyMinimum() {
        // All three bins hold exactly 5 samples at 12 bpm: well-populated but implausible.
        let hr = populatedBins(12)
        XCTAssertEqual(SleepStager.sessionRestingHR(start: start, end: end, hr: hr), 12)
    }

    /// Identical behaviour on a clean night: lowest qualifying bin is simply the answer.
    func testCleanNight_lowestPopulatedBinWins() {
        var hr = populatedBins(52)
        hr += (0..<5).map { i in HRSample(ts: start + 3 * 300 + i * 50, bpm: 46) }   // extend: 4th bin
        // Bins at 52 (x3) then 46 — the floor is 46.
        let e2 = start + 4 * 300
        XCTAssertEqual(SleepStager.sessionRestingHR(start: start, end: e2, hr: hr), 46)
    }

    /// No data → nil, unchanged.
    func testEmptyHr_returnsNil() {
        XCTAssertNil(SleepStager.sessionRestingHR(start: start, end: end, hr: []))
    }
}
