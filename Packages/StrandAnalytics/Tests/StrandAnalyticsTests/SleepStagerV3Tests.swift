import XCTest
@testable import StrandAnalytics
import WhoopProtocol

/// Contract coverage for `SleepStagerV3` — drop-in shape vs V1/V2, determinism, the
/// isolated-epoch flip fix, the empirical-Bayes awake prior (unit + integration), a frozen
/// golden hypnogram, and forward–backward confidence sanity.
/// NOT a fidelity re-measurement of the reference validation (DREAMT-20 0.333 / holdout
/// S022–S041 0.338 / sleep-accel-31 0.339); those live in the StagerV3 reference workspace.
final class SleepStagerV3Tests: XCTestCase {

    // MARK: - fixtures (mirror SleepStagerV2Tests conventions)

    private func stillGravity(start: Int, durationS: Int) -> [GravitySample] {
        (0..<durationS).map { GravitySample(ts: start + $0, x: 0, y: 0, z: 1.0) }
    }

    private func sleepHR(start: Int, durationS: Int, base: Int = 52) -> [HRSample] {
        (0..<durationS).map { HRSample(ts: start + $0, bpm: base + ($0 / 60) % 3) }
    }

    private func regularRR(start: Int, durationS: Int) -> [RRInterval] {
        (0..<durationS).map { i -> RRInterval in
            let rsa = Int(40.0 * sin(2.0 * Double.pi * Double(i) / 4.0))
            return RRInterval(ts: start + i, rrMs: 1000 + rsa)
        }
    }

    // MARK: 1. drop-in contract

    func testStagesTileTheWholeSpanContiguously() {
        let start = 1_751_513_600
        let duration = 90 * 60
        let segs = SleepStagerV3.stageSession(start: start, end: start + duration,
                                              grav: stillGravity(start: start - 600, durationS: duration + 1200),
                                              hr: sleepHR(start: start - 600, durationS: duration + 1200),
                                              rr: regularRR(start: start - 600, durationS: duration + 1200),
                                              resp: [])
        XCTAssertFalse(segs.isEmpty)
        XCTAssertEqual(segs.first!.start, start)
        XCTAssertEqual(segs.last!.end, start + duration)
        for i in 1..<segs.count {
            XCTAssertEqual(segs[i-1].end, segs[i].start, "segments must tile without gaps or overlaps")
        }
        for i in 1..<segs.count {
            XCTAssertNotEqual(segs[i-1].stage, segs[i].stage, "same-stage runs must be merged")
        }
        let allowed: Set<String> = ["wake", "light", "deep", "rem"]
        for s in segs { XCTAssertTrue(allowed.contains(s.stage), "canonical labels only, got \(s.stage)") }
    }

    func testDegenerateInputFallsBackToSingleLightBlock() {
        let start = 1_751_513_600
        XCTAssertEqual(SleepStagerV3.stageSession(start: start, end: start + 1800,
                                                  grav: [], hr: [], rr: [], resp: []),
                       [StageSegment(start: start, end: start + 1800, stage: "light")])
    }

    // MARK: 2. determinism

    func testSameInputTwiceIsByteIdentical() {
        let start = 1_751_513_600
        let dur = 90 * 60
        var grav = stillGravity(start: start - 600, durationS: dur + 1200)
        grav.append(GravitySample(ts: start + 3000, x: 0.4, y: 0.1, z: 0.9))   // one wrinkle
        let hr = sleepHR(start: start - 600, durationS: dur + 1200)
        let rr = regularRR(start: start - 600, durationS: dur + 1200)
        let a = SleepStagerV3.stageSessionDetailed(start: start, end: start + dur,
                                                   grav: grav, hr: hr, rr: rr, resp: [])
        let b = SleepStagerV3.stageSessionDetailed(start: start, end: start + dur,
                                                   grav: grav, hr: hr, rr: rr, resp: [])
        XCTAssertEqual(a.segments, b.segments)
        XCTAssertEqual(a.confidence, b.confidence)
    }

    // MARK: 3. isolated-epoch flip fix

