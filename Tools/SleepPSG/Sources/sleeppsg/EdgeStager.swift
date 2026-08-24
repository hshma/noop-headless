import Foundation
import StrandAnalytics
import WhoopProtocol

// EdgeStager.swift — faithful Swift transcription of Openstrap Edge's sleep stager
// (`cardio_stager.dart`, analytics @ d9362a6, MIT — © OpenStrap contributors), ported
// SOLELY so this harness can score it against PSG beside NOOP's shipped recipe.
//
// Everything here mirrors the Dart source's arithmetic: same windows, same robust-z
// axes and DREAMT-measured weights, same cutoffs (remCut 0.5 / deepCut 0.3), same
// post-processing chain (mode filter → Webster rescore (PUBLISHED table) →
// consolidate → short-deep merge). Personalization profile is intentionally NOT
// ported — the fair single-night comparison is cold-start per-night-local behavior,
// which is also what a fresh user gets.
//
// Deliberate input adaptation for this dataset (documented, not silent):
//   • sleep-accel carries NO beat-to-beat R-R, so rrMs/rrTs are passed EMPTY — the
//     engine's own contract allows it ("sparse/empty is fine") and its REM/deep
//     scores then lean on the hrSd axis alone via the measurable-axis weighted mean.
//   • accel arrives as per-second collapsed vectors (the same feed V2 gets).

// MARK: - Robust statistics (util.dart)

private func edgeMean(_ xs: [Double]) -> Double? {
    guard !xs.isEmpty else { return nil }
    var s = 0.0; for x in xs { s += x }
    return s / Double(xs.count)
}

private func edgeStddev(_ xs: [Double]) -> Double? {
    guard xs.count >= 2 else { return nil }
    let m = edgeMean(xs)!
    var s = 0.0
    for x in xs { let d = x - m; s += d * d }
    return (s / Double(xs.count - 1)).squareRoot()
}

/// Linear-interpolated percentile (p ∈ [0,100]) of an ALREADY-ASCENDING list.
private func percentileSorted(_ sorted: [Double], _ p: Double) -> Double? {
    guard !sorted.isEmpty else { return nil }
    if sorted.count == 1 { return sorted[0] }
    let rank = (p / 100) * Double(sorted.count - 1)
    let lo = Int(rank.rounded(.down)), hi = Int(rank.rounded(.up))
    if lo == hi { return sorted[lo] }
    let frac = rank - Double(lo)
    return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
}

private func edgePercentile(_ values: [Double], _ p: Double) -> Double? {
    percentileSorted(values.sorted(), p)
}

private func edgeMedian(_ xs: [Double]) -> Double? { edgePercentile(xs, 50) }

/// MAD scaled ×1.4826 (consistent σ estimator for normal data).
private func edgeMad(_ xs: [Double], scaled: Bool = true) -> Double? {
    guard !xs.isEmpty else { return nil }
    let m = edgeMedian(xs)!
    let dev = xs.map { abs($0 - m) }
    let raw = edgeMedian(dev)!
    return scaled ? raw * 1.4826 : raw
}

/// median + MAD scale; z null when the sample is degenerate (<2 pts or MAD 0).
private struct EdgeRobustScale {
    let med: Double, scale: Double
    static func of(_ sample: [Double]) -> EdgeRobustScale? {
        guard sample.count >= 2, let m = edgeMedian(sample), let s = edgeMad(sample), s != 0 else { return nil }
        return EdgeRobustScale(med: m, scale: s)
    }
    func z(_ x: Double) -> Double { (x - med) / scale }
}

// MARK: - Lomb–Scargle (Press & Rybicki form used by the REM features)

private struct EdgeLsPoint { let freqHz: Double; let psd: Double }

