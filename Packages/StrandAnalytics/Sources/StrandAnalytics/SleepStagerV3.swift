import Foundation
import WhoopProtocol

// SleepStagerV3 — evolution of the shipped V2 recipe (per-night z-scored cardiorespiratory
// emissions, 11-min HR-flatness deep gate, sleep-cycle priors, night-relative jerk thresholds,
// RR-RSA term, 2-pass Viterbi) with five measured additions:
//   • hrSd            — 60 s centred HR std (REM sympathetic bursts vs N3 flatness); V2 left it unused
//   • resp consumed   — direct 1 Hz resp-channel regularity (0.10–0.50 Hz) + per-epoch resp level
//   • hrRel           — absolute bpm above the night's 5th-percentile HR, clamped (deep lowest /
//                       REM rising; PMID 24293767). Deliberately NOT z-scored: the level is the signal.
//   • isolated-epoch flip fix — a lone epoch between two equal neighbours is a Viterbi flicker,
//                       not physiology
//   • forward–backward per-segment confidence + an EMPIRICAL-BAYES awake prior: median of the
//                       wearer's recent staged-WASO fractions, clamped to [5 %, 15 %], trusted from
//                       ≥3 nights — self-calibrating, so there is deliberately no user-facing slider.
//
// Derived from the StagerV3 reference implementation (this workspace), recipe evolution of
// SleepStagerV2. Constants validated on PhysioNet sleep-accel (31-subj PSG κ 0.339) and DREAMT
// data_64Hz (20-file in-sample κ 0.333; holdout S022–S041 κ 0.338 — no overfit gap). The shipped
// operating point is the reference's wakeSensitivity = 0.25 evaluation, baked as plain constants.

public enum SleepStagerV3 {

    // MARK: - Constants (locked; s = 0.25 operating point of the reference)

    static let padLo = 330
    static let padHi = 390

    static let stageNames = ["deep", "rem", "light", "awake"]

    /// Baked base log-priors (reference `baseLogPrior(for: 0.25)`):
    /// light log(0.485), deep log(0.14), rem log(0.20), awake log(0.13).
    static let baseLogPrior: [String: Double] = [
        "light": log(0.50 - 0.06 * 0.25),
        "deep": log(0.15 - 0.04 * 0.25),
        "rem": log(0.20),
        "awake": log(0.11 + 0.08 * 0.25),
    ]

    static let deepGateThresh = 0.20
    static let deepGateSlope = 5.0

    static let jerkFloorMoveMult = 35.0      // = 38 − 12·0.25
    static let jerkFloorGateMult = 51.75     // = 55 − 13·0.25
    static let motionGateBoost = 2.15        // = 2.0 + 0.6·0.25

    static let respWeight = 0.55
    static let respDirectWeight = 0.12

    static let deepZhvCoeff = -0.85
    static let deepZmvCoeff = -0.42
    static let deepHrSdCoeff = -0.28
    static let remZhvCoeff = 0.58
    static let remZmvCoeff = -0.65
    static let remZhrCoeff = 0.36
    static let remHrSdCoeff = 0.32
    static let awakeZmvCoeff = 1.15
    static let awakeZhvCoeff = 0.85
    static let awakeZhrCoeff = 0.45
    static let awakeHrSdCoeff = 0.15
    static let deepRespMeanCoeff = -0.06
    static let awakeRespMeanCoeff = 0.18

    // Absolute night-relative HR level (bpm above the night's 5th-percentile HR). NOT z-scored —
    // z-scoring would erase the level information. Clamped to [0, hrRelClampBpm] so one spurious
    // low HR sample setting the floor cannot dominate; coefficients are per-bpm and small.
    static let deepHrRelCoeff: Double = -0.04
    static let remHrRelCoeff: Double = 0.015
    static let awakeHrRelCoeff: Double = 0.0
    static let hrRelClampBpm: Double = 18.0

