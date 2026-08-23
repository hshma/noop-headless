import Foundation
#if os(iOS)
import BackgroundTasks
#endif

/// The headless sync agent's OPPORTUNISTIC background catch-up on iOS (default ON).
///
/// Standard `BGAppRefreshTask` mechanics: whenever iOS delivers a background-refresh window, NOOP wakes,
/// attaches to the bonded strap (reusing the OS-held link when the system kept it, else a system-initiated
/// connect) and pulls whatever recent chunks the strap will hand over in the ~30s budget. Synced data
/// then flows into Apple Health via the app-supplied post-sync closure WITHOUT the user reopening the app
/// — the scenePhase `.active` pass used to be the only path that landed a night's data in Health (the
/// previous gap).
///
/// HONEST about platform limits (the same discipline as `ScheduledDebugExport`):
/// - iOS decides when (and whether) a refresh window arrives; NOOP cannot promise a cadence. This is a
///   catch-up, not real-time — the connected foreground path stays the dependable one.
/// - A locked phone's data-protected store is unreadable (`beginBackfill`'s #222 bootstrap re-attempt),
///   so an overnight catch-up may land nothing when the phone is locked; a delivered window is
///   resubmitted and the next one tries again. Some catch-up value is still banked while unlocked.
/// - The run is BOUNDED to `budgetSeconds`; the offload is cut off at the deadline even mid-download. A
///   partial chunk that lands is a win (a full ~60s offload session cannot fit a ~30s refresh window).
///
/// Opt-in vs default: unlike every other NOOP automation, this is **default ON** — a headless sync agent
/// that silently does nothing in the background is the bug we are fixing. The Settings toggle can turn it
/// off. Everything stays on-device; nothing is sent anywhere.
@MainActor
enum BackgroundSync {

    // MARK: - Persisted settings (own keys)

    private enum K {
        static let enabled = "backgroundSync.enabled"   // master enable; default ON
        static let lastRun = "backgroundSync.lastRun"   // unix ts of the last DELIVERED catch-up attempt
    }

    /// Soft budget for one catch-up, seconds. A BGAppRefresh window is ~30s; reserve headroom so connect
    /// + a partial offload + the Health post-step fit. The offload itself is cut off at this deadline.
    static let budgetSeconds: TimeInterval = 25

    /// Earliest re-submission floor. Mirrors the connected `BackfillPolicy.periodicFloorSeconds` cadence so
    /// a resubmitted request never hot-loops a fresh window the instant one ends. iOS's own delivery
    /// scheduling is the real limiter anyway.
    static let resubmitFloorSeconds: TimeInterval = 900

    /// iOS BGTask identifier, derived from the running bundle id (rather than hardcoded) so it tracks
    /// BUNDLE_ID_PREFIX (Config/BundleId.xcconfig) and always matches the iOS target's
    /// `BGTaskSchedulerPermittedIdentifiers` (project.yml -> Info.plist), which is built from
    /// `$(PRODUCT_BUNDLE_IDENTIFIER)` the same way. Must also be registered at launch for `submit` to
    /// succeed — wired in `StrandiOSApp.init()`.
    static let bgTaskIdentifier = (Bundle.main.bundleIdentifier ?? "com.noopapp.noop") + ".sync"