private func edgeLombScargle(_ t: [Double], _ y: [Double], _ freqsHz: [Double]) -> [EdgeLsPoint]? {
    let n = t.count
    guard n >= 4, y.count == n, !freqsHz.isEmpty else { return nil }
    let my = edgeMean(y)!
    let yc = y.map { $0 - my }
    var variance = 0.0
    for v in yc { variance += v * v }
    variance /= Double(n - 1)
    guard variance > 0 else { return nil }
    var tMin = t[0], tMax = t[0]
    for ti in t { if ti < tMin { tMin = ti }; if ti > tMax { tMax = ti } }
    let span = tMax - tMin
    guard span > 0 else { return nil }
    let psdScale = 2.0 * span / Double(n - 1)
    var out: [EdgeLsPoint] = []
    for fHz in freqsHz {
        let w = 2 * Double.pi * fHz
        if w == 0 { out.append(EdgeLsPoint(freqHz: 0, psd: 0)); continue }
        var sin2 = 0.0, cos2 = 0.0
        for ti in t { sin2 += sin(2 * w * ti); cos2 += cos(2 * w * ti) }
        let tau = atan2(sin2, cos2) / (2 * w)
        var cNum = 0.0, cDen = 0.0, sNum = 0.0, sDen = 0.0
        for i in 0..<n {
            let arg = w * (t[i] - tau)
            let c = cos(arg), s = sin(arg)
            cNum += yc[i] * c; cDen += c * c
            sNum += yc[i] * s; sDen += s * s
        }
        let term1 = cDen == 0 ? 0.0 : (cNum * cNum) / cDen
        let term2 = sDen == 0 ? 0.0 : (sNum * sNum) / sDen
        out.append(EdgeLsPoint(freqHz: fHz, psd: 0.5 * (term1 + term2) * psdScale))
    }
    return out
}

private func edgeFreqGrid(_ loHz: Double, _ hiHz: Double, _ n: Int) -> [Double] {
    guard n >= 1 else { return [] }
    if n == 1 { return [loHz] }
    let step = (hiHz - loHz) / Double(n - 1)
    return (0..<n).map { loHz + step * Double($0) }
}

private func edgeBandPower(_ spectrum: [EdgeLsPoint], _ loHz: Double, _ hiHz: Double) -> Double {
    var p = 0.0
    for i in 0..<spectrum.count {
        let f = spectrum[i].freqHz
        guard f >= loHz, f < hiHz else { continue }
        let df = i > 0 ? spectrum[i].freqHz - spectrum[i - 1].freqHz
                       : (spectrum.count > 1 ? spectrum[1].freqHz - spectrum[0].freqHz : 0.0)
        p += spectrum[i].psd * df
    }
    return p
}

// MARK: - Stager core (cardio_stager.dart)

enum EdgeStage { case wake, nrem, rem }

struct EdgeAccel {
    let tsMs: Double
    let x: Double
    let y: Double
    let z: Double
}

struct EdgeStagerResult {
    var stages: [EdgeStage]
    var deepFlag: [Bool]
    var confidence: Double
}

private let edgeEpochSec = 30
private let edgeMinHrCoverage = 0.5
private let wRemRk = 0.43
private let wRemSdnn = 0.32
private let wRemHrSd = 0.27
private let wRemLfhf = 0.12
private let wDeepRk = 0.53
private let wDeepSdnn = 0.41
private let wDeepHrSd = 0.43
private let wDeepLfhf = 0.33
private let remScoreCut = 0.5
private let deepScoreCut = 0.3
private let rrMin = 300.0
private let rrMax = 2000.0
private let rrMaxStep = 200.0

