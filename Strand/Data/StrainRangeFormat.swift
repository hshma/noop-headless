import Foundation

/// Display-only optimal strain band mapping (today's Recovery % → suggested Day-Strain range on the
/// 0–21 axis). Kept out of `Screens/` so the headless iOS build excludes the CoupledView UI while
/// `AppModel` still reads the shared mapping. These are the APPROVED mapping and MUST stay
/// byte-identical to the Android `optimalStrainRange` (mirrors the App Contract in CoupledView).
enum StrainRangeFormat {
    static func optimalStrainRange(recovery: Double?) -> ClosedRange<Int>? {
        guard let r = recovery else { return nil }
        switch r {
        case 67...:   return 14...18
        case 34..<67: return 10...14
        default:      return 4...10
        }
    }
    static func optimalStrainRangeText(recovery: Double?) -> String {
        guard let band = optimalStrainRange(recovery: recovery) else { return "—" }
        return String(localized: "\(band.lowerBound) to \(band.upperBound)")
    }
}