    // Empirical-Bayes bounds for the per-user awake prior: median of the wearer's recent staged
    // WASO fractions, clamped to a population-plausible band (healthy ~5% .. average ~15%).
    public static let ebPriorFloor: Double = 0.05
    public static let ebPriorCeiling: Double = 0.15
    /// Minimum nights of history before the empirical-Bayes prior is trusted.
    public static let ebMinNights: Int = 3

    // Sticky transition. Slightly less sticky than V2's matrix (validated as-is on the reference);
    // the zeroed awake→deep/rem row + the log(max(_,1e-9)) floor in `viterbi` are kept.
    static let transition: [String: [String: Double]] = [
        "deep":  ["deep": 0.84, "rem": 0.008, "light": 0.144, "awake": 0.008],
        "rem":   ["deep": 0.006, "rem": 0.86, "light": 0.12, "awake": 0.014],
        "light": ["deep": 0.055, "rem": 0.055, "light": 0.83, "awake": 0.06],
        "awake": ["deep": 0.0, "rem": 0.0, "light": 0.16, "awake": 0.84]
    ]

    static let deepHRZCoefficient: Double = 0.0   // measured worse on PSG; pinned at zero

    static let wakeRampStartFraction: Double = 0.70
    static let wakeRampWeight: Double = 0.50

    static let remLatencyPenalty = 3.0
    static let remLatencyMinutes = 60.0
    static let onsetSustainedEpochs = 10

    // MARK: - Entry points

    /// Drop-in entry point — same signature and return shape as `SleepStagerV2.stageSession`.
    public static func stageSession(start: Int, end: Int, grav: [GravitySample],
                                    hr: [HRSample], rr: [RRInterval], resp: [RespSample]) -> [StageSegment] {
        stageSessionDetailed(start: start, end: end, grav: grav, hr: hr, rr: rr, resp: resp,
                             recentWakeFractions: nil).segments
    }

    /// Staged segments plus per-segment HMM posterior confidence (0–1). When ≥ `ebMinNights`
    /// recent staged-WASO fractions are supplied, the awake prior becomes the empirical-Bayes
    /// median of that history (clamped `[ebPriorFloor, ebPriorCeiling]`) — the wearer's own
    /// measured base rate overriding the population constant. With no history this is identical
    /// to the fixed-prior path.
    public static func stageSessionDetailed(start: Int, end: Int,
                                            grav: [GravitySample], hr: [HRSample],
                                            rr: [RRInterval], resp: [RespSample],
                                            recentWakeFractions: [Double]? = nil)
        -> (segments: [StageSegment], confidence: [Double]) {
        // Empirical-Bayes prior wins over the population constant when enough history exists.
        var priors = baseLogPrior
        if let eb = recentWakeFractions.flatMap({ empiricalBayesAwakePrior(recentWakeFractions: $0) }) {
            priors["awake"] = eb
        }

        let stableGrav: [GravitySample] = isSorted(grav.map { $0.ts }) ? grav : grav.sorted { $0.ts < $1.ts }
        let stableHr: [HRSample] = isSorted(hr.map { $0.ts }) ? hr : hr.sorted { $0.ts < $1.ts }
        let stableRr: [RRInterval] = isSorted(rr.map { $0.ts }) ? rr : rr.sorted { $0.ts < $1.ts }
        let stableResp: [RespSample] = isSorted(resp.map { $0.ts }) ? resp : resp.sorted { $0.ts < $1.ts }

        let gravW = clipToWindow(stableGrav, lo: start - padLo, hi: end + padHi, ts: { $0.ts })
        let hrW = clipToWindow(stableHr, lo: start - padLo, hi: end + padHi, ts: { $0.ts })
        let rrW = clipToWindow(stableRr, lo: start - padLo, hi: end + padHi, ts: { $0.ts })
        let respW = clipToWindow(stableResp, lo: start - padLo, hi: end + padHi, ts: { $0.ts })

        let feats = features(start: start, end: end, grav: gravW, hr: hrW, rr: rrW, resp: respW)
        if feats.isEmpty {
            return ([StageSegment(start: start, end: end, stage: "light")], [1.0])
        }
        let (labels, emissions) = stageEpochs(feats, priors: priors)
        let epochConfidence = posteriorConfidences(emissions, labels: labels)

        var segments: [StageSegment] = []
        var segConf: [Double] = []
        var segEpochCounts: [Int] = []
        for (i, f) in feats.enumerated() {
            let stage = labels[i] == "awake" ? "wake" : labels[i]
            let segStart = i == 0 ? start : f.start
            let segEnd = i == feats.count - 1 ? end : feats[i + 1].start
            if let last = segments.last, last.stage == stage {
                segments[segments.count - 1].end = segEnd
                let n = segEpochCounts[segConf.count - 1]
                segConf[segConf.count - 1] = (segConf.last! * Double(n) + epochConfidence[i]) / Double(n + 1)
                segEpochCounts[segConf.count - 1] = n + 1
            } else {
                segments.append(StageSegment(start: segStart, end: segEnd, stage: stage))
                segConf.append(epochConfidence[i])
                segEpochCounts.append(1)
            }
        }
        return (segments, segConf)
    }

