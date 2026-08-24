#if os(iOS)
import SwiftUI
import StrandDesign
import UserNotifications

/// iOS entry point — a bare, headless shell over `RootTabView`.
///
/// Unlike the macOS menu-bar app and the old full iOS app, this build has no analytics UI and no
/// widget/Live-Activity/watch satellites. It is a pseudo-headless sync agent: it pairs a band, keeps
/// the Apple Health pipe fed (import + write-back), and runs background catch-up on foreground. All
/// the data-analysis / formula / pairing / HealthKit tooling still lives in the build and runs
/// headlessly — only the screens are gone.
@main
struct StrandiOSApp: App {
    @StateObject private var model: AppModel
    @StateObject private var health: HealthKitBridge

    @Environment(\.scenePhase) private var scenePhase
    /// Appearance preference (System/Light/Dark). Default follows the OS; the Settings tab writes it.
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue

    private static let setupLock = NSLock()
    private nonisolated(unsafe) static var setupDone = false
    private static var acquiredModel: AppModel?

    /// Process-level setup MUST run at most ONCE, and the app-layer model must be constructed at most
    /// once. SwiftUI does not guarantee `App.init` single-fires (scene restoration can re-create the
    /// App value); a second full init would (a) re-register the BGTask launch handlers — undefined
    /// behavior / NSInternalInconsistencyException on some iOS versions — and (b) build a throwaway
    /// second `AppModel`, whose `AppModel.init` clobbers `AppModel.shared`, so BackgroundSync's
    /// delivered windows would drive a dead engine instead of the installed one.
    static func acquireModel() -> AppModel {
        setupLock.lock()
        defer { setupLock.unlock() }
        if let m = acquiredModel { return m }
        let m = AppModel()
        acquiredModel = m
        return m
    }

