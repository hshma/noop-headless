import XCTest
@testable import Strand

/// Pins every branch of the smart-wake decision engine (#3.26). The heuristic is deliberately
/// conservative — it must refuse to fire into a deep-like stretch even when everything else says
/// "go" — so each refusal reason is asserted explicitly, not just the happy path.
final class SmartWakeEvaluatorTests: XCTestCase {
    private let targetTs = 1_787_492_700            // Sun 09:45 EDT
    private var windowStart: Int { targetTs - 30 * 60 }

    /// Flat samples at bpm over [start, start+spanSec] on a 60 s grid.
    private func flat(_ bpm: Double, start: Int, spanMin: Int) -> [SmartWakeEvaluator.Sample] {
        (0..<spanMin).map { SmartWakeEvaluator.Sample(ts: start + $0 * 60, bpm: bpm) }
    }
    private func ramp(from lo: Double, to hi: Double, start: Int, minutes: Int) -> [SmartWakeEvaluator.Sample] {
        (0...minutes).map { i in
            SmartWakeEvaluator.Sample(ts: start + i * 60,
                                      bpm: lo + (hi - lo) * Double(i) / Double(minutes))
        }
    }

    private func eval(_ samples: [SmartWakeEvaluator.Sample], now: Int, firedAlready: Bool = false,
                      windowStartTs: Int? = nil) -> SmartWakeEvaluator.Decision {
        SmartWakeEvaluator.evaluate(samples: samples, now: now,
                                    windowStartTs: windowStartTs ?? windowStart,
                                    targetTs: targetTs, firedAlready: firedAlready)
    }

    func testFires_onRisingHrInsideWindow() {
        // Context hour sits ~55 bpm; the recent 6 min ramps 50 → 62 (a surfacing).
        var samples = flat(55, start: targetTs - 45 * 60, spanMin: 39)
        samples += ramp(from: 50, to: 62, start: targetTs - 6 * 60, minutes: 6)
        guard case .fire = eval(samples, now: targetTs - 60) else {
            return XCTFail("rising HR inside the window must fire")
        }
    }

    func testWaits_onDeepSignature_evenInsideWindow() {
        // Flat, LOW, no variance: the classic deep valley. Must never fire.
        var samples = flat(58, start: targetTs - 45 * 60, spanMin: 39)
        samples += flat(49, start: targetTs - 6 * 60, spanMin: 6)
        guard case .wait(let why) = eval(samples, now: targetTs - 60) else {
            return XCTFail("deep signature must wait")
        }
        XCTAssertTrue(why.contains("deep-sleep signature"), why)
    }

    func testWaits_beforeWindow() {
        var samples = flat(55, start: targetTs - 90 * 60, spanMin: 45)
        samples += ramp(from: 50, to: 62, start: targetTs - 6 * 60, minutes: 6)
        guard case .wait(let why) = eval(samples, now: targetTs - 31 * 60) else {
            return XCTFail("outside window must wait")
        }
        XCTAssertEqual(why, "before wake window")
    }

    func testWaits_afterTarget() {
        let samples = flat(55, start: targetTs - 10 * 60, spanMin: 45)
        guard case .wait(let why) = eval(samples, now: targetTs + 60) else {
            return XCTFail("past target must wait")
        }
        XCTAssertEqual(why, "wake window closed")
    }

    func testWaits_whenAlreadyFiredTonight() {
        let samples = flat(55, start: targetTs - 45 * 60, spanMin: 45)
        guard case .wait(let why) = eval(samples, now: targetTs - 60, firedAlready: true) else {
            return XCTFail("latched night must wait")
        }
        XCTAssertEqual(why, "already fired tonight")
    }

    func testWaits_onInsufficientRecentData() {
        // One lonely sample inside the window: honest "not enough data", never a guess.
        let samples = [SmartWakeEvaluator.Sample(ts: targetTs - 120, bpm: 55)]
        guard case .wait(let why) = eval(samples, now: targetTs - 60) else {
            return XCTFail("thin data must wait")
        }
        XCTAssertTrue(why.hasPrefix("not enough recent samples"), why)
    }

    /// Regression (2026-08-24 audit): with <10 context samples the old code fell back to
    /// baseline = recentMedian, making the deep guard `x ≤ x−4` unsatisfiable and the light test
    /// trivially true — a GUARANTEED fire in any stage. Reachable by an app relaunch mid-window
    /// rebuilding the ring: ≥6 recent samples but thin context. Must wait instead.
    func testWaits_onInsufficientContext_afterRelaunch() {
        // Recent 6 min flat-LOW deep valley; only 3 context points before it.
        var samples = flat(48, start: targetTs - 9 * 60, spanMin: 3)
        samples += flat(49, start: targetTs - 6 * 60, spanMin: 6)
        guard case .wait(let why) = eval(samples, now: targetTs - 60) else {
            return XCTFail("thin context must wait, never fire")
        }
        XCTAssertTrue(why.hasPrefix("not enough context"), why)
    }

    /// The interpolated p50 keeps the deep-spread test meaningful for even-count windows
    /// ([50,51,52,53] → median 51.5, not the upper element), so a mildly varying low stretch still
    /// reads as deep when its spread is small relative to baseline.
    func testEvenCountMedian_interpolated() {
        XCTAssertEqual(SmartWakeEvaluator.percentile([50, 51, 52, 53], 0.5), 51.5)
        XCTAssertEqual(SmartWakeEvaluator.percentile([50], 0.5), 50)
    }

    /// The context baseline must EXCLUDE the recent stretch, or a long deep valley drags the bar down
    /// and deep reads as light. Context pinned high (65), recent pinned low-flat (52): deep signature.
    func testBaseline_excludesRecentStretch() {
        var samples = flat(65, start: targetTs - 45 * 60, spanMin: 39)
        samples += flat(52, start: targetTs - 6 * 60, spanMin: 6)
        guard case .wait(let why) = eval(samples, now: targetTs - 60) else {
            return XCTFail("low-flat after high context is still deep-like")
        }
        XCTAssertTrue(why.contains("deep-sleep signature"), why)
    }
}