    /// Empirical-Bayes awake prior from the wearer's own recent nights: median staged WASO
    /// fraction, clamped to `[ebPriorFloor, ebPriorCeiling]`, trusted only with ≥ `ebMinNights`
    /// valid nights (non-finite / out-of-range values filtered). Returns log-space.
    public static func empiricalBayesAwakePrior(recentWakeFractions: [Double]) -> Double? {
        let vals = recentWakeFractions.filter { $0.isFinite && $0 >= 0 && $0 <= 1 }.sorted()
        guard vals.count >= ebMinNights else { return nil }
        let med = vals.count % 2 == 1 ? vals[vals.count / 2]
            : 0.5 * (vals[vals.count / 2 - 1] + vals[vals.count / 2])
        return log(min(max(med, ebPriorFloor), ebPriorCeiling))
    }

    private static func isSorted(_ arr: [Int]) -> Bool {
        if arr.count < 2 { return true }
        for i in 1..<arr.count where arr[i-1] > arr[i] { return false }
        return true
    }

    private static func clipToWindow<T>(_ samples: [T], lo: Int, hi: Int, ts: (T) -> Int) -> [T] {
        if samples.isEmpty { return samples }
        if ts(samples[0]) >= lo && ts(samples[samples.count - 1]) < hi { return samples }
        var l = 0, h = samples.count
        while l < h { let m = (l + h) / 2; if ts(samples[m]) < lo { l = m + 1 } else { h = m } }
        let start = l
        l = start; h = samples.count
        while l < h { let m = (l + h) / 2; if ts(samples[m]) < hi { l = m + 1 } else { h = m } }
        if start == 0 && l == samples.count { return samples }
        return Array(samples[start..<l])
    }

    // MARK: - Per-epoch features

    struct Epoch {
        let start: Int
        let hr: Double?
        let hrVar: Double?      // 5-min centred std
        let hrFlat11: Double?   // 11-min centred std
        let hrSd: Double?       // 60s centred std (e-30,e+30)
        let hrRel: Double?      // bpm above the night's 5th-pct HR, clamped — absolute level
        let moveFrac: Double
        let jerkMax: Double
        let respReg: Double?       // RSA from RR
        let respRegDirect: Double? // direct resp channel regularity
        let respMean: Double?      // mean resp amplitude
        let clock: Double
        let jerkScale: Double
        let minutesSinceOnset: Double
    }

