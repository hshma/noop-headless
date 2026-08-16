import Foundation
import Combine

/// The single observable the L3 stress hook posts to and the check-in card observes. Self-contained —
/// the central wiring (Wave 3) holds one instance and calls `present()` when
/// `StressOnsetDetector.evaluate` returns `shouldNudge`; the card binds to `pending`.
///
/// Lives in Strand/System (not Screens/) so the shared/core lane — including the headless iOS build,
/// which excludes Screens/ — can own an instance and drive it from the BLE offload hook without
/// dragging in the card UI (the card itself stays in Screens/StressCheckInCard.swift).
@MainActor
final class StressNudgeCenter: ObservableObject {
    /// A live nudge awaiting the user, or nil. Carries the engine's honest numbers for the card copy.
    @Published var pending: Nudge? = nil

    struct Nudge: Equatable {
        /// The fast short-window RMSSD at the moment of the dip (ms), for the honest sub-line.
        let fastRMSSD: Double?
        /// The slow baseline RMSSD (ms) it dipped below.
        let baselineRMSSD: Double?
        /// When it fired.
        let firedAt: Date
    }

    /// Post a nudge (the central L3 hook calls this on a fire). Idempotent-ish: a newer fire replaces an
    /// un-acted one.
    func present(fastRMSSD: Double?, baselineRMSSD: Double?) {
        pending = Nudge(fastRMSSD: fastRMSSD, baselineRMSSD: baselineRMSSD, firedAt: Date())
    }

    func dismiss() { pending = nil }
}