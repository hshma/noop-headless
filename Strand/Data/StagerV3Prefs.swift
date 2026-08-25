import Foundation

/// Wake-sensitivity preference for the SleepStagerV3 engine (external StagerV3 package).
/// One clamped knob: priorAwake interpolates log(0.11+0.08·s) — the UI label shows the raw
/// wake prior percent (11%…19%, default 13% at s=0.25). Persisted under
/// `stagerV3WakeSensitivity`; changing it triggers a re-stage so staged nights reflect
/// the new operating point. Lives in `Data/` because both app targets compile that
/// directory (`Screens/` is macOS-shared only, and the slider surfaces on iOS too).
enum StagerV3Prefs {
    static let wakeSensitivityKey = "stagerV3WakeSensitivity"
    static let defaultWakeSensitivity = 0.25
    static func labelPercent(_ s: Double) -> Int { Int(((0.11 + 0.08 * min(max(s, 0), 1))) * 100) }
}