    /// A single epoch whose jerk spikes past the motion gate sits between two deep stretches —
    /// pre-fix Viterbi flickers deep→awake→deep; the flip fix must erase the lone epoch so no
    /// stage ever appears strictly between two equal neighbours.
    func testIsolatedEpochBetweenEqualNeighboursIsFlipped() {
        var feats: [SleepStagerV3.Epoch] = []
        let base = 1_751_513_600
        for i in 0..<7 {
            let deepish = SleepStagerV3.Epoch(
                start: base + i * 30, hr: 50, hrVar: 1.0, hrFlat11: 1.0,
                hrSd: 0.6, hrRel: 0.0, moveFrac: 0, jerkMax: 0.001,
                respReg: nil, respRegDirect: nil, respMean: nil,
                clock: Double(i) / 7.0, jerkScale: 1e-3, minutesSinceOnset: Double(i) / 2.0)
            if i == 3 {
                // The flicker candidate: a jerk spike past the gate (+motionGateBoost awake vote).
                feats.append(SleepStagerV3.Epoch(
                    start: base + i * 30, hr: 50, hrVar: 1.0, hrFlat11: 1.0,
                    hrSd: 0.6, hrRel: 0.0, moveFrac: 0, jerkMax: 10.0,
                    respReg: nil, respRegDirect: nil, respMean: nil,
                    clock: Double(i) / 7.0, jerkScale: 1e-3, minutesSinceOnset: Double(i) / 2.0))
            } else {
                feats.append(deepish)
            }
        }
        let (labels, _) = SleepStagerV3.stageEpochs(feats)
        for i in 1..<(labels.count - 1) {
            XCTAssertFalse(labels[i] != labels[i-1] && labels[i] != labels[i+1] && labels[i-1] == labels[i+1],
                           "lone epoch \(labels[i]) at \(i) between two \(labels[i-1]) — flip fix did not run")
        }
    }

    // MARK: 4. empirical-Bayes prior unit behaviour

    func testEBPriorNeedsMinNights() {
        XCTAssertNil(SleepStagerV3.empiricalBayesAwakePrior(recentWakeFractions: []))
        XCTAssertNil(SleepStagerV3.empiricalBayesAwakePrior(recentWakeFractions: [0.06, 0.07]))
        XCTAssertNotNil(SleepStagerV3.empiricalBayesAwakePrior(recentWakeFractions: [0.06, 0.07, 0.08]))
    }

    func testEBPriorTakesTheMedian() {
        let odd = SleepStagerV3.empiricalBayesAwakePrior(recentWakeFractions: [0.20, 0.05, 0.09])
        XCTAssertEqual(odd!, log(0.09), accuracy: 1e-12)
        let even = SleepStagerV3.empiricalBayesAwakePrior(recentWakeFractions: [0.05, 0.08, 0.10, 0.30])
        XCTAssertEqual(even!, log(0.09), accuracy: 1e-12)
    }

    func testEBPriorClampsToPopulationBand() {
        XCTAssertEqual(SleepStagerV3.empiricalBayesAwakePrior(recentWakeFractions: [0.01, 0.02, 0.03])!,
                       log(0.05), accuracy: 1e-12)
        XCTAssertEqual(SleepStagerV3.empiricalBayesAwakePrior(recentWakeFractions: [0.5, 0.6, 0.7])!,
                       log(0.15), accuracy: 1e-12)
    }

    func testEBPriorFiltersNonFiniteAndOutOfRange() {
        let k = SleepStagerV3.empiricalBayesAwakePrior(recentWakeFractions: [.nan, -.infinity, 1.5,
                                                                             0.06, 0.07, 0.08])
        XCTAssertEqual(k!, log(0.07), accuracy: 1e-12)
    }

    // MARK: 5. empirical-Bayes integration

    /// A mostly-calm night with 24 scattered mild restlessness windows (45 s each, small
    /// alternation gravity, +10 bpm HR) plus two gate-spikes: enough borderline epochs that the
    /// awake prior moves real minutes, calibrated so nil-vs-low differs by ~8 min.
    private func calmNightSegments(recentWakeFractions: [Double]?) -> (wakeMin: Double, all: [StageSegment]) {
        let start = 1_751_513_600
        let dur = 90 * 60
        let lo = start - 600
        let total = dur + 1200
        var stretchSet = Set<Int>()
        let count = 24, span = dur / (count + 1)
        for k in 1...count {
            let s = 600 + k * span
            for d in 0..<45 { stretchSet.insert(s + d) }
        }
        var spikeSet = Set<Int>()
        for k in 1...2 { spikeSet.insert(600 + k * span + 22) }
        var grav: [GravitySample] = []
        var hr: [HRSample] = []
        var rr: [RRInterval] = []
        for i in 0..<total {
            let ts = lo + i
            let t = i - 600
            if stretchSet.contains(t) || spikeSet.contains(t) {
                grav.append(GravitySample(ts: ts, x: i.isMultiple(of: 2) ? 0.005 : -0.005, y: 0, z: 1.0))
            } else {
                grav.append(GravitySample(ts: ts, x: 0, y: 0, z: 1.0))
            }
            let bpm = 52 + (stretchSet.contains(t) ? 10 : 0) + (i / 60) % 3
            hr.append(HRSample(ts: ts, bpm: bpm))
            rr.append(RRInterval(ts: ts, rrMs: 60_000 / bpm))
        }
        let segs = SleepStagerV3.stageSessionDetailed(start: start, end: start + dur,
                                                      grav: grav, hr: hr, rr: rr, resp: [],
                                                      recentWakeFractions: recentWakeFractions).segments
        let wakeSec = segs.filter { $0.stage == "wake" }.reduce(0) { $0 + $1.end - $1.start }
        return (Double(wakeSec) / 60.0, segs)
    }