func edgeCardioStager(hr1hz: [Double], accel: [EdgeAccel],
                      rrMs: [Double] = [], rrTsMs: [Double] = [],
                      epochSec: Int = edgeEpochSec) -> EdgeStagerResult {
    func abstain() -> EdgeStagerResult {
        EdgeStagerResult(stages: [], deepFlag: [], confidence: 0)
    }
    let n = min(hr1hz.count, accel.count)
    let nEpoch = n / epochSec
    if nEpoch < 3 { return abstain() }

    // Per-second |accel| and a LOCALLY re-estimated 1 g reference (5-min centred median).
    var mag = [Double](repeating: 0, count: n)
    for i in 0..<n {
        let a = accel[i]
        mag[i] = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
    }
    let gRefHalf = 300 / 2
    var gRefByEpoch = [Double](repeating: 1.0, count: nEpoch)
    for e in 0..<nEpoch {
        let es = e * epochSec
        let lo = max(0, es - gRefHalf)
        let hi = min(n, es + epochSec + gRefHalf)
        gRefByEpoch[e] = edgeMedian(Array(mag[lo..<hi])) ?? 1.0
    }

    // Per-epoch features.
    var motion = [Double](repeating: 0, count: nEpoch)
    var hr = [Double](repeating: Double.nan, count: nEpoch)
    var hrSd = [Double](repeating: 0, count: nEpoch)
    var rmssdA = [Double](repeating: Double.nan, count: nEpoch)
    var sdnnA = [Double](repeating: Double.nan, count: nEpoch)
    var lfhfA = [Double](repeating: Double.nan, count: nEpoch)
    var rkA = [Double](repeating: Double.nan, count: nEpoch)

    for e in 0..<nEpoch {
        let s = e * epochSec, t = min(s + epochSec, n)
        let gRefE = gRefByEpoch[e]
        var ms = 0.0
        for i in s..<t {
            let d = mag[i] - gRefE
            ms += d > 0 ? d : 0
        }
        motion[e] = ms / Double(t - s)
        var hv: [Double] = []
        for i in s..<t where hr1hz[i] > 0 { hv.append(hr1hz[i]) }
        if !hv.isEmpty { hr[e] = edgeMean(hv)! }
        if hv.count >= 2 { hrSd[e] = edgeStddev(hv) ?? 0 }
        rmssdA[e] = edgeWindowRmssd(rrMs, rrTsMs, accel, s, t, epochSec)
        sdnnA[e] = edgeWindowSdnn(rrMs, rrTsMs, accel, s, t, epochSec)
        let rem = edgeWindowRemFeatures(rrMs, rrTsMs, accel, s, t)
        if let v = rem.lfhf { lfhfA[e] = v }
        if let v = rem.rk { rkA[e] = v }
    }

    return edgeClassify(motion: motion, hr: hr, hrSd: hrSd, rmssd: rmssdA,
                        lfhf: lfhfA, rk: rkA, sdnn: sdnnA, epochSec: epochSec)
}

