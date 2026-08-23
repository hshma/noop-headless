import Foundation

/// Smart-wake decision engine — the Fitbit-style "wake me during light sleep" check.
///
/// APPROXIMATE BY DESIGN (CLAUDE.md derived-biosignal rule): this is a heart-rate-only heuristic over
/// a rolling window, not staged sleep. It ships as a default-OFF experimental companion to the
/// firmware alarm, which ALWAYS stays armed at the target time as the guaranteed fallback — a missed
/// or wrong smart wake degrades to exactly today's behavior, never to oversleeping.
///
/// Signals (all from the live 1 Hz HR stream while the strap is connected):
///  - DEEP-LIKE SIGNATURE — recent HR is flat AND well below tonight's baseline: `p90 − p10 < 3 bpm`
///    and `median ≤ baseline − 4`. Never fire into this; a buzz here wakes the user from the
///    restorative stage the feature exists to avoid.
///  - LIGHT/RISING — recent median is at/above the baseline band (`≥ baseline − 2`) OR the last
///    ~3 minutes rose ≥ 6 bpm over the prior stretch (an emerging surfacing).
///  - Baseline = the 40th percentile of the context hour EXCLUDING the recent stretch, so a long
///    deep valley does not drag the bar down and make deep read as light.
///
/// Pure and clock-free: every input is an argument, so AlarmReadback-style golden tests pin each
/// branch (SmartWakeEvaluatorTests). The caller owns sampling, gating (enabled / connected / inside
/// the wake window) and the once-per-night latch.
enum SmartWakeEvaluator {

    struct Sample: Equatable {
        let ts: Int        // unix seconds
        let bpm: Double
    }

    enum Decision: Equatable {
        case wait(reason: String)
        case fire(reason: String)
    }

    private static let recentWindowSec = 6 * 60
    private static let contextWindowSec = 45 * 60

    static func evaluate(samples: [Sample],
                         now: Int,
                         windowStartTs: Int,
                         targetTs: Int,
                         firedAlready: Bool) -> Decision {
        if firedAlready { return .wait(reason: "already fired tonight") }
        guard now >= windowStartTs else { return .wait(reason: "before wake window") }
        guard now < targetTs else { return .wait(reason: "wake window closed") }

        // Recent stretch: the last 6 minutes decide what the wearer is in RIGHT NOW.
        let recent = samples.filter { $0.ts > now - recentWindowSec && $0.ts <= now }
        guard recent.count >= 6 else { return .wait(reason: "not enough recent samples (\(recent.count))") }
        let recentSorted = recent.map(\.bpm).sorted()
        let rMedian = percentile(recentSorted, 0.5)
        let rP10 = percentile(recentSorted, 0.1)
        let rP90 = percentile(recentSorted, 0.9)

        // Context: the prior ~45 minutes sets tonight's personal baseline (excluding the recent
        // stretch so the current state cannot define its own reference). With too little context we
        // REFUSE rather than fall back to the recent median: a self-referential baseline makes the
        // deep guard unsatisfiable (`x ≤ x−4`) and the light test trivially true — a guaranteed wrong
        // buzz in any stage, e.g. right after an app relaunch mid-window rebuilt the ring.
        let context = samples.filter { $0.ts > now - contextWindowSec && $0.ts <= now - recentWindowSec }
        guard context.count >= 10 else { return .wait(reason: "not enough context (\(context.count))") }
        let baseline = percentile(context.map(\.bpm).sorted(), 0.4)

        // Deep-like: flat AND low. Both conditions must hold — a flat-but-high stretch is resting
        // awake (a fine time to wake), a low-but-variable one is cycling light sleep.
        if (rP90 - rP10) < 3 && rMedian <= baseline - 4 {
            return .wait(reason: String(format: "deep-sleep signature (median %.0f ≤ base %.0f − 4, spread %.1f)",
                                        rMedian, baseline, rP90 - rP10))
        }
        // Light/rising: sitting at-or-above the baseline band, or actively surfacing.
        let prior = samples.filter { $0.ts > now - 9 * 60 && $0.ts <= now - 3 * 60 }
        let rise = prior.count >= 5 ? rMedian - percentile(prior.map(\.bpm).sorted(), 0.5) : 0
        if rMedian >= baseline - 2 {
            return .fire(reason: String(format: "at/above-baseline band (median %.0f, base %.0f)", rMedian, baseline))
        }
        if rise >= 6 {
            return .fire(reason: String(format: "surfacing (rise +%.0f bpm over prior stretch)", rise))
        }
        return .wait(reason: String(format: "stable below baseline (median %.0f, base %.0f, rise %.1f)",
                                    rMedian, baseline, rise))
    }

    /// Linear-interpolated percentile on a pre-sorted array (empty-safe → 0). Interpolation makes
    /// p50 the true median for even counts, so the deep-spread test measures the real middle rather
    /// than biasing toward the upper element.
    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        guard sorted.count > 1 else { return sorted[0] }
        let pos = p * Double(sorted.count - 1)
        let lo = Int(pos.rounded(.down))
        let hi = min(lo + 1, sorted.count - 1)
        let frac = pos - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }
}