    static func features(start: Int, end: Int, grav: [GravitySample],
                         hr: [HRSample], rr: [RRInterval], resp: [RespSample]) -> [Epoch] {
        if end <= start { return [] }
        let span = Double(max(1, end - start))

        var hrSum = [Int: Double](), hrCnt = [Int: Int]()
        for s in hr { hrSum[s.ts, default: 0] += Double(s.bpm); hrCnt[s.ts, default: 0] += 1 }
        var secHR = [Int: Double](); secHR.reserveCapacity(hrSum.count)
        for (k, v) in hrSum { secHR[k] = v / Double(hrCnt[k]!) }

        var gxSum = [Int: Double](), gySum = [Int: Double](), gzSum = [Int: Double](), gCnt = [Int: Int]()
        for g in grav { gxSum[g.ts, default: 0] += g.x; gySum[g.ts, default: 0] += g.y; gzSum[g.ts, default: 0] += g.z; gCnt[g.ts, default: 0] += 1 }
        var secG = [Int: (Double, Double, Double)](); secG.reserveCapacity(gCnt.count)
        for (k, c) in gCnt { let d = Double(c); secG[k] = (gxSum[k]! / d, gySum[k]! / d, gzSum[k]! / d) }

        var rrBy = [Int: [Double]]()
        for r in rr { rrBy[r.ts, default: []].append(Double(r.rrMs)) }

        var respSum = [Int: Double](), respCnt = [Int: Int]()
        for rs in resp { respSum[rs.ts, default: 0] += Double(rs.raw); respCnt[rs.ts, default: 0] += 1 }
        var secResp = [Int: Double]()
        for (k, v) in respSum { secResp[k] = v / Double(respCnt[k]!) }

        // Prefix sums over the per-second HR grid → O(1) windowed std for every feature window.
        let gridLo = secHR.keys.min()
        let gridHi = secHR.keys.max()
        var pCnt = [Int](), pSum = [Double](), pSq = [Double]()
        if let g0 = gridLo, let g1 = gridHi {
            let n = g1 - g0 + 1
            pCnt = [Int](repeating: 0, count: n + 1)
            pSum = [Double](repeating: 0, count: n + 1)
            pSq = [Double](repeating: 0, count: n + 1)
            for i in 0..<n {
                let v = secHR[g0 + i]
                pCnt[i + 1] = pCnt[i] + (v == nil ? 0 : 1)
                pSum[i + 1] = pSum[i] + (v ?? 0)
                pSq[i + 1] = pSq[i] + (v.map { $0 * $0 } ?? 0)
            }
        }
        func stdOfSeconds(_ lo: Int, _ hi: Int) -> Double? {
            guard let g0 = gridLo, let g1 = gridHi else { return nil }
            let a = max(lo, g0) - g0
            let b = min(hi, g1 + 1) - g0
            if b <= a { return nil }
            let cnt = pCnt[b] - pCnt[a]
            if cnt < 2 { return nil }
            let n = Double(cnt)
            let sv = pSum[b] - pSum[a]
            let sq = pSq[b] - pSq[a]
            let m = sv / n
            let v = (sq - 2 * m * sv + n * m * m) / n
            return (v < 0 ? 0 : v).squareRoot()
        }

        struct Raw {
            let start: Int; let hr: Double?; let hrVar: Double?; let hrFlat11: Double?; let hrSd: Double?
            let jerks: [Double]; let gapSec: Int; let jerkMax: Double
            let respReg: Double?; let respDirect: Double?; let respMean: Double?
            let clock: Double; let minutes: Double
        }
        var raws: [Raw] = []
        var allJerks: [Double] = []
        let firstE = ((start + 29) / 30) * 30
        var e = firstE
        while e < end {
            var hrs: [Double] = []
            var gseq: [(Double, Double, Double)] = []
            for s in e..<(e + 30) {
                if let h = secHR[s] { hrs.append(h) }
                if let g = secG[s] { gseq.append(g) }
            }
            if hrs.isEmpty && gseq.isEmpty { e += 30; continue }
            var jerks: [Double] = []
            for i in 1..<max(1, gseq.count) {
                let a = gseq[i - 1], b = gseq[i]
                let dx = a.0 - b.0, dy = a.1 - b.1, dz = a.2 - b.2
                jerks.append((dx * dx + dy * dy + dz * dz).squareRoot())
            }
            allJerks.append(contentsOf: jerks)
            let jerkMax = jerks.max() ?? 0.0
            let hrMean = hrs.isEmpty ? nil : hrs.reduce(0,+) / Double(hrs.count)
            let hrVar = stdOfSeconds(e - 150, e + 30 + 150)
            let hrFlat11 = stdOfSeconds(e - 330, e + 30 + 360)
            let hrSd = stdOfSeconds(e - 30, e + 30)

            var beats: [(Double, Double)] = []
            for s in (e - 90)..<(e + 120) {
                if let vs = rrBy[s] { for v in vs { beats.append((Double(s), min(max(v, 300), 2000))) } }
            }
            beats.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
            let respReg = respRegularity(beats)

            let respDirect: Double? = {
                if secResp.isEmpty { return nil }
                var vals: [Double] = []
                for s in (e - 60)..<(e + 60) {
                    if let v = secResp[s] { vals.append(v) }
                }
                if vals.count < 30 { return nil }
                return respDirectRegularity(vals)
            }()
            let respMean: Double? = {
                if secResp.isEmpty { return nil }
                var vals: [Double] = []
                for s in e..<(e+30) {
                    if let v = secResp[s] { vals.append(v) }
                }
                if vals.isEmpty { return nil }
                return vals.reduce(0,+)/Double(vals.count)
            }()

            raws.append(Raw(start: e, hr: hrMean, hrVar: hrVar, hrFlat11: hrFlat11, hrSd: hrSd,
                            jerks: jerks, gapSec: max(1, gseq.count - 1), jerkMax: jerkMax,
                            respReg: respReg, respDirect: respDirect, respMean: respMean,
                            clock: Double(e + 15 - start) / span,
                            minutes: Double(e + 15 - start) / 60.0))
            e += 30
        }
        let jerkScale: Double = {
            if allJerks.isEmpty { return 1e-6 }
            let s = allJerks.sorted(); let n = s.count
            return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
        }()
        let moveThr = jerkScale * jerkFloorMoveMult
        // Night HR floor for the absolute-level feature: 5th percentile of present epoch-mean HRs.
        let nightHrP05: Double? = {
            let vals = raws.compactMap { $0.hr }.sorted()
            guard !vals.isEmpty else { return nil }
            let idx = min(vals.count - 1, max(0, Int((0.05 * Double(vals.count - 1)).rounded())))
            return vals[idx]
        }()
        var feats: [Epoch] = []
        feats.reserveCapacity(raws.count)
        for r in raws {
            let moves = r.jerks.reduce(0) { $0 + ($1 > moveThr ? 1 : 0) }
            let hrRel: Double? = {
                guard let hr = r.hr, let floorHr = nightHrP05 else { return nil }
                return min(max(hr - floorHr, 0.0), hrRelClampBpm)
            }()
            feats.append(Epoch(
                start: r.start, hr: r.hr, hrVar: r.hrVar, hrFlat11: r.hrFlat11, hrSd: r.hrSd,
                hrRel: hrRel,
                moveFrac: Double(moves) / Double(r.gapSec), jerkMax: r.jerkMax,
                respReg: r.respReg, respRegDirect: r.respDirect, respMean: r.respMean,
                clock: r.clock, jerkScale: jerkScale, minutesSinceOnset: r.minutes))
        }
        return feats
    }