private func edgeClassify(motion: [Double], hr: [Double], hrSd: [Double],
                          rmssd: [Double], lfhf: [Double], rk: [Double], sdnn: [Double],
                          epochSec: Int) -> EdgeStagerResult {
    func abstain() -> EdgeStagerResult {
        EdgeStagerResult(stages: [], deepFlag: [], confidence: 0)
    }
    let nEpoch = motion.count
    if nEpoch < 3 { return abstain() }

    let motMed = edgeMedian(motion) ?? 0
    let motMadRaw = edgeMad(motion, scaled: false) ?? 0
    let motUsable = motMadRaw > 0 && motMadRaw.isFinite
    let motMad = motUsable ? motMadRaw : 0.0
    let stillCut = motMed + 1.5 * motMad
    func still(_ e: Int) -> Bool { !motUsable || motion[e] <= stillCut }
    let bigMoveCut = motMed + 5.0 * motMad
    func bigMove(_ e: Int) -> Bool { motUsable && motion[e] > bigMoveCut }

    var sleepHr: [Double] = []
    for e in 0..<nEpoch where still(e) && !hr[e].isNaN { sleepHr.append(hr[e]) }
    var hrAll: [Double] = []
    for h in hr where !h.isNaN { hrAll.append(h) }
    let hrCov = nEpoch == 0 ? 0.0 : Double(hrAll.count) / Double(nEpoch)
    if hrCov < edgeMinHrCoverage { return abstain() }
    let hrMedGlobal = edgeMedian(sleepHr) ?? (edgeMean(hrAll) ?? 60)

    // Local rolling HR baselines (90-min half-window).
    let hrWinEpochs = 180
    var hrMedLocal = [Double](repeating: hrMedGlobal, count: nEpoch)
    var hrArousalLocal = [Double](repeating: hrMedGlobal + 6.0, count: nEpoch)
    var hrP25Local = [Double](repeating: hrMedGlobal, count: nEpoch)
    for e in 0..<nEpoch {
        let lo = max(0, e - hrWinEpochs)
        let hi = min(nEpoch, e + hrWinEpochs + 1)
        var win: [Double] = []
        for k in lo..<hi where still(k) && !hr[k].isNaN { win.append(hr[k]) }
        let sd = edgeStddev(win)
        win.sort()
        if let m = percentileSorted(win, 50) {
            hrMedLocal[e] = m
            hrArousalLocal[e] = m + max(6.0, sd ?? 6)
            hrP25Local[e] = percentileSorted(win, 25) ?? m
        }
    }

    var sleepRmssd: [Double] = [], sleepLfhf: [Double] = [], sleepRk: [Double] = []
    var sleepSdnn: [Double] = [], sleepHrSd: [Double] = []
    for e in 0..<nEpoch where still(e) {
        if !rmssd[e].isNaN { sleepRmssd.append(rmssd[e]) }
        if !lfhf[e].isNaN { sleepLfhf.append(lfhf[e]) }
        if !rk[e].isNaN { sleepRk.append(rk[e]) }
        if !sdnn[e].isNaN { sleepSdnn.append(sdnn[e]) }
        if hrSd[e] > 0 { sleepHrSd.append(hrSd[e]) }
    }
    let lfhfScale = EdgeRobustScale.of(sleepLfhf)
    let rkScale = EdgeRobustScale.of(sleepRk)
    let sdnnScale = EdgeRobustScale.of(sleepSdnn)
    let hrSdScale = EdgeRobustScale.of(sleepHrSd)

    var stages = [EdgeStage](repeating: .wake, count: nEpoch)
    var deepFlag = [Bool](repeating: false, count: nEpoch)
    func score(_ terms: [(Double?, Double)]) -> Double? {
        var num = 0.0, den = 0.0
        for (z, w) in terms {
            guard let z, !z.isNaN else { continue }
            num += z * w
            den += abs(w)
        }
        return den == 0 ? nil : num / den
    }
    for e in 0..<nEpoch {
        let hrMed = hrMedLocal[e], hrArousal = hrArousalLocal[e]
        let hrUp = !hr[e].isNaN && hr[e] >= hrArousal
        let bigPrev = e > 0 && bigMove(e - 1)
        let bigMoveWake = bigMove(e) && ((!hr[e].isNaN && hr[e] >= hrMed) || bigPrev)
        if hrUp || bigMoveWake { stages[e] = .wake; continue }

        let rkZ = (sleepRk.count >= 4 && !rk[e].isNaN) ? rkScale?.z(rk[e]) : nil
        let sdnnZ = (sleepSdnn.count >= 4 && !sdnn[e].isNaN) ? sdnnScale?.z(sdnn[e]) : nil
        let lfhfZ = (sleepLfhf.count >= 4 && !lfhf[e].isNaN) ? lfhfScale?.z(lfhf[e]) : nil
        let hrSdZ = (sleepHrSd.count >= 4 && hrSd[e] > 0) ? hrSdScale?.z(hrSd[e]) : nil

        let remScore = score([(rkZ, wRemRk), (sdnnZ, wRemSdnn), (hrSdZ, wRemHrSd), (lfhfZ, wRemLfhf)])
        let deepScore = score([(rkZ, -wDeepRk), (hrSdZ, -wDeepHrSd),
                               (sdnnZ, -wDeepSdnn), (lfhfZ, -wDeepLfhf)])

        let atonia = !bigMove(e)
        let hrTowardWake = !hr[e].isNaN && hr[e] >= hrP25Local[e]
        if let rs = remScore, rs > remScoreCut, atonia, hrTowardWake {
            stages[e] = .rem
        } else {
            stages[e] = .nrem
            deepFlag[e] = deepScore != nil && deepScore! > deepScoreCut
        }
    }

    // Post: mode filter → Webster continuity (published table) → consolidate → short-deep merge.
    edgeModeFilter(&stages)
    edgeWebsterRescore(&stages, epochSec)
    edgeConsolidate(&stages, epochSec)
    for e in 0..<min(deepFlag.count, stages.count) where deepFlag[e] && stages[e] != .nrem {
        deepFlag[e] = false
    }
    edgeMergeShortDeep(&deepFlag, stages, epochSec)

    var w = 0, r = 0
    for s in stages { if s == .wake { w += 1 } else if s == .rem { r += 1 } }
    let tot = Double(stages.count)
    let rrCov = nEpoch == 0 ? 0.0 : Double(sleepRmssd.count) / Double(nEpoch)
    let hrCovConf = min(max(hrCov, 0), 1)
    let conf = min(max((0.35 + 0.25 * rrCov) * hrCovConf, 0.15), 0.6)
    _ = w; _ = r; _ = tot
    return EdgeStagerResult(stages: stages, deepFlag: deepFlag, confidence: conf)
}

