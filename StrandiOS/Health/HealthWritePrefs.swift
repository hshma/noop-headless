import Foundation

/// Per-type gates for NOOP's OUTBOUND Apple Health writes (#health-write-toggles). Each feature the
/// write-back publishes can be switched off independently from Settings › Apple Health on iOS.
///
/// Semantics, deliberately narrow:
///  - SKIP-FUTURE-ONLY. A disabled type stops being written; samples already synced STAY in Apple
///    Health (we never delete user data from here), and re-enabling resumes on the next pass.
///  - Defaults are ALL ON, so an untouched install behaves byte-identically to before this existed.
///  - Authorization is unaffected: every write type is still requested up-front, so flipping a
///    toggle later needs no new permission dance — it is purely an app-level gate at the
///    `writeBack` funnel (`HealthKitBridge`), which every outbound path shares (auto write-back,
///    manual "Sync now", the §3.22 force pass).
///  - The continuous-HR gate sits BEFORE the per-device write cursor advances, so a stretch with HR
///    writing disabled never punches a permanent hole into the stream — re-enabling backfills it.
///
/// UserDefaults-backed and iOS-only (the whole HealthKit bridge is), so no `.noopbak`/Android-twin
/// contract applies. Keys are stable strings; toggles persist across reinstalls only via backups of
/// the app's defaults domain, which is fine for a preference.
enum HealthWriteFeature: String, CaseIterable {
    case sleep
    case heartRate
    case workouts
    case restingHeartRate
    case hrvSdnn
    case spo2
    case respiratoryRate
    case wristTemp
    case stepActiveKcal
    case bmrRestingKcal

    /// UserDefaults key for the feature's enabled flag.
    static func key(for feature: HealthWriteFeature) -> String { "healthWrite.\(feature.rawValue)" }

    var key: String { Self.key(for: self) }

    static func isEnabled(_ feature: HealthWriteFeature) -> Bool {
        // Absent key == enabled: the all-ON default preserves pre-toggle behavior exactly.
        UserDefaults.standard.object(forKey: key(for: feature)) as? Bool ?? true
    }

    static func setEnabled(_ feature: HealthWriteFeature, _ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key(for: feature))
    }

    static func isDisabled(_ feature: HealthWriteFeature) -> Bool { !isEnabled(feature) }

    /// How many features are currently switched off — drives the Sync tab's "· N types off" hint.
    static var disabledCount: Int { HealthWriteFeature.allCases.filter { isDisabled($0) }.count }
}