    // MARK: - Spectral regularity helpers

    static func respRegularity(_ beats: [(Double, Double)]) -> Double? {
        if beats.count < 12 { return nil }
        let t0 = beats.first!.0, tN = beats.last!.0
        if tN <= t0 { return nil }
        let n = Int(ceil((tN - t0) / 0.25 - 1e-9))
        if n < 16 { return nil }
        var y = [Double](repeating: 0, count: n)
        var seg = 0
        for i in 0..<n {
            let t = t0 + 0.25 * Double(i)
            while seg < beats.count - 2 && beats[seg + 1].0 < t { seg += 1 }
            let ta = beats[seg].0, tb = beats[seg + 1].0
            let va = beats[seg].1, vb = beats[seg + 1].1
            y[i] = tb <= ta ? va : va + min(max((t - ta) / (tb - ta), 0), 1) * (vb - va)
        }
        let mean = y.reduce(0, +) / Double(n)
        for i in 0..<n { y[i] -= mean }
        let kLo = Int(ceil(0.15 * 0.25 * Double(n)))
        let kHi = Int(floor(0.40 * 0.25 * Double(n)))
        if kHi < kLo || kLo < 0 { return nil }
        var maxP = 0.0, sumP = 0.0
        for k in kLo...kHi {
            var re = 0.0, im = 0.0
            let w = -2.0 * Double.pi * Double(k) / Double(n)
            for j in 0..<n { let a = w * Double(j); re += y[j] * cos(a); im += y[j] * sin(a) }
            let p = re * re + im * im
            sumP += p
            if p > maxP { maxP = p }
        }
        if sumP == 0 { return nil }
        return maxP / sumP
    }