// MARK: - Window features

private func edgeCleanBeats(_ rrMs: [Double], _ rrTsMs: [Double], _ accel: [EdgeAccel],
                            _ s: Int, _ t: Int, halfWinMs: Double = 150_000) -> (beats: [Double], tsSec: [Double]) {
    if rrMs.isEmpty || rrTsMs.count != rrMs.count { return ([], []) }
    let mid = (s + t) / 2
    guard mid < accel.count else { return ([], []) }
    let centreMs = accel[mid].tsMs
    let lo = centreMs - halfWinMs, hi = centreMs + halfWinMs
    var a = 0, b = rrTsMs.count
    while a < b {
        let m = (a + b) >> 1
        if rrTsMs[m] < lo { a = m + 1 } else { b = m }
    }
    var beats: [Double] = [], tsSec: [Double] = []
    var prev: Double? = nil
    var i = a
    while i < rrMs.count {
        let ts = rrTsMs[i]
        if ts > hi { break }
        let v = rrMs[i]
        if v < rrMin || v > rrMax { prev = nil; i += 1; continue }
        if let p = prev, abs(v - p) > rrMaxStep { prev = v; i += 1; continue }
        beats.append(v)
        tsSec.append((ts - lo) / 1000.0)
        prev = v
        i += 1
    }
    return (beats, tsSec)
}

private func edgeWindowRmssd(_ rrMs: [Double], _ rrTsMs: [Double], _ accel: [EdgeAccel],
                             _ s: Int, _ t: Int, _ epochSec: Int) -> Double {
    let beats = edgeCleanBeats(rrMs, rrTsMs, accel, s, t).beats
    guard beats.count >= 5 else { return Double.nan }
    var ss = 0.0
    for i in 1..<beats.count { let d = beats[i] - beats[i - 1]; ss += d * d }
    return (ss / Double(beats.count - 1)).squareRoot()
}

private func edgeWindowSdnn(_ rrMs: [Double], _ rrTsMs: [Double], _ accel: [EdgeAccel],
                            _ s: Int, _ t: Int, _ epochSec: Int) -> Double {
    let beats = edgeCleanBeats(rrMs, rrTsMs, accel, s, t).beats
    guard beats.count >= 5, let m = edgeMean(beats) else { return Double.nan }
    var ss = 0.0
    for v in beats { let d = v - m; ss += d * d }
    return (ss / Double(beats.count - 1)).squareRoot()
}

private func edgeWindowRemFeatures(_ rrMs: [Double], _ rrTsMs: [Double], _ accel: [EdgeAccel],
                                   _ s: Int, _ t: Int) -> (lfhf: Double?, rk: Double?) {
    let win = edgeCleanBeats(rrMs, rrTsMs, accel, s, t, halfWinMs: 90_000)
    let beats = win.beats, beatTs = win.tsSec
    guard beats.count >= 16 else { return (nil, nil) }
    var rkSum = 0.0, rkCnt = 0
    var prevIhr: Double? = nil
    for v in beats {
        let ihr = 60000.0 / v
        if let p = prevIhr { rkSum += abs(ihr - p); rkCnt += 1 }
        prevIhr = ihr
    }
    let rk = rkCnt > 0 ? rkSum / Double(rkCnt) : nil
    var lfhf: Double? = nil
    if let first = beatTs.first, let last = beatTs.last {
        let spanSec = last - first
        if spanSec > 0 {
            let loHz = min(max(1.0 / spanSec, 0.0005), 0.04)
            if let ls = edgeLombScargle(beatTs, beats, edgeFreqGrid(loHz, 0.4, 240)) {
                let lf = edgeBandPower(ls, 0.04, 0.15)
                let hf = edgeBandPower(ls, 0.15, 0.40)
                if hf > 0 { lfhf = lf / hf }
            }
        }
    }
    return (lfhf, rk)
}