    init() {
        // #1008: pin the pre-change Overnight-only default for existing installs before
        // anything reads it. Idempotent; a no-op on fresh installs and after the first launch.
        PuffinExperiment.migrateContinuousHrvOvernightDefault()
        #if DEBUG
        // DEBUG-only promo-screenshot harness: when launched with `--demo-hour <Int>`, pin Today to that
        // hour's day-cycle scene + a per-hour stat frame. No-op (active stays nil) when the arg is absent.
        // MUST live here, not in StrandApp.swift — that is the macOS @main and is excluded from the iOS
        // target, so the hook there never runs on iOS.
        DemoDayHarness.applyLaunchArgsIfNeeded()
        #endif
        // Foreground presentation: without a delegate, iOS suppresses a notification's banner while the app
        // is open, so a smart-alarm or wind-down reminder fired with NOOP foregrounded shows nothing.
        // Register before the first scene so any early-fired notification is presented. Idempotent.
        UNUserNotificationCenter.current().delegate = NotificationPresenter.shared

        let model = Self.acquireModel()
        _model = StateObject(wrappedValue: model)
        let bridge = HealthKitBridge(
            repo: model.repo,
            appleDeviceId: model.appleDeviceId,
            noopDeviceId: model.deviceId
        )
        _health = StateObject(wrappedValue: bridge)
        // #1021: publish to Apple Health when an offload lands, not only on foreground entry — the
        // scenePhase pass below starts the offload and wrote to Health in parallel with it, so a night
        // synced on open only reached Health at the next launch. Weak so the scene owns the bridge's
        // lifetime; the bridge no-ops unless Health was authorized.
        model.healthWriteBack = { [weak bridge] in await bridge?.writeBackAfterNewData() }
        model.healthForceWriteBack = { [weak bridge] in await bridge?.forceWriteBackAfterNewData() ?? true }

        // BGTask registrations: EXACTLY ONCE per process, guarded here rather than trusted to App.init
        // firing once. Captures the FIRST process model/bridge; a re-created App value reuses them via
        // acquireModel(), so the closures always reach the live instances.
        Self.setupLock.lock()
        let alreadyRegistered = Self.setupDone
        Self.setupDone = true
        Self.setupLock.unlock()
        if alreadyRegistered { return }
        // #1278: the Apple Health gate needs the strap's offload state, which the bridge never holds.
        // Read it through the model so `sync` / `writeBackAfterNewData` can defer while the band is
        // mid-backfill (the scenePhase block kicks the offload and syncs Health in parallel).
        // bridge.isStrapBackfilling = { [weak model] in model?.live.backfilling ?? false }
        // Headless background catch-up (default ON): register the BGAppRefresh handler and arm its first
        // window. The handler's post-sync step is the same scenePhase stairs — Health sync then cache
        // refresh — so a night synced in the background reaches Apple Health without a reopen. Must be
        // registered before launch finishes for `submit` to succeed; `AppModel.shared` (which the handler
        // uses to drive the BLE offload) is set by the time any window is delivered.
        BackgroundSync.register { [weak model, weak bridge] in
            await HealthSyncRefreshCoordinator.run(
                sync: { if let bridge { await bridge.sync() } },
                refresh: {
                    await model?.refreshAfterAppleHealthSync(authorized: bridge?.auth == .authorized)
                }
            )
        }
        BackgroundSync.activateIfEnabled()
        // Register a separate, always-on-while-authorized refresh task for Apple Health write-back.
        // The operation is write-only and bounded to the bridge's recent window; fresh BLE offloads still
        // use the immediate hook below. BGTaskScheduler chooses the actual wake time.
        HealthWritebackBackgroundScheduler.register { [weak bridge] in
            guard let bridge else { return false }
            let succeeded = await bridge.writeBackAfterNewData()
            // A person can revoke every write type in Settings while NOOP is closed. Stop requesting
            // wakes once the cold-launched bridge can no longer resume a prior share grant.
            if bridge.auth != .authorized {
                HealthWritebackBackgroundScheduler.cancel()
            }
            return succeeded
        }
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(model)
                .environmentObject(model.ble)
                .environmentObject(model.live)
                .environmentObject(model.repo)
                .environmentObject(model.profile)
                .environmentObject(model.behavior)
                .environmentObject(health)
                .preferredColorScheme(AppearanceMode.resolve(appearanceRaw).colorScheme)
                .environment(\.locale, AppLanguage.activeLocale)
                // Apple Health is explicitly opt-in. Once any write type is authorized, keep one
                // best-effort BGAppRefresh request armed; revoking all write access cancels it.
                .onChange(of: health.auth) { _, auth in
                    HealthWritebackBackgroundScheduler.updateSchedule(isAuthorized: auth == .authorized)
                }
                // #581: the `noop://import-health` deep link the iOS Shortcut opens after building the
                // HealthKit-free payload. Filter on the host so other future schemes don't trip the
                // importer; macOS never registers the scheme so this stays iOS-only.
                .onOpenURL { url in
                    if url.host == "import-health" {
                        model.handleHealthImportURL(url)
                    }
                }
                .alert("Import Apple Health data?", isPresented: Binding(
                    get: { model.pendingShortcutHealthImport != nil },
                    set: { showing in
                        if !showing { model.cancelPendingHealthImport() }
                    }
                )) {
                    Button("Import") { model.confirmPendingHealthImport() }
                    Button("Cancel", role: .cancel) { model.cancelPendingHealthImport() }
                } message: {
                    if let pending = model.pendingShortcutHealthImport {
                        Text("A Shortcut wants to add \(pending.daysCount) days and \(pending.workoutsCount) workouts to the Apple Health import source.")
                    } else {
                        Text("A Shortcut wants to add data to the Apple Health import source.")
                    }
                }
        }
        // HealthKit authorization is intentionally NOT requested on launch. The system permission
        // dialog without prior in-app rationale violates Apple HIG / App Review guidance instead of
        // showing context; it is requested from an explicit user action ("Enable Apple Health" on the
        // Sync tab). `refreshAuthIfPreviouslyGranted` re-primes `auth` for users who already granted
        // access (reads write/share status only, never prompts) so background syncs resume, and
        // `HealthKitBridge.sync` guards on `auth == .authorized`, keeping this trigger a safe no-op
        // until the user opts in.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // Re-arm the strap's smart alarm on foreground: the firmware alarm is a single instant
                // and iOS can't re-arm it while suspended, so it would otherwise fire once and stop.
                model.applySmartAlarm()
                // #267: pull a reasonably fresh sync on open rather than waiting for the 900s periodic
                // timer or an incidental reconnect. Floored at 90s and never clock/empty-streak-suppressed
                // (BackfillPolicy.shouldRun's .foreground case), so this is a safe no-op on rapid re-opens.
                model.ble.requestSync(.foreground)
                Task {
                    health.refreshAuthIfPreviouslyGranted()
                    // #1278: try the permission ask at the moment the user is actually looking at the
                    // app, BEFORE sync (which the mid-backfill gate may defer for a long deep-history
                    // offload) — otherwise a returning user who was never asked to share body
                    // temperature may never see a sheet at all. Throttled inside the bridge.
                    await health.requestPendingShareTypesIfNeeded()
                    HealthWritebackBackgroundScheduler.updateSchedule(
                        isAuthorized: health.auth == .authorized)
                    await HealthSyncRefreshCoordinator.run(
                        sync: { await health.sync() },
                        refresh: {
                            await model.refreshAfterAppleHealthSync(
                                authorized: health.auth == .authorized)
                        }
                    )
                }
            } else if phase == .background {
                // Re-submit on every transition because iOS may discard an old best-effort request.
                HealthWritebackBackgroundScheduler.updateSchedule(
                    isAuthorized: health.auth == .authorized)
            }
        }
    }
}
#endif