    static func respDirectRegularity(_ vals: [Double]) -> Double? {
        if vals.count < 30 { return nil }
        let n = vals.count
        let mean = vals.reduce(0, +) / Double(n)
        let y = vals.map { $0 - mean }
        let kLo = Int(ceil(0.10 * Double(n)))
        let kHi = Int(floor(0.50 * Double(n)))
        if kHi < kLo || kLo < 0 { return nil }
        var maxP = 0.0, sumP = 0.0
        for k in kLo...kHi {
            var re = 0.0, im = 0.0
            let w = -2.0 * Double.pi * Double(k) / Double(n)
            for j in 0..<n {
                let a = w * Double(j)
                re += y[j] * cos(a)
                im += y[j] * sin(a)
            }
            let p = re * re + im * im
            sumP += p
            if p > maxP { maxP = p }
        }
        if sumP == 0 { return nil }
        return maxP / sumP
    }

    // MARK: - Prior machinery

    static func remLatencyGuard(_ minutesSinceOnset: Double) -> Double {
        remLatencyPenalty * min(1.0, max(0.0, 1.0 - minutesSinceOnset / remLatencyMinutes))
    }
    static func wakeRampTerm(_ c: Double) -> Double {
        wakeRampWeight * max(0.0, c - wakeRampStartFraction) / max(1e-9, 1.0 - wakeRampStartFraction)
    }
    static func cyclePrior(_ c: Double, _ minutesSinceOnset: Double, includeWakeRamp: Bool = true) -> [String: Double] {
        return ["deep": 1.2 * max(0.0, 1.0 - c / 0.55),
                "rem": 1.0 * c - remLatencyGuard(minutesSinceOnset),
                "light": 0.0,
                "awake": includeWakeRamp ? wakeRampTerm(c) : 0.0]
    }
    static func sustainedSleepOnset(_ labels: [String]) -> Int? {
        var run = 0
        for i in labels.indices {
            if labels[i] == "awake" { run = 0; continue }
            run += 1
            if run >= onsetSustainedEpochs { return i - onsetSustainedEpochs + 1 }
        }
        return nil
    }
    static func motionQuiescent(_ f: Epoch) -> Bool {
        f.moveFrac <= 0.0 && f.jerkMax <= f.jerkScale * jerkFloorGateMult
    }

    // MARK: - Emissions + decode

    static func viterbi(_ emSeq: [[String: Double]]) -> [String] {
        if emSeq.isEmpty { return [] }
        let logT = transition.mapValues { row in row.mapValues { log(max($0, 1e-9)) } }
        var V = emSeq[0]
        var back: [[String: String]] = []
        for t in 1..<emSeq.count {
            var newV = [String: Double](), bp = [String: String]()
            for s in stageNames {
                var bestPrev = stageNames[0]
                var bestVal = V[bestPrev]! + logT[bestPrev]![s]!
                for p in stageNames.dropFirst() {
                    let val = V[p]! + logT[p]![s]!
                    if val > bestVal { bestVal = val; bestPrev = p }
                }
                newV[s] = bestVal + emSeq[t][s]!
                bp[s] = bestPrev
            }
            V = newV; back.append(bp)
        }
        var last = stageNames[0], lastV = V[last]!
        for s in stageNames.dropFirst() where V[s]! > lastV { lastV = V[s]!; last = s }
        var path = [last]
        for bp in back.reversed() { last = bp[last]!; path.append(last) }
        return path.reversed()
    }