    /// Master enable, default ON. Disabling cancels the pending request (so iOS stops delivering windows);
    /// enabling submits one. Reading is written as `.object` so "never touched" reads as the default.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: K.enabled) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: K.enabled)
            if newValue {
                submitBackgroundRequest()
            } else {
                cancel()
            }
        }
    }

    /// The last wall-clock time a background catch-up was DELIVERED and attempted (not necessarily landed
    /// a chunk — iOS decides delivery, and a locked phone can make the offload no-op). Surfaces in
    /// Settings so the toggle's honesty is verifiable.
    static var lastRunAt: Date? {
        guard let ts = UserDefaults.standard.object(forKey: K.lastRun) as? Double else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    /// Call on app start AND when the Settings screen appears so the schedule self-heals (re-submits after
    /// a relaunch). No-op when the feature is off.
    static func activateIfEnabled() {
        guard isEnabled else { return }
        submitBackgroundRequest()
    }

    // MARK: - iOS background task plumbing

    #if os(iOS)
    /// Register the BGTask handler. MUST be called from the app's launch (before launch finishes) AND the
    /// identifier MUST be listed in `BGTaskSchedulerPermittedIdentifiers` (project.yml -> Info.plist) for
    /// iOS to deliver the task. `runPostSync` is the app-supplied post-step that lands whatever synced
    /// into Apple Health (`HealthSyncRefreshCoordinator`), provided by `StrandiOSApp.init()` where the
    /// HealthKit bridge lives. Safe to leave uncalled: `submitBackgroundRequest()` fails gracefully and
    /// the foreground sync path still works.
    static func register(runPostSync: @escaping @MainActor () async -> Void) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgTaskIdentifier, using: nil) { task in
            // Everything this handler touches (AppModel / LiveState / BLEManager) is @MainActor; the
            // scheduler invokes the closure on its own queue, so hop explicitly.
            Task { @MainActor in
                await handle(task: task, runPostSync: runPostSync)
            }
        }
    }

    /// Delivered catch-up window. Single-shot: after the run, regardless of outcome, resubmit so a fresh
    /// window is armed for later (the resubmit floor above and iOS's own scheduling rate-limit cadence).
    private static func handle(task: BGTask, runPostSync: @escaping @MainActor () async -> Void) async {
        let completion = TaskCompletionGuard(task: task)
        // Arm the successor BEFORE any work (mirrors HealthWritebackBackgroundScheduler): the
        // expiration path below can be followed by instant process death when the background budget
        // runs out, and a submit that only happens at the end of `handle` is then never executed —
        // the request is consumed and background catch-up starves until the app is next opened.
        // Submitting again after the run keeps the normal floor cadence; submitting twice is
        // idempotent (a new BGAppRefreshTaskRequest replaces the pending one).
        if isEnabled { submitBackgroundRequest() }
        // iOS can kill the process before our work below returns if the background budget runs out;
        // report that honestly as a failure (so the run is retried) instead of leaving the task marked
        // incomplete. The successor is already armed above, so expiration no longer starves us.
        task.expirationHandler = { completion.finish(success: false) }
        // Disable-vs-delivery race: `setEnabled(false)` cancels the pending request, but iOS can already be
        // delivering one when the user turns the feature off — `cancel` loses that race. Gate on a fresh
        // enabled read so a stale delivery can't resurrect a background sync the user turned off. Disabled
        // is a terminal no-op: nothing to sync, nothing to resubmit (cancel the early arm too).
        guard isEnabled else {
            cancel()
            completion.finish(success: true)
            return
        }
        let succeeded = await runBoundedCatchUp(runPostSync: runPostSync)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: K.lastRun)
        submitBackgroundRequest()
        completion.finish(success: succeeded)
    }

    /// The bounded catch-up itself. Reuses the existing system-connect + gated `requestSync` machinery;
    /// no BLE behaviour of its own. Returns `success: true` when the window made an attempt we take
    /// responsibility for (delivered + connected sync attempted); a locked/no-strap state is reported as
    /// success so it isn't retried hot — the honest failure reporting belongs to the suspension case
    /// that iOS handles via the expiration handler.
    private static func runBoundedCatchUp(runPostSync: @escaping @MainActor () async -> Void) async -> Bool {
        guard let model = AppModel.shared else { return false }
        let deadline = Date().addingTimeInterval(budgetSeconds)
        // Attach to an OS-held link if the system kept one (the normal case), else kick a SYSTEM-initiated
        // connect (respects the bond-loop give-up). User-gesture `connect()` is deliberately NOT used.
        if !model.live.connected {
            model.ble.connectFromSystem()
            // Give a system connect a moment to land before we decide there is nothing to sync.
            while Date() < deadline, !model.live.connected {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        guard Date() < deadline else { return false }
        // Add a `.background` trigger so the delivered window is used even if the 15-min periodic floor
        // would normally swallow it; the connected/bonded gate + iOS delivery cadence are the real limits.
        model.ble.requestSync(.background)
        // Wait for an in-flight offload to visibly end (a chunk banks a `lastSyncedAt`), bounded by the
        // budget. A long deep backlog is intentionally NOT drained here — this window is too short.
        while Date() < deadline, model.live.backfilling {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // Whatever landed (or the Health import refresh) is pushed on through, so a night synced in the
        // background reaches Apple Health without a reopen. The app-supplied closure no-ops cheaply when
        // Health was never authorized.
        await runPostSync()
        return true
    }
    #endif

    /// Submit a background-refresh request for *no earlier than* `resubmitFloorSeconds` from now. Honest:
    /// iOS decides when (and whether) to actually run it, so this is best-effort. `try?` swallows the
    /// "identifier not permitted/registered" error so a build that has not wired project.yml still behaves.
    /// On macOS this is a no-op (no BGTaskScheduler), so the shared enabled-toggle compiles everywhere.
    private static func submitBackgroundRequest() {
        #if os(iOS)
        let request = BGAppRefreshTaskRequest(identifier: bgTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: resubmitFloorSeconds)
        try? BGTaskScheduler.shared.submit(request)
        #endif
    }

    /// Cancel any armed schedule. macOS no-op (the setter is the shared compile surface; only the iOS
    /// Settings tab ever toggles it).
    private static func cancel() {
        #if os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: bgTaskIdentifier)
        #endif
    }
}