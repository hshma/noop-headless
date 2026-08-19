import Foundation

// AppleStyleRestingHR.swift — an Apple-Watch-style daily resting heart rate for the Apple Health
// write-back, DEFINED SEPARATELY from the shipped WHOOP-style nightly floor so the two can stay
// honest about measuring different things.
//
// Apple's documented method (support.apple.com "Monitor your heart rate with Apple Watch"): the
// daily resting rate is calculated by correlating background heart-rate readings with
// accelerometer/stillness data while the user is in bed, taking the lowest ~30-minute average of
// those readings. The public description does not publish the exact windowing/filter internals,
// so this is a CLEAN-ROOM approximation of the documented behaviour over the ONE factual claim
// Apple publishes: in-bed, stillness-correlated, low sustained average — see docs/CONTRIBUTING.md
// "facts vs code". NOOP's own nightly `restingHr` is a different definition: the WHOOP-style
// 5-min rolling-mean FLOOR per session. The floor is what recovery/strain/charge score from; this
// type is what gets written to HealthKit's `.restingHeartRate`, so a watch-free WHOOP user's
// Health resting-energy ring matches what an Apple Watch would have written.
//
// HONEST HEDGING: APPROXIMATE — a derived signal written as a gap-fill, not a clinically
// validated measurement; a real Apple Watch's value is authoritative where present (Health's
// source precedence keeps it), this only fills nights no watch measured.
//
// This is a fork-side addition under a new file — no Kotlin twin exists; do not mirror it back.

/// Apple-Watch-style daily resting heart rate: the lowest sustained in-bed HR average.
public enum AppleStyleRestingHR {

    /// The sustained window (seconds) the documented method correlates over ≈ 30 minutes.
    public static let windowSeconds = 30 * 60

    /// Default wall time (seconds) each input sample represents when measuring coverage — the
    /// `hrBuckets` 60-second read the Apple Health bridge feeds in. A caller with raw ~1 Hz
    /// samples passes 1; the gate is cadence-agnostic either way.
    public static let defaultSampleSpacingSeconds = 60

    /// A window's wall time that must actually carry heart-rate data before its mean is trusted —
    /// the stand-in for Apple's "sufficient background readings available". Half of a 30-minute
    /// window (15 min) keeps off-wrist/gapped stretches from manufacturing a low mean out of a
    /// handful of samples, while tolerating cadence gaps.
    public static let minCoverageFraction = 0.5

    /// One in-bed span (unix seconds) a night's readings are correlated within.
    public struct Span: Sendable, Equatable {
        public let start: Int
        public let end: Int
        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }
    }

    /// The lowest mean over every 30-minute window backed by in-bed readings in `spans`, or nil
    /// when NO window carries `minCoverageFraction` of its wall time in data.
    ///
    /// Windows slide at each sample's timestamp and reach BACKWARD `windowSeconds` (the window of
    /// readings each sample closes), so a calm stretch is caught wherever it sits in the night —
    /// the 5-min tumbling floor can miss a dip that never aligns to its grid, and Apple's figure
    /// is a window average, not a floor, so the two must not coincide. Means are plain averages
    /// of the samples in the window; with 60-second bucket input that equals a time-weighted mean
    /// at that resolution. Coverage is the union of wall time the samples in the window plausibly
    /// represent (each covers `sampleSpacingSeconds`, capped at the gap to its successor), so a
    /// window straddling an off-wrist gap is penalized proportionally to the gap. `samples` may
    /// be in any order (sorted internally) and duplicated timestamps are allowed.
    public static func nightRestingHR(
        spans: [Span],
        samples: [(ts: Int, bpm: Double)],
        windowSeconds: Int = windowSeconds,
        sampleSpacingSeconds: Int = defaultSampleSpacingSeconds,
        minCoverageFraction: Double = minCoverageFraction
    ) -> Double? {
        // Keep only in-bed samples (correlate with stillness = the stager's detected spans).
        let inBed = samples.filter { s in
            spans.contains { s.ts >= $0.start && s.ts < $0.end }
        }.sorted { $0.ts < $1.ts }
        guard !inBed.isEmpty, windowSeconds > 0, sampleSpacingSeconds > 0,
              minCoverageFraction > 0, minCoverageFraction <= 1 else { return nil }

        let minCoverageSec = Double(windowSeconds) * minCoverageFraction
        let spacing = Double(sampleSpacingSeconds)
        var lo = 0
        var sum = 0.0
        var covered = 0.0
        var best: Double? = nil
        for hi in 0..<inBed.count {
            // Add sample `hi`: it backs `spacing` seconds of wall time, capped at the gap to the
            // previous sample (the previous sample's unbounded cell also shrinks to that gap).
            if hi > lo {
                let cell = min(spacing, Double(inBed[hi].ts - inBed[hi - 1].ts))
                covered += cell
            } else {
                covered += spacing
            }
            sum += inBed[hi].bpm
            // Shrink the left edge until the window is ≤ windowSeconds wide; a fully-worn night
            // never shrinks (samples sit ~1 s apart at 1 Hz, 60 s apart for buckets).
            while Double(inBed[hi].ts - inBed[lo].ts) >= Double(windowSeconds) {
                sum -= inBed[lo].bpm
                if lo + 1 <= hi {
                    covered -= min(spacing, Double(inBed[lo + 1].ts - inBed[lo].ts))
                }
                lo += 1
            }
            guard covered >= minCoverageSec else { continue }
            let mean = sum / Double(hi - lo + 1)
            if best == nil || mean < best! { best = mean }
        }
        return best
    }
}