    /// Emission build + 2-pass Viterbi + isolated-epoch flip fix. `priors` overrides the base
    /// log-priors (the empirical-Bayes path); defaults are the baked population constants.
    static func stageEpochs(_ feats: [Epoch],
                            priors: [String: Double]? = nil,
                            jerkGateMult: Double = SleepStagerV3.jerkFloorGateMult,
                            motionBoost: Double = SleepStagerV3.motionGateBoost)
        -> (labels: [String], emissions: [[String: Double]]) {
        if feats.isEmpty { return ([], []) }
        let P = priors ?? baseLogPrior
        func zfun(_ vals: [Double?]) -> (Double?) -> Double {
            let present = vals.compactMap { $0 }
            if present.isEmpty { return { _ in 0.0 } }
            let m = present.reduce(0, +) / Double(present.count)
            let sd0 = (present.reduce(0.0) { $0 + ($1 - m) * ($1 - m) } / Double(present.count)).squareRoot()
            let sd = sd0 == 0 ? 1.0 : sd0
            return { v in v == nil ? 0.0 : (v! - m) / sd }
        }
        let zhr = zfun(feats.map { $0.hr })
        let zhv = zfun(feats.map { $0.hrVar })
        let zhsd = zfun(feats.map { $0.hrSd })
        let zmv = zfun(feats.map { Optional($0.moveFrac) })
        let zrg = zfun(feats.map { $0.respReg })
        let zrgDirect = zfun(feats.map { $0.respRegDirect })
        let zRespMean = zfun(feats.map { $0.respMean })
        let fsorted = feats.compactMap { $0.hrFlat11 }.sorted()
        func fpct(_ v: Double?) -> Double {
            guard let v = v, !fsorted.isEmpty else { return 0.5 }
            var lo = 0, hi = fsorted.count
            while lo < hi { let mid = (lo + hi) / 2; if fsorted[mid] <= v { lo = mid + 1 } else { hi = mid } }
            return Double(lo) / Double(fsorted.count)
        }
        var seq: [[String: Double]] = []
        seq.reserveCapacity(feats.count)
        for f in feats {
            let zhrv = zhr(f.hr), zhvv = zhv(f.hrVar), zhsdv = zhsd(f.hrSd), zmvv = zmv(f.moveFrac)
            let zRespM = zRespMean(f.respMean)
            // hrRel is NOT z-scored — the absolute level above the night floor is the signal.
            let hrRelV = min(max(f.hrRel ?? 0.0, 0.0), hrRelClampBpm)
            let gate = deepGateSlope * max(0.0, fpct(f.hrFlat11) - deepGateThresh)
            let awakeCardiac0 = awakeZhvCoeff * zhvv + awakeZhrCoeff * zhrv + awakeHrSdCoeff * zhsdv
            let awakeCardiac = motionQuiescent(f) ? min(0.0, awakeCardiac0) : awakeCardiac0
            var em: [String: Double] = [
                "deep": deepHRZCoefficient * zhrv + deepZhvCoeff * zhvv + deepHrSdCoeff * zhsdv + deepZmvCoeff * zmvv + deepRespMeanCoeff * zRespM + deepHrRelCoeff * hrRelV - gate + P["deep"]!,
                "rem": remZhvCoeff * zhvv + remHrSdCoeff * zhsdv + remZmvCoeff * zmvv + remZhrCoeff * zhrv + remHrRelCoeff * hrRelV + P["rem"]!,
                "light": P["light"]!,
                "awake": awakeZmvCoeff * zmvv + awakeCardiac + awakeRespMeanCoeff * zRespM + awakeHrRelCoeff * hrRelV + P["awake"]!,
            ]
            let pr = cyclePrior(f.clock, .infinity, includeWakeRamp: false)
            for s in stageNames { em[s]! += pr[s]! }
            if f.jerkMax > f.jerkScale * jerkGateMult { em["awake"]! += motionBoost }
            if let rg = f.respReg { let z = zrg(rg); em["deep"]! += respWeight * z; em["rem"]! -= respWeight * z }
            if let rgd = f.respRegDirect { let z = zrgDirect(rgd); em["deep"]! += respDirectWeight * z; em["rem"]! -= respDirectWeight * z }
            seq.append(em)
        }
        let provisional = viterbi(seq)
        let originMin = sustainedSleepOnset(provisional).map { feats[$0].minutesSinceOnset } ?? 0.0
        for i in feats.indices {
            seq[i]["rem"]! -= remLatencyGuard(feats[i].minutesSinceOnset - originMin)
            seq[i]["awake"]! += wakeRampTerm(feats[i].clock)
        }
        var labels = viterbi(seq)
        // Isolated-epoch flip fix: a single epoch labelled X strictly between two epochs of Y
        // (X≠Y) is a Viterbi flicker, not physiology — real stage bouts last minutes. Flip to Y.
        if labels.count >= 3 {
            for i in 1..<(labels.count - 1)
            where labels[i] != labels[i-1] && labels[i] != labels[i+1] && labels[i-1] == labels[i+1] {
                labels[i] = labels[i-1]
            }
        }
        return (labels, seq)
    }