    func testLowEBHistoryReducesWakeVersusNoHistory() {
        let none = calmNightSegments(recentWakeFractions: nil)
        let low = calmNightSegments(recentWakeFractions: [0.05, 0.06, 0.07])
        XCTAssertLessThan(low.wakeMin, none.wakeMin,
                          "a 5–7 % measured-WASO history must lower the wake call versus the fixed prior")
    }

    func testEBHistoryClampsAtCeilingNotRawValue() {
        // Median 0.20 exceeds the ceiling: staging with five 0.20 nights must be byte-identical
        // to staging with an explicit at-ceiling history — never the raw 0.20 prior.
        let raw = calmNightSegments(recentWakeFractions: [0.20, 0.20, 0.20, 0.20, 0.20])
        let clamped = calmNightSegments(recentWakeFractions: [0.15, 0.15, 0.15])
        XCTAssertEqual(raw.all, clamped.all)
    }

    // MARK: 6. golden hypnogram

    /// Fixed integer multi-phase night: still gravity + low flat HR early (deep-favouring),
    /// rising HR mid, restless last third (motion-gate wake). Pinned EXACTLY — regenerate
    /// deliberately when the recipe changes, then re-freeze. Mirrors
    /// `SleepStagerV2Tests.testFrozenGoldenHypnogram` style.
    func testFrozenGoldenHypnogram() {
        let start = 1_751_513_600
        let phase = 90 * 60
        let dur = phase * 4
        var grav: [GravitySample] = []
        var hr: [HRSample] = []
        var rr: [RRInterval] = []
        for i in 0..<dur {
            let ts = start + i
            let ph = i / phase
            let restless = ph == 3 && (i % 20) < 6
            grav.append(restless ? GravitySample(ts: ts, x: 0.2, y: 0.15, z: 0.96)
                                  : GravitySample(ts: ts, x: 0, y: 0, z: 1.0))
            let bpm: Int
            switch ph {
            case 0: bpm = 50
            case 1: bpm = 54 + [0, 1, 2, 3, 2, 1][(i / 20) % 6]
            case 2: bpm = 56 + ((i / 60) % 4)
            default: bpm = 66 + ((i / 30) % 6)
            }
            hr.append(HRSample(ts: ts, bpm: bpm))
            let rsaAmp = [12, 60, 30, 20][ph]
            let rsa = [0, rsaAmp, 0, -rsaAmp][i % 4]
            rr.append(RRInterval(ts: ts, rrMs: (60_000 / bpm) + rsa))
        }
        let segs = SleepStagerV3.stageSession(start: start, end: start + dur, grav: grav, hr: hr, rr: rr, resp: [])
        let got = segs.map { seg -> String in
            "\(seg.start - start),\(seg.end - seg.start),\(seg.stage)"
        }.joined(separator: "|")
        // Frozen 2026-08-25 against the ported reference implementation (s=0.25 operating point).
        // Regenerate deliberately if any locked constant changes; this is the recipe-shape lock.
        XCTAssertEqual(got,
                       "0,5080,deep|5080,210,light|5290,240,rem|5530,5190,light|10720,5460,rem|16180,5420,wake")
    }

    // MARK: 7. confidence sanity

    func testConfidenceSanityOnGoldenNight() {
        let start = 1_751_513_600
        let phase = 90 * 60
        let dur = phase * 4
        var grav: [GravitySample] = []
        var hr: [HRSample] = []
        var rr: [RRInterval] = []
        for i in 0..<dur {
            let ts = start + i
            let ph = i / phase
            let restless = ph == 3 && (i % 20) < 6
            grav.append(restless ? GravitySample(ts: ts, x: 0.2, y: 0.15, z: 0.96)
                                  : GravitySample(ts: ts, x: 0, y: 0, z: 1.0))
            let bpm = ph == 0 ? 50 : (ph == 1 ? 54 : (ph == 2 ? 57 : 66)) + (i / 60) % 3
            hr.append(HRSample(ts: ts, bpm: bpm))
            rr.append(RRInterval(ts: ts, rrMs: 60_000 / bpm))
        }
        let out = SleepStagerV3.stageSessionDetailed(start: start, end: start + dur,
                                                     grav: grav, hr: hr, rr: rr, resp: [])
        XCTAssertFalse(out.confidence.isEmpty)
        XCTAssertTrue(out.confidence.allSatisfy { $0 >= 0 && $0 <= 1 }, "posteriors are probabilities")
        let high = out.confidence.filter { $0 > 0.9 }.count
        let low = out.confidence.filter { $0 < 0.7 }.count
        XCTAssertGreaterThan(high, low, "a clean crafted night should be mostly high-confidence")
    }
}