// MARK: - Post-processing

private func edgeModeFilter(_ s: inout [EdgeStage]) {
    let n = s.count
    guard n >= 3 else { return }
    var out = s
    for i in 1..<(n - 1) where s[i - 1] == s[i + 1] && s[i] != s[i - 1] {
        out[i] = s[i - 1]
    }
    s = out
}

private func edgeWebsterRescore(_ sm: inout [EdgeStage], _ epochSec: Int) {
    func isSleep(_ x: EdgeStage) -> Bool { x != .wake }
    let n = sm.count
    func minToEp(_ m: Double) -> Double { m * 60.0 / Double(epochSec) }
    let snap = sm
    var onset = -1, lastSleep = -1
    for i in 0..<n where isSleep(snap[i]) {
        if onset < 0 { onset = i }
        lastSleep = i
    }
    if onset < 0 { return }
    func runBefore(_ i: Int) -> Int {
        var c = 0, k = i - 1
        while k >= onset && isSleep(snap[k]) { c += 1; k -= 1 }
        return c
    }
    func runAfter(_ i: Int) -> Int {
        var c = 0, k = i + 1
        while k <= lastSleep && isSleep(snap[k]) { c += 1; k += 1 }
        return c
    }
    let rules: [(Double, Double)] = [(minToEp(15), minToEp(4)), (minToEp(10), minToEp(3)), (minToEp(4), minToEp(1))]
    var i = onset
    while i <= lastSleep {
        if isSleep(snap[i]) { i += 1; continue }
        var j = i
        while j <= lastSleep && !isSleep(snap[j]) { j += 1 }
        let wakeLen = Double(j - i)
        let ctx = Double(max(runBefore(i), runAfter(j - 1)))
        for r in rules where ctx >= r.0 && wakeLen <= r.1 {
            for k in i..<j { sm[k] = .nrem }
            break
        }
        i = j
    }
}

private func edgeConsolidate(_ sm: inout [EdgeStage], _ epochSec: Int) {
    let n = sm.count
    guard n > 0 else { return }
    let remGapEp = Int((5.0 * 60.0 / Double(epochSec)).rounded())
    let minBoutEp = Int((5.0 * 60.0 / Double(epochSec)).rounded())
    guard minBoutEp > 1 || remGapEp > 1 else { return }
    func isSleep(_ x: EdgeStage) -> Bool { x != .wake }

    // Step 1: bridge short NREM gaps flanked by substantial REM runs.
    do {
        var runs: [(Int, Int)] = []
        var p = 0
        while p < n {
            var q = p
            while q < n && sm[q] == sm[p] { q += 1 }
            runs.append((p, q)); p = q
        }
        for ri in 0..<runs.count {
            let (start, end) = runs[ri]
            guard sm[start] == .nrem else { continue }
            let gapLen = end - start
            guard gapLen < remGapEp else { continue }
            let left = ri > 0 && sm[runs[ri - 1].0] == .rem ? runs[ri - 1].1 - runs[ri - 1].0 : 0
            let right = ri + 1 < runs.count && sm[runs[ri + 1].0] == .rem ? runs[ri + 1].1 - runs[ri + 1].0 : 0
            if left > 0 && right > 0 && (left + right + gapLen) >= remGapEp {
                for k in start..<end { sm[k] = .rem }
            }
        }
    }
    // Step 2: merge short asleep bouts into the longer adjacent asleep bout (to fixed point).
    var changed = true
    while changed {
        changed = false
        var runs: [(Int, Int)] = []
        var p = 0
        while p < n {
            var q = p
            while q < n && sm[q] == sm[p] { q += 1 }
            runs.append((p, q)); p = q
        }
        for ri in 0..<runs.count {
            let (start, end) = runs[ri]
            let stage = sm[start]
            guard isSleep(stage), (end - start) < minBoutEp else { continue }
            var left: EdgeStage?, right: EdgeStage?
            var leftLen = 0, rightLen = 0
            if ri > 0 && isSleep(sm[runs[ri - 1].0]) { left = sm[runs[ri - 1].0]; leftLen = runs[ri - 1].1 - runs[ri - 1].0 }
            if ri + 1 < runs.count && isSleep(sm[runs[ri + 1].0]) { right = sm[runs[ri + 1].0]; rightLen = runs[ri + 1].1 - runs[ri + 1].0 }
            let target: EdgeStage?
            if let l = left, let r = right { target = leftLen >= rightLen ? l : r }
            else if let l = left { target = l }
            else if let r = right { target = r }
            else { continue }
            if target == stage { continue }
            for k in start..<end { sm[k] = target! }
            changed = true
            break
        }
    }
}