    // MARK: - Forward–backward posteriors

    /// HMM posterior P(state_t | observations) via forward–backward on the same lattice Viterbi
    /// decodes. Emissions are exponentiated and renormalised per epoch (they are log-odds sums,
    /// not a distribution); transitions are the sticky matrix. Confidence of a staged label is
    /// its posterior at that epoch.
    static func posteriorConfidences(_ emSeq: [[String: Double]], labels: [String]) -> [Double] {
        guard !emSeq.isEmpty else { return [] }
        let n = emSeq.count, k = stageNames.count
        let idx = Dictionary(uniqueKeysWithValues: stageNames.enumerated().map { ($1, $0) })
        var B = [[Double]](repeating: [Double](repeating: 0, count: k), count: n)
        for t in 0..<n {
            var row = stageNames.map { exp(min(emSeq[t][$0] ?? 0, 50)) }
            let s = row.reduce(0, +)
            if s > 0 { for j in 0..<k { row[j] /= s } } else { for j in 0..<k { row[j] = 1.0 / Double(k) } }
            B[t] = row
        }
        var A = [[Double]](repeating: [Double](repeating: 1.0 / Double(k), count: k), count: k)
        for (from, row) in transition {
            guard let fi = idx[from] else { continue }
            let vals = stageNames.map { max(row[$0] ?? 0, 1e-9) }
            let sum = vals.reduce(0, +)
            for (j, s) in stageNames.enumerated() { A[fi][j] = (row[s] ?? 0) / sum }
        }
        var alpha = [[Double]](repeating: [Double](repeating: 0, count: k), count: n)
        var beta = [[Double]](repeating: [Double](repeating: 0, count: k), count: n)
        var cs = [Double](repeating: 1.0, count: n)
        for j in 0..<k { alpha[0][j] = B[0][j] / Double(k) }
        cs[0] = max(alpha[0].reduce(0, +), 1e-300)
        for j in 0..<k { alpha[0][j] /= cs[0] }
        for t in 1..<n {
            for j in 0..<k {
                var acc = 0.0
                for i in 0..<k { acc += alpha[t-1][i] * A[i][j] }
                alpha[t][j] = B[t][j] * acc
            }
            cs[t] = max(alpha[t].reduce(0, +), 1e-300)
            for j in 0..<k { alpha[t][j] /= cs[t] }
        }
        for j in 0..<k { beta[n-1][j] = 1.0 }
        for t in stride(from: n - 2, through: 0, by: -1) {
            for i in 0..<k {
                var acc = 0.0
                for j in 0..<k { acc += A[i][j] * B[t+1][j] * beta[t+1][j] }
                beta[t][i] = acc / cs[t+1]
            }
        }
        var out = [Double](repeating: 1.0, count: n)
        for t in 0..<n {
            var gamma = [Double](repeating: 0, count: k)
            var sum = 0.0
            for j in 0..<k {
                gamma[j] = alpha[t][j] * beta[t][j]
                sum += gamma[j]
            }
            if sum > 0 { for j in 0..<k { gamma[j] /= sum } }
            if let li = idx[labels[t]] { out[t] = min(max(gamma[li], 0), 1) }
        }
        return out
    }
}