private func edgeMergeShortDeep(_ deepFlag: inout [Bool], _ sm: [EdgeStage], _ epochSec: Int) {
    let minEp = Int((3 * 60.0 / Double(epochSec)).rounded())
    guard minEp > 1 else { return }
    let n = deepFlag.count
    var i = 0
    while i < n {
        if !deepFlag[i] || sm[i] != .nrem { i += 1; continue }
        var j = i
        while j < n && deepFlag[j] && sm[j] == .nrem { j += 1 }
        if (j - i) < minEp {
            for k in i..<j { deepFlag[k] = false }
        }
        i = j
    }
}

// MARK: - Harness adapter

/// Stage a PSGSubject night with the Edge engine and emit StageSegments tiling [start, end].
/// Inputs are built DENSE per second over the window (the engine indexes positionally):
/// HR 0 where no sample (its documented off-skin sentinel), gravity carried forward
/// through dropouts (posture persists — an all-zero vector would fabricate ENMO spikes).
func stageEdge(_ s: PSGSubject) -> [StageSegment] {
    let n = max(0, s.end - s.start)
    guard n > 90 else { return [StageSegment(start: s.start, end: s.end, stage: "light")] }
    var hr1hz = [Double](repeating: 0, count: n)
    for h in s.hr {
        let i = h.ts - s.start
        if i >= 0 && i < n { hr1hz[i] = Double(h.bpm) }
    }
    var accel = [EdgeAccel]()
    accel.reserveCapacity(n)
    var cur = EdgeAccel(tsMs: Double(s.start) * 1000, x: 0, y: 0, z: 1)
    var gi = 0
    let grav = s.grav.sorted { $0.ts < $1.ts }
    for i in 0..<n {
        let ts = s.start + i
        while gi < grav.count && grav[gi].ts <= ts {
            let g = grav[gi]
            cur = EdgeAccel(tsMs: Double(g.ts) * 1000, x: g.x, y: g.y, z: g.z)
            gi += 1
        }
        accel.append(cur)
    }
    let res = edgeCardioStager(hr1hz: hr1hz, accel: accel, rrMs: [], rrTsMs: [])
    guard !res.stages.isEmpty else { return [StageSegment(start: s.start, end: s.end, stage: "wake")] }
    var segs: [StageSegment] = []
    for e in 0..<res.stages.count {
        let st: String
        switch res.stages[e] {
        case .wake: st = "wake"
        case .rem: st = "rem"
        case .nrem: st = res.deepFlag[e] ? "deep" : "light"
        }
        let segStart = s.start + e * 30
        let segEnd = min(s.end, segStart + 30)
        if let last = segs.last, last.stage == st {
            segs[segs.count - 1].end = segEnd
        } else {
            segs.append(StageSegment(start: segStart, end: segEnd, stage: st))
        }
    }
    if !segs.isEmpty { segs[segs.count - 1].end = s.end }
    return segs
}
