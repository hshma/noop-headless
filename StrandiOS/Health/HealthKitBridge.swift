#if os(iOS)
import Foundation
import HealthKit
import UIKit
import WhoopStore
import StrandAnalytics
import StrandImport

/// Two-way Apple Health bridge for the iOS app.
///
/// iOS has HealthKit (macOS does not), so the iOS target can do far more than parse a static export:
/// it reads the user's own Health data live and maps it onto the **same** `WhoopStore` rows the
/// macOS importer produces (under the `apple-health` source id), and it writes NOOP-computed metrics
/// back into Apple Health. Everything stays on-device and strictly opt-in.
@MainActor
final class HealthKitBridge: ObservableObject {

    enum AuthState: Equatable {
        case unknown, unavailable, denied, authorized
        /// The build can't talk to HealthKit at all: it was re-signed (free Apple ID / AltStore /
        /// Sideloadly) WITHOUT the `com.apple.developer.healthkit` entitlement, so the framework is
        /// present but the app can never read/write Health and can never appear under
        /// Settings › Health › Data Access & Devices. Distinct from `.denied` (entitled build, user
        /// said no) and `.unavailable` (no HealthKit hardware) so the UI can route to the honest
        /// file/Shortcuts import path instead of giving impossible Settings instructions (#348).
        case entitlementMissing
    }

    @Published private(set) var auth: AuthState = .unknown
    /// Wall clock of the last COMPLETED outbound pass. Restored from `lastSyncPersistKey` so the
    /// Sync card shows an accurate, persistent "Last synced" instead of "Never" until this
    /// session's first sync. Stamped at the `writeBack` success funnel (all callers).
    @Published private(set) var lastSync: Date?
    /// Persists `lastSync` across launches.
    private static let lastSyncPersistKey = "hkLastSyncAt.v1"
    @Published private(set) var syncing = false
    /// True when the bridge is authorized but not every write type is share-authorized (#1278). The
    /// permission sheet only auto-appears for types a user has never answered, so a legacy grant may
    /// never prompt for `.bodyTemperature`; the UI surfaces this so the user can enable the remaining
    /// types in Apple Health. Recomputed at each auth/request/write path and when the Sync card
    /// appears, because `authorizationStatus(for:)` is only readable here — the setting flips are
    /// invisible to SwiftUI unless this is explicit @Published state.
    @Published private(set) var needsWritePermission = false

    /// Coalesces a fresh-data notification that arrives while another HealthKit pass owns the bridge.
    /// Without this, a strap offload finishing during the foreground read/write pass was deferred until
    /// the next app open even though the newly-banked rows were already available locally.
    private var writeBackPending = false
    private var writeBackPendingForce = false
    /// A full two-way `sync()` collided with an in-flight pass and was coalesced. Serviced by
    /// `finishHealthPass` as a REAL sync (read + write), not the write-only reconciliation a bare
    /// `writeBackPending` produces — otherwise the Health→store read half of that call was dropped.
    private var syncPending = false
    /// The most recent failure surfaced by `sync` / `writeBack`. Cleared on a successful run. UI binds
    /// here so an Apple Health auth revoke, quota hit, or invalid sample is visible instead of silent.
    @Published private(set) var lastError: String?

    private let store = HKHealthStore()
    private let repo: Repository
    /// Source id imported HealthKit data lands under (matches `AppModel.appleDeviceId`).
    private let appleDeviceId: String
    /// NOOP's own strap-derived source id, read back when writing into Health.
    private let noopDeviceId: String
    /// NOOP's on-device COMPUTED daily scores (recovery/HRV/RHR/SpO₂/resp) live under the sibling
    /// `deviceId + "-noop"` id — mirrors `Repository.computedDeviceId` / `IntelligenceEngine.computedId`.
    /// `writeBack` must read this, not the raw import id: a Bluetooth-only WHOOP user has no imported
    /// `noopDeviceId` daily row, so those metrics exist ONLY here.
    private var computedDeviceId: String { noopDeviceId + "-noop" }

    /// Reports whether the WHOOP strap is currently mid history-offload (`LiveState.backfilling`).
    /// The bridge holds no `LiveState` reference of its own; the iOS app root wires this closure
    /// alongside `healthWriteBack` (#1278). When true, `sync` and the write-back defer wholesale
    /// rather than race the chunk-by-chunk hydration with a read + re-write pass.
    // var isStrapBackfilling: () -> Bool = { false }

    /// Recomputed `needsWritePermission` off the live share statuses. Called wherever `auth` or the
    /// granted set may have changed, and when the Sync card appears (a Settings › Health round-trip
    /// can flip a write toggle with the app absent, leaving the stale UI behind otherwise).
    ///
    /// Only a `.notDetermined` write type counts: that is the one case the "Request access" button can
    /// actually resolve (HealthKit re-prompts for undetermined types). A `.sharingDenied` type is an
    /// answered "no" that requestAuthorization can never re-promote and that the write features already
    /// skip harmlessly — surfacing it would show a button that can never succeed (#1278 regression).
    func refreshNeedsWritePermission() {
        needsWritePermission = auth == .authorized
            && writeTypes.contains { store.authorizationStatus(for: $0) == .notDetermined }
    }

    init(repo: Repository, appleDeviceId: String, noopDeviceId: String) {
        self.repo = repo
        self.appleDeviceId = appleDeviceId
        self.noopDeviceId = noopDeviceId
        // Order matters: a free-signed build with no HealthKit entitlement is dead in the water even
        // where the hardware supports Health, so surface that first. `.unavailable` (no HealthKit at
        // all, e.g. iPad without the framework) still wins where it applies because we only reach the
        // entitlement check when `isHealthDataAvailable()` is true.
        if !HKHealthStore.isHealthDataAvailable() {
            auth = .unavailable
        } else if !HealthKitBridge.hasHealthKitEntitlement {
            auth = .entitlementMissing
        }
        // Cold-start restore: the last pass may have been yesterday (or from a background write-back),
        // so the card must open on the persisted truth, never "Never".
        let stored = UserDefaults.standard.object(forKey: Self.lastSyncPersistKey) as? TimeInterval
        if let stored { lastSync = Date(timeIntervalSince1970: stored) }
    }

    // MARK: - Types

    private var readTypes: Set<HKObjectType> {
        var s = Set<HKObjectType>()
        for id in HealthKitBridge.quantityReadIds { if let t = HKObjectType.quantityType(forIdentifier: id) { s.insert(t) } }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { s.insert(sleep) }
        s.insert(HKObjectType.workoutType())
        // Anthropometrics for the resting-energy BMR estimate: height (quantity) is read as a
        // sample above; date of birth + biological sex are characteristics. Read-only.
        if let dob = HKObjectType.characteristicType(forIdentifier: .dateOfBirth) { s.insert(dob) }
        if let sex = HKObjectType.characteristicType(forIdentifier: .biologicalSex) { s.insert(sex) }
        return s
    }

    private var writeTypes: Set<HKSampleType> {
        var s = Set<HKSampleType>()
        for id in HealthKitBridge.quantityWriteIds + HealthKitBridge.highResQuantityWriteIds
            where !HealthKitBridge.writeDenied.contains(id) {
            if let t = HKObjectType.quantityType(forIdentifier: id) { s.insert(t) }
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { s.insert(sleep) }
        s.insert(HKObjectType.workoutType())
        return s
    }

    // Every id here ends up in the HealthKit permission dialog. Only request what `sync` actually
    // aggregates into `DayAgg`; adding read scopes the app never consumes makes the consent prompt
    // noisier and surfaces a privacy ask we don't honour.
    private static let quantityReadIds: [HKQuantityTypeIdentifier] = [
        .heartRate, .restingHeartRate, .heartRateVariabilitySDNN, .oxygenSaturation,
        .respiratoryRate, .bodyTemperature, .stepCount, .activeEnergyBurned,
        .basalEnergyBurned, .vo2Max,
        // Body composition — READ-ONLY (#20). Imported under the apple-health source like the file
        // importer already ingests; deliberately NOT in quantityWriteIds (we never write these back).
        .bodyMass, .bodyFatPercentage, .leanBodyMass, .bodyMassIndex,
        // Height — READ-ONLY. Consumed by the resting-energy BMR profile (a 20-year-old male
        // estimates ~100 kcal/day higher than the fallback profile).
        .height,
        // Water — READ-ONLY (#949), so drinks logged in a dedicated hydration app (or by a smart bottle)
        // show up without being typed in twice. Lands in the hydration source rather than apple-health,
        // because the hydration screen is what consumes it. Never written back.
        .dietaryWater,
        // Caffeine — READ-ONLY (#949). Feeds the caffeine window's decay estimate, which already stores
        // time + optional mg per intake, so a Health sample maps onto it directly. Apple exposes this as
        // its own narrow type; Health Connect has no caffeine-only scope (caffeine is a field on
        // NutritionRecord, behind READ_NUTRITION — the whole food log), which is why Android is not
        // matched here. Never written back.
        .dietaryCaffeine
    ]
    private static let quantityWriteIds: [HKQuantityTypeIdentifier] = [
        .restingHeartRate, .heartRateVariabilitySDNN, .oxygenSaturation, .respiratoryRate
    ]
    /// Identifiers that must NEVER enter a `requestAuthorization(toShare:)` set, filtered out of every
    /// write set below (#1366). HealthKit reserves some quantity types to Apple Watch —
    /// `.appleSleepingWristTemperature`, the only type that fits a worn wrist skin temperature, is one —
    /// and asking to SHARE such a type does not fail softly: it raises an uncatchable ObjC
    /// `NSInvalidArgumentException` ("Authorization to share the following types is disallowed") that
    /// terminates the app on launch (verified on device, iOS 27). Swift `try/catch` cannot intercept an
    /// `NSException`, so the ONLY defense is to keep read-only ids out of the share set. Filtering here
    /// makes that structural: a read-only id added to a write list by mistake is dropped from the ask
    /// instead of bricking launch, turning a ship-and-crash into a no-op.
    private static let writeDenied: Set<HKQuantityTypeIdentifier> = [.appleSleepingWristTemperature]
    // High-res write-back shares: the continuous 1-minute HR stream, the energy/distance samples
    // attached to written workouts, the daily resting-energy (basal) gap-fill, and the nightly
    // wrist-temp mean (#1278). Kept out of
    // `quantityWriteIds` so `legacyCoreWriteTypes` (the auth-resume set) stays exactly what pre-update
    // users granted; a returning user triggers the "new types" re-request in
    // `refreshAuthIfPreviouslyGranted`. The wrist-only `.appleSleepingWristTemperature` type is
    // Apple-Watch-reserved, so `.bodyTemperature` is the writable slot. A WHOOP 4.0 night's °C is
    // PROVISIONAL (per-device anchor + slope, #938); the 5/MG value is exact centidegrees. Written as the
    // worn nightly mean, a relative wrist signal — not a clinical body temperature.
    private static let highResQuantityWriteIds: [HKQuantityTypeIdentifier] = [
        .heartRate, .activeEnergyBurned, .basalEnergyBurned, .distanceWalkingRunning, .distanceCycling,
        .bodyTemperature
    ]

    // MARK: - Authorization

    /// UserDefaults key holding the read set the user was last asked about.
    private static let readTypeSignatureKey = "noop.health.readTypeSignature"

    /// UserDefaults key gating the one-time 90-day hourly-step backfill (see the hourly collection
    /// below). Set once the first hourly-step HealthKit query actually returns rows; every later
    /// `sync()` only walks the same window the daily collectors already use.
    private static let hourlyStepsBackfilledKey = "applehealth.hourlySteps.backfilled"

    /// A stable fingerprint of the read types currently requested.
    private static var readTypeSignature: String {
        quantityReadIds.map(\.rawValue).sorted().joined(separator: ",")
    }

    private static func persistReadTypeSignature() {
        UserDefaults.standard.set(readTypeSignature, forKey: readTypeSignatureKey)
    }

    /// Re-request authorization when the app has STARTED reading a type it never used to (#949).
    ///
    /// HealthKit never reports read authorization, and `requestAuthorization` is only called from the
    /// connect button. So a read type added in an update stays `.notDetermined` for everyone who granted
    /// access before it existed, and its queries return empty forever — indistinguishable from "you have
    /// no water in Health", and silent. Water and caffeine would have done nothing at all for every
    /// existing user, which is most of them.
    ///
    /// Comparing a stored fingerprint of the read set catches that. Re-requesting is cheap and quiet:
    /// HealthKit presents the sheet ONLY for types that are still undetermined, so a user whose set is
    /// unchanged sees no UI, and a returning user is asked about exactly the new ones. The signature is
    /// stored only on success, so a failed request is retried rather than silently swallowed.
    private func requestNewReadTypesIfNeeded() async {
        // FOREGROUND only. `sync` is also driven by background observer wakes, and asking there would
        // spend the one request we get where no sheet can be presented — if that call reported success
        // without showing anything, the signature would be stored and the user never asked at all.
        guard auth == .authorized,
              UIApplication.shared.applicationState == .active,
              UserDefaults.standard.string(forKey: HealthKitBridge.readTypeSignatureKey)
                  != HealthKitBridge.readTypeSignature
        else { return }
        do {
            try await store.requestAuthorization(toShare: writeTypes, read: readTypes)
            HealthKitBridge.persistReadTypeSignature()
        } catch {
            // Leave the signature unset so the next sync tries again. Not surfaced in `lastError`: the
            // user did not ask for this, and the rest of the sync is unaffected.
        }
    }

    /// Re-request SHARE authorization for write types a previously-granted user has never answered
    /// (currently `.bodyTemperature`, #1278).
    ///
    /// The legacy grant covers only the four nightly vitals + sleep; a type added since is never asked
    /// for on its WRITE side, so it stays `.notDetermined`. We ask again only for types HealthKit can
    /// still present a sheet for — the system re-prompts for `.notDetermined` types only. A type the
    /// user explicitly declined (`.sharingDenied`) is an answered "no" HealthKit will never re-promote
    /// and that the features already respect silently (`writeVitals` guards each type on
    /// `.sharingAuthorized`, skipping a declined one without failing the batch), so it must not keep the
    /// request alive or the UI would show a "Request access" button that can never succeed.
    ///
    /// Runs on every foreground `sync` (and at foreground entry via `StrandiOSApp`). Throttled so an
    /// unanswered type can't re-present the share sheet on every single foreground sync.
    func requestPendingShareTypesIfNeeded() async {
        refreshNeedsWritePermission()
        guard auth == .authorized,
              UIApplication.shared.applicationState == .active,
              lastShareReRequestAt == nil
                  || Date().timeIntervalSince(lastShareReRequestAt!) >= Self.shareReRequestIntervalSeconds
        else { return }
        guard writeTypes.contains(where: { store.authorizationStatus(for: $0) == .notDetermined }) else { return }
        lastShareReRequestAt = Date()
        // Raw request, like the legacy-resume path: a thrown error must NOT reclassify the bridge to
        // `.denied`, which would demote a grant that is already valid for the core types.
        try? await store.requestAuthorization(toShare: writeTypes, read: readTypes)
    }

    /// Request read + write permission. HealthKit never reveals whether *read* was granted, so we
    /// treat a successful request as `.authorized` and let queries return empty if the user declined.
    func requestAuthorization() async {
        guard HKHealthStore.isHealthDataAvailable() else { auth = .unavailable; return }
        // A free-signed build (no `com.apple.developer.healthkit` entitlement) can NEVER reach Health:
        // `requestAuthorization` either throws "Missing application-identifier"/"missing entitlement"
        // or returns without ever presenting the sheet and leaves every type `.notDetermined`. Either
        // way the honest answer is "this build can't use Apple Health directly", NOT "you denied it" —
        // so never fall through to `.denied` (which tells the user to fix it in Settings, where the app
        // can never appear). Detect via the embedded provisioning profile up front (#348).
        guard HealthKitBridge.hasHealthKitEntitlement else { auth = .entitlementMissing; return }
        do {
            try await store.requestAuthorization(toShare: writeTypes, read: readTypes)
            // The entitlement is present (the guard above proved it via the embedded profile, or there's
            // no profile = App Store build), so a successful request means the bridge is usable. We do
            // NOT reclassify to `.entitlementMissing` off the post-request `.notDetermined` heuristic
            // here: on a genuinely-entitled build the user could grant only reads (writes stay
            // `.notDetermined`) or dismiss the share sheet, and that must stay `.authorized` with the
            // normal Settings guidance — never the file-import reroute. The provisioning-profile check is
            // the authoritative signal; the `.notDetermined` fallback only matters when that check can't
            // run, which on iOS means an App Store build that by definition has the entitlement.
            auth = .authorized
            // This grant covered the CURRENT read set, so record it — see `requestNewReadTypesIfNeeded`.
            HealthKitBridge.persistReadTypeSignature()
            refreshNeedsWritePermission()
        } catch {
            // A thrown error here is on a build that carries the entitlement (guarded above), so it's a
            // genuine denial / request failure — keep the normal `.denied` "enable in Settings" path,
            // never the entitlement-missing reroute.
            auth = .denied
        }
        refreshNeedsWritePermission()
        // First successful grant in this process: arm the live HealthKit stream so a watch-only user
        // gets continuous ingestion (new SDNN/RHR/sleep/etc. land within the hour) instead of only on
        // app foreground. Guarded inside enableLiveDelivery on auth == .authorized, so the .denied path
        // above is a no-op.
        enableLiveDelivery()
    }

    /// Resume a prior grant on launch without re-prompting. `auth` is a fresh `.unknown` every
    /// process (the bridge isn't persisted), so a user who already enabled Apple Health would
    /// otherwise have to re-tap "Enable" each session before the scenePhase sync runs. HealthKit
    /// never reveals *read* status, but *write*/share status is observable — if the user already
    /// authorized all of our write types, treat the bridge as `.authorized`. This only reads
    /// status, so no system permission sheet is shown.
    func refreshAuthIfPreviouslyGranted() {
        guard auth == .unknown, HKHealthStore.isHealthDataAvailable() else { return }
        // Share authorization is per type. Resume when at least one write type is granted so a person
        // who intentionally declined (for example) workouts still gets sleep/vitals exported after a
        // relaunch. Requiring every legacy type made partial grants look wholly disconnected.
        let granted = writeTypes.contains { store.authorizationStatus(for: $0) == .sharingAuthorized }
        if granted {
            auth = .authorized
            refreshNeedsWritePermission()
            // A returning user who already granted access should get the live stream re-armed for this
            // process. enableLiveDelivery is idempotent (HealthKit dedups observers + background
            // delivery per type), so calling it here as well as after a fresh requestAuthorization is safe.
            enableLiveDelivery()
            // Foreground syncs re-request any write type a legacy grant left `.notDetermined`
            // (`.bodyTemperature`, #1278) via `requestPendingShareTypesIfNeeded` — it is throttled and
            // foreground-gated at the `sync()` funnel, so it is not re-prompted from here (this resume
            // runs in backgrounded post-offload processes too, where no sheet can be presented).
        }
    }

    // MARK: - Live delivery (continuous ingestion)

    /// The scored read types we want a live observer + hourly background delivery on. This is the
    /// subset of `quantityReadIds` (plus sleep) that actually feeds Charge/Rest/Effort/Fitness Age, so
    /// a watch-only user's numbers refresh on their own rather than only when the app is foregrounded.
    /// We deliberately do NOT observe the body-composition reads (weight/BMI/etc.) — those don't move a
    /// score and a manual weigh-in shouldn't wake the app every hour.
    private static let liveQuantityIds: [HKQuantityTypeIdentifier] = [
        .heartRateVariabilitySDNN, .restingHeartRate, .activeEnergyBurned, .heartRate, .vo2Max
    ]

    /// Long-lived observer queries, retained so HealthKit doesn't tear them down. Keyed by the sample
    /// type's identifier so a second `enableLiveDelivery()` call replaces rather than duplicates.
    private var observerQueries: [String: HKObserverQuery] = [:]

    /// Register one `HKObserverQuery` per scored read type and turn on hourly background delivery, so
    /// new Apple Watch data is ingested continuously. Each observer's update handler runs an anchored
    /// delta sync of just the affected window and then calls HealthKit's completion handler (required —
    /// HealthKit stops delivering to an observer that never acknowledges). Idempotent and guarded behind
    /// `auth == .authorized`; safe to call from several entry points.
    ///
    /// The observer predicate is `notNoopAuthored`: the observer must react only to samples OTHER apps
    /// (the Apple Watch, gym apps, …) add. `writeBack` deletes-and-re-saves NOOP's own samples every
    /// sync, and an unfiltered observer would wake on every one of those writes and drive an
    /// observer → sync → write-back → observer feedback loop in the foreground.
    func enableLiveDelivery() {
        guard auth == .authorized, HKHealthStore.isHealthDataAvailable() else { return }

        var types: [HKSampleType] = []
        for id in HealthKitBridge.liveQuantityIds {
            if let t = HKObjectType.quantityType(forIdentifier: id) { types.append(t) }
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.append(sleep) }

        for type in types {
            let key = type.identifier
            // Tear down a prior observer for this type before re-registering, so a re-arm (e.g. a
            // returning user hitting both requestAuthorization and refreshAuthIfPreviouslyGranted) can
            // never leave two live observers fighting over the same completion handler.
            if let existing = observerQueries[key] {
                store.stop(existing)
                observerQueries[key] = nil
            }
            let observer = HKObserverQuery(sampleType: type, predicate: Self.notNoopAuthored) { [weak self] _, completion, _ in
                // HealthKit invokes this on a background queue. Hop to the main actor (the bridge is
                // @MainActor and `sync` mutates published state), run the incremental catch-up, then
                // ALWAYS call completion so HealthKit keeps delivering. We don't tie completion to sync
                // success: a transient store error shouldn't make HealthKit think we never handled the
                // update and back off — the next foreground catch-up will reconcile.
                guard let self else { completion(); return }
                Task { @MainActor in
                    await self.syncFromObserver(type: type)
                    completion()
                }
            }
            store.execute(observer)
            observerQueries[key] = observer

            // Hourly is the finest cadence HealthKit honours for most types and is plenty for daily
            // aggregate scores. Failure here is non-fatal: the foreground catch-up still backfills.
            store.enableBackgroundDelivery(for: type, frequency: .hourly) { _, _ in }
        }
    }

    /// Foreground catch-up. Call on app-active so anything background delivery missed (the system can
    /// throttle or skip wakes) is backfilled. A short window is enough because live delivery keeps the
    /// recent days current; 7 covers a weekend of missed wakes. Exposed for the existing scenePhase
    /// hook in `StrandiOSApp` to call — no other file is edited.
    func foregroundCatchUp() async {
        await sync(days: 7)
    }

    /// Drive an incremental sync off an observer wake. We use an `HKAnchoredObjectQuery` per type to
    /// learn the span of days touched since we last looked (persisting the anchor so the same samples
    /// aren't walked twice and nothing between wakes is missed), then re-aggregate just that day window
    /// via the existing `sync(days:)` path. Re-aggregating the window (rather than the deltas alone)
    /// keeps every per-day average correct and idempotent — `sync` upserts are keyed by day.
    private func syncFromObserver(type: HKSampleType) async {
        guard auth == .authorized else { return }
        // An observer wake is per-change, and a connected Apple Watch streams heart rate / HRV from a
        // few seconds to a minute apart — so an unfiltered pass here ran the full read + re-aggregate +
        // write on every single wake and bumped `lastSync` each time (the "last synced" counter never
        // left ~2 s while the Sync page was up). Coalesce while foregrounded: at most one observer-driven
        // pass per `observerSyncMinIntervalSeconds`. Nothing is lost — `sync(days:)` re-aggregates the
        // whole touched window from base samples, so a coalesced-away wake is caught by the next allowed
        // run (or the scenePhase-active pass), and a skipped wake does not touch the anchor, so a later
        // run re-reads the full untouched range. Background wakes (the point of live delivery) never
        // throttle.
        if UIApplication.shared.applicationState == .active,
           let last = lastObserverSyncAt,
           Date().timeIntervalSince(last) < Self.observerSyncMinIntervalSeconds {
            return
        }
        lastObserverSyncAt = Date()
        let (touched, newAnchor) = await fetchTouchedDayWindow(type: type)
        // No new samples since the last anchor (a spurious wake): nothing to ingest, so advancing the
        // anchor now loses nothing and skips a redundant re-query next wake.
        guard let touched else {
            if let newAnchor { persistAnchor(newAnchor, for: type) }
            return
        }
        let cal = Calendar.current
        let daysBack = cal.dateComponents([.day], from: cal.startOfDay(for: touched),
                                          to: cal.startOfDay(for: Date())).day ?? 0
        // Clamp to a sane window: at least today, and never re-walk more than a month from one wake.
        let window = max(1, min(31, daysBack + 1))
        // Advance the anchor ONLY after the ingestion commits (@bhelm). If sync() bails (another sync holds
        // `syncing`, or the store is unavailable), the anchor stays put so the next wake re-fetches this
        // window and re-ingests — sync re-reads aggregates, so the replay is idempotent.
        if await sync(days: window), let newAnchor {
            persistAnchor(newAnchor, for: type)
        }
    }

    /// Advance this type's stored anchor over any new samples and return the OLDEST sample date seen,
    /// or nil when there were no new samples. Anchors are persisted in UserDefaults per type so live
    /// deltas are neither re-ingested nor missed across launches. We don't consume the samples here —
    /// `sync(days:)` re-reads the aggregate for the affected window — the anchor's only job is to tell
    /// us how far back the change reached.
    private func fetchTouchedDayWindow(type: HKSampleType) async -> (oldest: Date?, newAnchor: HKQueryAnchor?) {
        let key = HealthKitBridge.anchorDefaultsKey(for: type)
        let priorAnchor: HKQueryAnchor? = {
            guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
            return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
        }()

        return await withCheckedContinuation { (cont: CheckedContinuation<(Date?, HKQueryAnchor?), Never>) in
            // HKAnchoredObjectQuery is LONG-RUNNING: after the initial delivery, HealthKit keeps it
            // registered and re-invokes this handler on every later batch of matching samples. Two
            // consequences if we just resume and walk away:
            //   1. CRASH: the next foreign write of this type re-fires the handler and resumes the
            //      already-consumed continuation ("SWIFT TASK CONTINUATION MISUSE"). Any other writer
            //      of an observed type (an Apple Watch, a third-party app) triggers it.
            //   2. LEAK: one never-stopped live query accumulates per observer wake per type.
            // So: STOP the query on first delivery and guard the single resume. Stopping inside the
            // results handler is the documented pattern for one-shot anchored reads; the anchor we
            // return is exactly what the initial batch carried, so semantics are unchanged.
            final class ResumeOnce {
                private let lock = NSLock()
                private var fired = false
                func run(_ body: () -> Void) {
                    lock.lock()
                    if fired { lock.unlock(); return }
                    fired = true
                    lock.unlock()
                    body()
                }
            }
            let once = ResumeOnce()
            var queryRef: HKAnchoredObjectQuery?
            let healthStore = store   // local so the nested closures don't need `self.`
            let q = HKAnchoredObjectQuery(
                type: type, predicate: Self.notNoopAuthored,
                anchor: priorAnchor, limit: HKObjectQueryNoLimit
            ) { _, samples, _, newAnchor, _ in
                // Return the advanced anchor but do NOT persist it here: the caller commits it only after
                // the ensuing sync has actually stored the window (@bhelm). Persisting in this callback,
                // before ingestion was known to run, advanced the cursor past samples a later-bailed
                // sync() never stored — silently losing days for the background/watch-only path.
                // Belt-and-suspenders alongside the `notNoopAuthored` predicate: when HealthKit surfaces
                // NOOP's own write-back samples anyway (predicate quirks, or an anchor that does not
                // advance past filtered samples), drop them here so they can never count as "touched"
                // and re-trigger a full sync.
                let foreign = (samples ?? []).filter { $0.source != HKSource.default() }
                let oldest = foreign.map(\.startDate).min()
                once.run {
                    if let queryRef { healthStore.stop(queryRef) }
                    cont.resume(returning: (oldest, newAnchor))
                }
            }
            queryRef = q
            store.execute(q)
        }
    }

    /// Commit a type's advanced HealthKit anchor to UserDefaults. Called only once the sync that consumes
    /// the window has committed (or when there was nothing to ingest), so a bailed sync leaves the prior
    /// anchor in place for the next observer wake to re-fetch. Skips a nil-archive rather than clobber a
    /// good cursor. (@bhelm)
    private func persistAnchor(_ anchor: HKQueryAnchor, for type: HKSampleType) {
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) else { return }
        UserDefaults.standard.set(data, forKey: HealthKitBridge.anchorDefaultsKey(for: type))
    }

    /// UserDefaults key for a type's persisted HealthKit anchor. Namespaced so it can't collide with
    /// other app defaults, and keyed by the stable HK identifier so it survives across launches.
    private static func anchorDefaultsKey(for type: HKSampleType) -> String {
        "hkAnchor.v1.\(type.identifier)"
    }

    // MARK: - Read → store

    /// Pull the last `days` of Apple Health into the on-device store under the `apple-health` source,
    /// then write NOOP's own computed metrics back into Health. Safe to call repeatedly (idempotent
    /// upserts keyed by day).
@discardableResult
    func sync(days: Int = 30) async -> Bool {
        guard auth == .authorized else { return false }
        // Auth asks run FIRST and OUTSIDE the mid-backfill gate below: they never touch the store, so a
        // permission ask must not be deferred behind a long history offload — on foreground the app kicks
        // the offload and calls sync() in parallel, and without this a returning user who was never asked
        // to share a newer write type (e.g. .bodyTemperature, #1278) would never get the sheet at all
        // while `writeVitals` silently drops those samples.
        await requestNewReadTypesIfNeeded()
        await requestPendingShareTypesIfNeeded()
        // #1278: never interleave an Apple Health pass with the strap's own history offload. The
        // scenePhase-active block starts `requestSync(.foreground)` and then calls `sync()` in
        // parallel, so while the band is mid-backfill the store is being hydrated chunk-by-chunk and
        // this read + re-write would race the catch-up (the #1021 write race, from the read side).
        // Defer: the post-backfill trailing refresh still fires the write-back, and the observer /
        // scenePhase / background paths re-run and cover the window.
        // if isStrapBackfilling() { return false }
        guard !syncing else {
            // A full sync includes write-back AND the Health→store read aggregation. Coalesce into a
            // full re-sync after the current owner releases the bridge — marking only the write-back
            // pending here silently dropped this call's READ half (the observer/scenePhase cadence
            // was left to paper over it).
            writeBackPending = true
            syncPending = true
            return false
        }
        syncing = true
        defer { finishHealthPass() }
        guard let store = await repo.storeHandle() else { return false }

        let cal = Calendar.current
        let end = Date()
        guard let start = cal.date(byAdding: .day, value: -days, to: cal.startOfDay(for: end)) else { return false }

        var byDay: [String: DayAgg] = [:]
        func agg(_ day: String) -> DayAgg { byDay[day] ?? DayAgg() }

        // Quantity aggregates per day.
        await collect(.restingHeartRate, unit: HKUnit.count().unitDivided(by: .minute()), start: start, end: end, op: .discreteAverage) { day, v in
            var a = agg(day); a.restingHr = v; byDay[day] = a
        }
        await collect(.heartRate, unit: HKUnit.count().unitDivided(by: .minute()), start: start, end: end, op: .discreteAverage) { day, v in
            var a = agg(day); a.avgHr = v; byDay[day] = a
        }
        await collect(.heartRate, unit: HKUnit.count().unitDivided(by: .minute()), start: start, end: end, op: .discreteMax) { day, v in
            var a = agg(day); a.maxHr = v; byDay[day] = a
        }
        await collect(.heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), start: start, end: end, op: .discreteAverage) { day, v in
            var a = agg(day); a.hrv = v; byDay[day] = a
        }
        await collect(.oxygenSaturation, unit: .percent(), start: start, end: end, op: .discreteAverage) { day, v in
            var a = agg(day); a.spo2 = v * 100; byDay[day] = a   // 0…1 → percent
        }
        await collect(.respiratoryRate, unit: HKUnit.count().unitDivided(by: .minute()), start: start, end: end, op: .discreteAverage) { day, v in
            var a = agg(day); a.respRate = v; byDay[day] = a
        }
        await collect(.stepCount, unit: .count(), start: start, end: end, op: .cumulativeSum) { day, v in
            var a = agg(day); a.steps = v; byDay[day] = a
        }
        await collect(.activeEnergyBurned, unit: .kilocalorie(), start: start, end: end, op: .cumulativeSum) { day, v in
            var a = agg(day); a.activeKcal = v; byDay[day] = a
        }
        await collect(.basalEnergyBurned, unit: .kilocalorie(), start: start, end: end, op: .cumulativeSum) { day, v in
            var a = agg(day); a.basalKcal = v; byDay[day] = a
        }
        await collect(.vo2Max, unit: HKUnit(from: "ml/kg*min"), start: start, end: end, op: .discreteAverage) { day, v in
            var a = agg(day); a.vo2max = v; byDay[day] = a
        }

        // Body composition — READ-ONLY import under the apple-health source (#20). Weight, lean mass
        // and BMI are point-in-time readings, so take the latest-of-day; body-fat reads fine as a
        // daily average. Body-fat HealthKit gives a 0…1 fraction, scaled to percent like spo2 above.
        await collect(.bodyMass, unit: .gramUnit(with: .kilo), start: start, end: end, op: .discreteMostRecent) { day, v in
            var a = agg(day); a.weightKg = v; byDay[day] = a
        }
        await collect(.bodyFatPercentage, unit: .percent(), start: start, end: end, op: .discreteAverage) { day, v in
            var a = agg(day); a.bodyFatPct = v * 100; byDay[day] = a   // 0…1 → percent
        }
        await collect(.leanBodyMass, unit: .gramUnit(with: .kilo), start: start, end: end, op: .discreteMostRecent) { day, v in
            var a = agg(day); a.leanMassKg = v; byDay[day] = a
        }
        await collect(.bodyMassIndex, unit: .count(), start: start, end: end, op: .discreteMostRecent) { day, v in
            var a = agg(day); a.bmi = v; byDay[day] = a
        }

        // Water logged in other apps (#949). A cumulative day SUM, like steps — HealthKit re-adds every
        // sample in the day on each sync, so the figure this produces is a full replacement rather than a
        // delta, which is exactly what `setImportedHydration` wants. `notNoopAuthored` (applied inside
        // `collect`) keeps NOOP's own drinks out, so a tap in NOOP can never come back as an import.
        //
        // The result is KEPT here, unlike every aggregate above: the write below replaces the stored
        // figure, so a failed query must not be mistaken for an authoritative zero and wipe the window.
        let waterReadOk = await collect(.dietaryWater, unit: .literUnit(with: .milli),
                                        start: start, end: end, op: .cumulativeSum) { day, v in
            var a = agg(day); a.waterMl = v; byDay[day] = a
        }

        // Sleep minutes per day (asleep stages summed; attributed to wake day).
        await collectSleep(start: start, end: end) { day, asleepMin, deepMin, remMin, coreMin in
            var a = agg(day)
            a.asleepMin = asleepMin; a.deepMin = deepMin; a.remMin = remMin; a.coreMin = coreMin
            byDay[day] = a
        }

        // Build + upsert the store rows under the apple-health source.
        let appleRows = byDay.map { (day, a) in
            AppleDaily(day: day, steps: a.steps.map { Int($0) },
                       activeKcal: a.activeKcal, basalKcal: a.basalKcal, vo2max: a.vo2max,
                       avgHr: a.avgHr.map { Int($0.rounded()) }, maxHr: a.maxHr.map { Int($0.rounded()) },
                       walkingHr: nil, weightKg: a.weightKg)
        }
        let dmRows = byDay.map { (day, a) in
            DailyMetric(day: day, totalSleepMin: a.asleepMin, efficiency: nil,
                        deepMin: a.deepMin, remMin: a.remMin, lightMin: a.coreMin, disturbances: nil,
                        restingHr: a.restingHr.map { Int($0.rounded()) }, avgHrv: a.hrv,
                        recovery: nil, strain: nil, exerciseCount: nil,
                        spo2Pct: a.spo2, skinTempDevC: nil, respRateBpm: a.respRate,
                        avgSdnn: a.hrv)   // Apple's HRV IS SDNN — mirror it into the SDNN field too
        }
        // Flatten to the generic metricSeries the shared Apple Health screen, the Today apple-health
        // sparklines, and the Metric Explorer read from — repo.series(key:source:"apple-health")
        // queries ONLY metricSeries, so without this every tile/chart renders "—" after a successful
        // sync. Reuse the importer's canonical key mapping so the keys match the macOS path exactly.
        // Body composition (weight/body_fat/lean_mass/bmi) now reads live on iOS (#20) and flows
        // through the same metricPoints keys as the file importer. iOS still doesn't collect
        // awake/in-bed minutes, so those stay nil and emit no points — correct.
        let aggregates = byDay.map { (day, a) in
            AppleDailyAggregate(
                day: day,
                restingHr: a.restingHr,
                hrvSDNN: a.hrv,
                spo2Pct: a.spo2,
                respRate: a.respRate,
                avgHr: a.avgHr,
                maxHr: a.maxHr,
                steps: a.steps,
                activeKcal: a.activeKcal,
                basalKcal: a.basalKcal,
                vo2max: a.vo2max,
                weightKg: a.weightKg,
                bodyFatPct: a.bodyFatPct,
                leanMassKg: a.leanMassKg,
                bmi: a.bmi,
                asleepMin: a.asleepMin,
                deepMin: a.deepMin,
                remMin: a.remMin,
                coreMin: a.coreMin
            )
        }
        let points = AppleHealthAggregator.metricPoints(aggregates)
            .map { MetricPoint(day: $0.day, key: $0.key, value: $0.value) }

        // Workouts the user logged in Apple Health (Apple Watch rings, gym apps, etc.). macOS already
        // imports these from a static Health export and Android reads them from Health Connect; iOS now
        // reads them live on-device too, so the platforms reach parity. ON-DEVICE ONLY: this is a plain
        // HealthKit read of workouts NOOP did NOT author, never any cloud/3rd-party API. (#835)
        let workoutRows = await collectWorkouts(start: start, end: end)

        // Persist all the apple-health rows AND write back, advancing lastSync only when the WHOLE
        // round-trip succeeds. The three read-side upserts used to be swallowed by `try?`, so a failed
        // import (e.g. a disk-full GRDB write) dropped rows yet still cleared lastError and advanced
        // lastSync — a false "success", and the next delta sync skipped the window. (Reimplemented
        // from @vulnix0x4's PR #375.)
        do {
            try await store.upsertAppleDaily(appleRows, deviceId: appleDeviceId)
            try await store.upsertDailyMetrics(dmRows, deviceId: appleDeviceId)
            try await store.upsertMetricSeries(points, deviceId: appleDeviceId)
            if !workoutRows.isEmpty { try await store.upsertWorkouts(workoutRows, deviceId: appleDeviceId) }
            // Imported water (#949) goes to the hydration source, not apple-health, because the hydration
            // screen is what reads it. Every day in the window is written — including the ones with no
            // water at all, as 0 — so deleting a drink in the source app takes it away here on the next
            // sync instead of stranding the old figure. `byDay` only holds days that had SOME metric, so
            // the zero-fill has to come from the date range rather than from its keys.
            //
            // Gated on the hydration toggle, which is opt-in and default OFF: an import must not quietly
            // populate a feature the user has turned off, and skipping it avoids writing a window of rows
            // nothing will read.
            if waterReadOk, UserDefaults.standard.bool(forKey: HydrationStore.enabledKey) {
                var waterByDay: [String: Double] = [:]
                var cursor = cal.startOfDay(for: start)
                while cursor <= end {
                    waterByDay[HealthKitBridge.dayString(cursor)] = 0
                    guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
                    cursor = next
                }
                for (day, a) in byDay { if let ml = a.waterMl { waterByDay[day] = ml } }
                await repo.setImportedHydration(waterByDay)
            }
            // Imported caffeine (#949) — only the last `CaffeineLogStore.retentionHours`, because the
            // store prunes past that on load and the decay estimate is long dead by then. Reading the
            // full 30-day sync window would hand over hundreds of samples for them all to be dropped.
            //
            // The caffeine card is manual-first and shows nothing until something is logged, so unlike
            // hydration there is no separate opt-in toggle to gate on: an empty Health cupboard still
            // leaves the card exactly as quiet as it is today.
            if let caffeineStart = cal.date(byAdding: .hour,
                                            value: -Int(CaffeineLogStore.retentionHours), to: end) {
                // nil means the READ failed; only an actual empty result is allowed to clear the set.
                if let imported = await collectCaffeine(start: caffeineStart, end: end) {
                    CaffeineLogStore.shared.replaceImported(imported)
                }
            }
            // Hourly step counts (v38-apple-step-hour). `appleDaily.steps` above flattens a whole day to
            // one total, so an hour the phone spent dead/on a desk is invisible — the day just reads low.
            // Walk the same window at HOURLY granularity into `appleStepHour` so a UI can show the shape
            // of the day. First run ever (flag unset) widens to 90 days back: HealthKit keeps hourly
            // statistics historically, so this answers PAST days retroactively rather than only from the
            // day it ships; later syncs re-cover the normal start...end window like the daily collectors.
            //
            // Collected HERE (not earlier) so a transient HealthKit error throws into the existing catch
            // below and the backfill flag is never set — a failed first run retries next sync instead of
            // permanently skipping the one-time 90-day widen.
            let hourlyStepsBackfilled = UserDefaults.standard.bool(forKey: Self.hourlyStepsBackfilledKey)
            let hourlyStepsStart: Date = hourlyStepsBackfilled ? start
                : (cal.date(byAdding: .day, value: -90, to: cal.startOfDay(for: end)) ?? start)
            let hourlySteps = try await collectHourlySteps(start: hourlyStepsStart, end: end)
            // Only mark the backfill done once hourly data actually lands. HealthKit returns EMPTY (not
            // an error) when step read-access is denied, and users grant Health scopes incrementally — so
            // gating on non-empty, not merely on no-throw, stops a deny-then-grant sequence from burning
            // the one-time 90-day widen before the user ever authorises steps. A genuinely step-less
            // window just re-scans next sync: cheap, bounded, self-healing.
            if !hourlySteps.isEmpty {
                try await store.upsertAppleStepHours(hourlySteps, deviceId: appleDeviceId)
                if !hourlyStepsBackfilled {
                    UserDefaults.standard.set(true, forKey: Self.hourlyStepsBackfilledKey)
                }
            }
            try await writeBack(whoopStore: store)
            lastError = nil
            return true
        } catch {
            lastError = String(localized: "Apple Health sync failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Write-back only, for when fresh strap data lands (#1021).
    ///
    /// `sync` is the two-way pass and runs on foreground entry, which is the wrong moment: the same
    /// scenePhase block kicks the strap offload, so the write raced the data it was meant to publish and
    /// last night's sleep only reached Health on the NEXT app open. `AppModel.refreshAfterCompletedBackfill`
    /// is the real "new data landed" signal - the same one #980 already publishes the widget from - and it
    /// also fires for a backfill that completes while the app is backgrounded.
    ///
    /// Deliberately not `sync()`: that would re-read 30 days out of Health and re-run the hydration /
    /// caffeine imports on every offload, to write the same rows. The Android twin is the same shape -
    /// `WhoopBleClient` calls `HealthConnectWriter.write` after the backfill, not a full re-sync.
    ///
    /// `lastSync` is left alone: it marks the last full two-way pass, and a write-only run advancing it
    /// would misreport when NOOP last READ from Health.
    ///
    /// Shares the `syncing` flag with `sync()` on purpose: two write-backs must never interleave, because
    /// the vitals dedup deletes our prior samples for a key before saving the fresh batch. A call that
    /// arrives while another pass owns the bridge is coalesced into one final reconciliation rather than
    /// being dropped until the next app open.
    @discardableResult
    func forceWriteBackAfterNewData() async -> Bool {
        refreshAuthIfPreviouslyGranted()
        guard auth == .authorized else { return true }
        guard !syncing else {
            writeBackPending = true
            writeBackPendingForce = true
            return true
        }
        syncing = true
        defer { finishHealthPass() }
        guard let store = await repo.storeHandle() else { return false }
        do {
            try await writeBack(whoopStore: store, days: 30, force: true)
            lastError = nil
            return true
        } catch {
            lastError = String(localized: "Apple Health sync failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func writeBackAfterNewData() async -> Bool {
        // A backfill routinely completes in a process that was never foregrounded (a background offload,
        // or a BLE relaunch) - the case this exists for. `auth` is still `.unknown` there, because the
        // only resume runs on scenePhase == .active, so without this the guard below would silently drop
        // exactly the writes this is meant to deliver. Idempotent, and never prompts: it reads share
        // status, and its re-request for new types is foreground-gated.
        refreshAuthIfPreviouslyGranted()
        // #1278: defer while the strap is mid-offload, so a HISTORY_COMPLETE slice debounced into this
        // call (~2 s later) cannot publish half an offload's aggregates. The trailing post-backfill
        // refresh fires this again 2 s after the LAST slice (backfilling already false), so a deferred
        // write is simply re-run at the natural end of the session — nothing is permanently lost.
        // if isStrapBackfilling() { return true }
        // No authorization is a successful no-op for a background task. The scheduler is cancelled by
        // its app-owned operation after observing this state, so it does not keep waking unnecessarily.
        guard auth == .authorized else { return true }
        guard !syncing else {
            writeBackPending = true
            return true
        }
        // An active strap catch-up can land HISTORY_COMPLETE slices every couple of seconds, each
        // debounced into this call ~2 s later. Honor the same foreground write gate WITHOUT toggling
        // `syncing`: when the 30 s window is closed the write is skipped wholesale, so flipping the
        // spinner here only made the Sync page flash for nothing. Background runs (this path's reason
        // to exist) still pass through.
        if UIApplication.shared.applicationState == .active,
           let last = lastWriteBackAt,
           Date().timeIntervalSince(last) < Self.writeBackMinIntervalSeconds {
            return true
        }
        syncing = true
        defer {
            finishHealthPass()
            // Refresh the permission flag AFTER the pass: a background write-back that followed a
            // grant/revoke change must not leave a stale warning row. (This call used to sit after the
            // do/catch's returns — unreachable dead code.)
            refreshNeedsWritePermission()
        }
        guard let store = await repo.storeHandle() else { return false }
        do {
            try await writeBack(whoopStore: store)
            lastError = nil
            return true
        } catch {
            lastError = String(localized: "Apple Health sync failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Release the single-flight gate and service one coalesced fresh-data signal. Scheduling a new task
    /// (rather than recursing in the defer) guarantees the current pass has fully returned first.
    private func finishHealthPass() {
        syncing = false
        // A coalesced full sync outranks a plain write-back: service it as a real two-way pass.
        if syncPending {
            syncPending = false
            writeBackPending = false
            writeBackPendingForce = false
            Task { _ = await sync(days: 14) }
            return
        }
        guard writeBackPending else { return }
        let wasForce = writeBackPendingForce
        writeBackPending = false
        writeBackPendingForce = false
        Task { _ = await wasForce ? forceWriteBackAfterNewData() : writeBackAfterNewData() }
    }

    // MARK: - Write back (NOOP → Health)

    /// Minimum gap between foreground HealthKit writes. `writeBack` is the SINGLE choke point both auto
    /// paths funnel through: an app-open backfill fires `writeBackAfterNewData()` once per completed
    /// HISTORY_COMPLETE slice (seconds apart during an active catch-up) AND `sync()` re-writes on
    /// observer / scenePhase wakes — so while the app is visible the store was hammered with a full
    /// delete-then-write of the last 14 days every couple of seconds. `writeBack` covers the
    /// trailing-14-day window, so a skipped pass loses nothing: the rows are still in the store and the
    /// next run persists them. Untouched while backgrounded — background windows are precious and rare
    /// (a delivered BGAppRefresh), and the data-protected store is only readable unlocked anyway.
    private var lastWriteBackAt: Date?
    private static let writeBackMinIntervalSeconds: TimeInterval = 30

    /// Foreground floor between observer-driven syncs. A connected Apple Watch streams HR/HRV
    /// continuously, so observer wakes can arrive every few seconds; the full read/re-aggregate only
    /// runs when this floor allows (see `syncFromObserver`).
    private var lastObserverSyncAt: Date?
    private static let observerSyncMinIntervalSeconds: TimeInterval = 60

    /// Last time a foreground sync re-asked for pending share types; nil until the first ask, so the
    /// first foreground sync always prompts while a type is `.notDetermined`.
    private var lastShareReRequestAt: Date?
    /// Floor between foreground share re-requests. HealthKit re-presents the sheet only for types still
    /// `.notDetermined`, so a dismissed sheet retries on the next allowed foreground sync, while a
    /// `.sharingDenied` type is never re-asked at all.
    private static let shareReRequestIntervalSeconds: TimeInterval = 120

    /// Write NOOP's strap-derived data into Apple Health: sleep sessions with full stage segments,
    /// the continuous 1-minute heart-rate stream, strap/manual workouts, and the nightly vitals
    /// (resting HR, HRV, SpO₂, respiratory rate) stamped 30 minutes before that day's wake time.
    ///
    /// Each feature saves independently and guards on ITS OWN type's share status, so one declined
    /// Health checkbox (or a save error) skips that feature without sinking the rest; the first error
    /// is rethrown at the end so `sync` still surfaces it in `lastError` without advancing `lastSync`.
    ///
    /// Dedup model (vitals): each emitted sample carries a deterministic `HKMetadataKeyExternalUUID`
    /// from `noopDeviceId + metric + day`. Before saving, we delete any of *our* prior samples that
    /// carry the same key (scoped to `HKSource.default()` so we never touch another app's data) and
    /// then save the fresh batch. HealthKit assigns a new UUID per save, so the previous strategy
    /// (no metadata, no delete) flooded Health with duplicates on every `sync()`.
    ///
    /// Throws on save failure so the caller can decide whether to advance `lastSync`.
    private func writeBack(whoopStore: WhoopStore, days: Int = 14, force: Bool = false) async throws {
        guard auth == .authorized else { return }
        // Foreground throttle — the single choke point for every HealthKit write. While the app is
        // visible, skip a write if one completed <30 s ago: the app-open / observer / scenePhase paths
        // can otherwise each fire a full delete-then-write in quick succession, every few seconds.
        // Background writes are untouched. `lastWriteBackAt` advances only on a completed flush, so a
        // nil store / failed write never locks out a retry.
        if !force,
           UIApplication.shared.applicationState == .active,
           let last = lastWriteBackAt,
           Date().timeIntervalSince(last) < Self.writeBackMinIntervalSeconds {
            return
        }
        let now = Date()
        guard let fromDate = Calendar.current.date(byAdding: .day, value: -days, to: now) else { return }
        let fromTs = Int(fromDate.timeIntervalSince1970)
        let nowTs = Int(now.timeIntervalSince1970)

        // Sleep sessions drive both the sleep write and the vitals' wake-time stamps: computed
        // sessions (deviceId + "-noop") first, imported rows override on startTs collision — the
        // same source precedence as the dailies union below and IntelligenceEngine's sleep reads.
        let computedSleeps = (try? await whoopStore.sleepSessions(deviceId: computedDeviceId, from: fromTs, to: nowTs, limit: 200)) ?? []
        let importedSleeps = (try? await whoopStore.sleepSessions(deviceId: noopDeviceId, from: fromTs, to: nowTs, limit: 200)) ?? []
        var sleepsByStart: [Int: CachedSleepSession] = [:]
        for s in computedSleeps { sleepsByStart[s.startTs] = s }
        for s in importedSleeps {
            if let existing = sleepsByStart[s.startTs], existing.userEdited { continue }
            sleepsByStart[s.startTs] = s
        }
        let sessions = sleepsByStart.keys.sorted().map { sleepsByStart[$0]! }

        var firstError: Error?
        func attempt(_ op: () async throws -> Void) async {
            do { try await op() } catch { if firstError == nil { firstError = error } }
        }
        await attempt { try await writeVitals(whoopStore: whoopStore, days: days, sessions: sessions) }
        await attempt { try await writeSleep(sessions: sessions) }
        await attempt { try await writeHeartRate(whoopStore: whoopStore, fromTs: fromTs, nowTs: nowTs) }
        await attempt { try await writeStepDerivedActiveEnergy(fromTs: fromTs, nowTs: nowTs) }
        await attempt { try await writeRestingEnergy(fromTs: fromTs, nowTs: nowTs) }
        await attempt { try await writeWorkouts(whoopStore: whoopStore, fromTs: fromTs, toTs: nowTs) }
        if let firstError { throw firstError }
        // Advance the throttle on a completed flush only: a nil store above or a failed write must not
        // lock out the next retry of stale data for 30 s.
        lastWriteBackAt = Date()
        // Single success funnel for every outbound pass (`sync`, the auto write-back, the §3.22 force
        // write): stamp AND persist here so "Last synced" reflects all completed passes and survives
        // relaunch. A throttled skip returns earlier and never stamps.
        let completed = Date()
        lastSync = completed
        UserDefaults.standard.set(completed.timeIntervalSince1970, forKey: Self.lastSyncPersistKey)
    }

    /// The nightly vitals write (the original write-back), stamped 30 minutes BEFORE the day's wake
    /// instant when that day has a sleep session — a real timestamp inside the night the value
    /// describes, anchored just before the arm comes off, instead of a fabricated noon. Keys are
    /// unchanged, so re-stamped samples replace their noon ancestors.
    ///
    /// Resting HR is the one metric NOT written from the shipped daily row: Health receives the
    /// Apple-Watch-style figure (`AppleStyleRestingHR` — lowest sustained 30-min in-bed average of
    /// the strap's raw HR), falling back to the shipped floor only when raw HR can't support it.
    /// See the #RHR comment at the write site for the rationale.
    private func writeVitals(whoopStore: WhoopStore, days: Int, sessions: [CachedSleepSession]) async throws {
        let cal = Calendar.current
        let to = HealthKitBridge.dayString(Date())
        guard let fromDate = cal.date(byAdding: .day, value: -days, to: Date()) else { return }
        let from = HealthKitBridge.dayString(fromDate)

        // day (of wake) → wake instant. Ascending session order means the latest wake of a day wins,
        // matching collectSleep's end-date day attribution.
        var wakeByDay: [String: Date] = [:]
        for s in sessions where s.endTs > s.effectiveStartTs {
            let wake = Date(timeIntervalSince1970: TimeInterval(s.endTs))
            wakeByDay[HealthKitBridge.dayString(wake)] = wake
        }
        // Read NOOP's COMPUTED dailies (deviceId + "-noop"), which is the only place a strap-only
        // user's recovery/HRV/RHR/SpO₂/resp lives, then union with any imported `noopDeviceId` rows so
        // a user who ALSO imported a WHOOP export still gets the imported values. Imported overrides
        // computed per day, matching the dashboard's source precedence.
        //
        // Fork exception (mirrors the sleepsByStart userEdited rule above): a day holding a hand-EDITED
        // night keeps its COMPUTED row — that row is what §3.22's recompute wrote, and letting the
        // imported CSV daily override it would silently discard the correction at Health-write time.
        // Only when a computed row actually exists for the day (the recompute always creates one).
        let editedDays = Set(sessions.filter { $0.userEdited && $0.endTs > $0.effectiveStartTs }
            .map { HealthKitBridge.dayString(Date(timeIntervalSince1970: TimeInterval($0.endTs))) })
        let computed = (try? await whoopStore.dailyMetrics(deviceId: computedDeviceId, from: from, to: to)) ?? []
        let imported = (try? await whoopStore.dailyMetrics(deviceId: noopDeviceId, from: from, to: to)) ?? []
        var byDay: [String: DailyMetric] = [:]
        for r in computed { byDay[r.day] = r }   // computed first
        for r in imported {
            if editedDays.contains(r.day), byDay[r.day] != nil { continue }   // edited night → recomputed row wins
            byDay[r.day] = r   // imported overrides
        }
        let rows = byDay.keys.sorted().map { byDay[$0]! }

        // Dismissed-vitals gate ("remove this reading", durable like a sleep edit): a purged
        // `day|key` token must neither be rewritten by this pass nor left behind in Health. The DB
        // half is already gone (`Repository.purgeVitalCell` + the engine's no-regrow filter); this
        // gate stops the rewrite, and `deleteVitalCellFromHealth` (called by the same Settings action)
        // removes the already-synced sample immediately instead of waiting for this pass.
        let suppressedVitals = DismissedVitals.suppressedSet()
        func isSuppressed(_ day: String, _ key: VitalCellKey) -> Bool {
            suppressedVitals.contains(DismissedVitals.token(day: day, key: key))
        }

        // #1278: the night's wear-gated absolute wrist-temp mean (°C), published by the analytics pass
        // into metricSeries as "skin_temp_mean". Read once for the whole window and indexed by day so the
        // loop below writes `.bodyTemperature` with the same delete-then-write discipline as the other
        // vitals. The deviation (`skinTempDevC`) is NOT exported here:
        // HealthKit's body-temperature type expects an absolute value, and the deviation only exists once
        // the personal baseline seeds (≥4 nights), so the mean is the consistently-available quantity.
        let skinMeanByDay: [String: Double] = Dictionary(
            ((try? await whoopStore.metricSeries(
                deviceId: computedDeviceId, key: "skin_temp_mean", from: from, to: to)) ?? [])
                .map { ($0.day, $0.value) },
            uniquingKeysWith: { a, _ in a })

        struct Candidate { let type: HKQuantityType; let key: String; let sample: HKQuantitySample }
        var candidates: [Candidate] = []
        func add(_ id: HKQuantityTypeIdentifier, _ unit: HKUnit, _ value: Double, _ day: String, _ at: Date) {
            guard let type = HKQuantityType.quantityType(forIdentifier: id),
                  store.authorizationStatus(for: type) == .sharingAuthorized else { return }
            let key = "noop:\(noopDeviceId):\(id.rawValue):\(day)"
            let sample = HKQuantitySample(
                type: type,
                quantity: .init(unit: unit, doubleValue: value),
                start: at, end: at,
                metadata: [HKMetadataKeyExternalUUID: key]
            )
            candidates.append(Candidate(type: type, key: key, sample: sample))
        }

        // #RHR (Apple-style): the resting HR Health receives is the way an Apple Watch would have
        // determined it — correlate the night's raw in-bed HR (the stager's detected spans are the
        // stillness correlate) and report the LOWEST sustained ~30-minute average
        // (`AppleStyleRestingHR`), NOT the WHOOP-style 5-min floor NOOP's `restingHr` carries; the
        // floor is what recovery/strain/charge score from, but it reads lower than a sleeping-HR
        // app and Health's own figure, so writing it to Health mislabels the night. When the raw
        // HR can't support the windowed average (imported-only nights with no raw stream, or too
        // sparse a night), fall back to the shipped floor — never leave a previously-filled ring
        // empty. The same 60-s bucket read as `writeHeartRate` (measured + weak-optical rows, the
        // strap's own stream), attributed to the wake day whose span contains each bucket.
        let fromTs = Int(fromDate.timeIntervalSince1970)
        let toTs = Int(Date().timeIntervalSince1970)
        var bucketsByTs: [Int: HRBucket] = [:]
        for id in repo.importedReadIds {
            for b in (try? await whoopStore.hrBuckets(deviceId: id, from: fromTs,
                                                      to: toTs, bucketSeconds: 60)) ?? [] {
                if bucketsByTs[b.ts] == nil { bucketsByTs[b.ts] = b }
            }
        }
        var spansByDay: [String: [AppleStyleRestingHR.Span]] = [:]
        for s in sessions where s.endTs > s.effectiveStartTs {
            spansByDay[HealthKitBridge.dayString(Date(timeIntervalSince1970: TimeInterval(s.endTs))),
                       default: []].append(.init(start: s.effectiveStartTs, end: s.endTs))
        }
        var hrByDay: [String: [(ts: Int, bpm: Double)]] = [:]
        for b in bucketsByTs.values {
            for (day, spans) in spansByDay where spans.contains(where: { b.ts >= $0.start && b.ts < $0.end }) {
                hrByDay[day, default: []].append((b.ts, b.bpm))
                break
            }
        }

        for row in rows {
            guard let date = HealthKitBridge.date(from: row.day) else { continue }
            let noon = cal.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
            // Stamp the nightly vitals 30 minutes BEFORE the day's wake instant: the sample describes
            // the final stretch of the night, and the strap typically comes off the wrist at wake, so a
            // wake-instant timestamp lands in the gap where measurement ended. The noon fallback (days
            // with no sleep session) is left untouched.
            let at = wakeByDay[row.day]?.addingTimeInterval(-30 * 60) ?? noon
            let appleStyleRhr = hrByDay[row.day].flatMap {
                AppleStyleRestingHR.nightRestingHR(spans: spansByDay[row.day] ?? [], samples: $0)
            }
            if let bpm = appleStyleRhr ?? row.restingHr.map(Double.init),
               !HealthWriteFeature.isDisabled(.restingHeartRate), !isSuppressed(row.day, .restingHr) {
                add(.restingHeartRate, HKUnit.count().unitDivided(by: .minute()), bpm, row.day, at)
            }
            // Export the GENUINE SDNN (v31) when present — the strap's `avgHrv` is RMSSD, which HealthKit
            // has no field for, so writing it under `.heartRateVariabilitySDNN` mislabels it. `avgSdnn` is the
            // 5-min SDNN index, deliberately window-matched to Apple's own short-window SDNN samples so the
            // written values sit consistently in the user's Health SDNN history (a whole-night SD would land
            // 2-3× high). WHOOP rows backfill `avgSdnn` from stored raw R-R on the next re-score; Apple rows'
            // `avgHrv` already IS SDNN. The `avgHrv` fallback fires for those two before re-scoring, and
            // permanently for summary-only sources (Oura) that give RMSSD with no raw R-R to derive SDNN from
            // — HealthKit's single HRV type leaves no better label there.
            if let sdnn = row.avgSdnn ?? row.avgHrv, !HealthWriteFeature.isDisabled(.hrvSdnn),
               !isSuppressed(row.day, .hrv) {
                add(.heartRateVariabilitySDNN, .secondUnit(with: .milli), sdnn, row.day, at)
            }
            if let spo2 = row.spo2Pct, !isSuppressed(row.day, .spo2) {
                add(.oxygenSaturation, .percent(), spo2 / 100, row.day, at)
            }
            if let rr = row.respRateBpm, !HealthWriteFeature.isDisabled(.respiratoryRate),
               !isSuppressed(row.day, .respRate) {
                add(.respiratoryRate, HKUnit.count().unitDivided(by: .minute()), rr, row.day, at)
            }
            if let skinMean = skinMeanByDay[row.day], !HealthWriteFeature.isDisabled(.wristTemp),
               !isSuppressed(row.day, .skinTemp) {
                add(.bodyTemperature, HKUnit.degreeCelsius(), skinMean, row.day, at)
            }
        }
        guard !candidates.isEmpty else { return }

        // Delete any of OUR prior samples that carry the same metadata keys, then write the fresh
        // batch. Scoped to HKSource.default() so we never touch a sample written by another app
        // that happens to use the same external UUID. Delete failures are non-fatal (e.g., nothing
        // to delete on first run) — only the save throws.
        let bySource = HKQuery.predicateForObjects(from: HKSource.default())
        let grouped = Dictionary(grouping: candidates, by: { $0.type })
        for (type, items) in grouped {
            let keys = Array(Set(items.map { $0.key }))
            let byKey = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID,
                                                    allowedValues: keys)
            let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [bySource, byKey])
            _ = try? await self.store.deleteObjects(of: type, predicate: pred)
        }
        try await self.store.save(candidates.map { $0.sample })
    }

    /// Delete OUR Apple Health sample(s) for ONE suppressed vital cell, immediately (the Health half
    /// of `Repository.purgeVitalCell`). Scoped to `HKSource.default()` + our deterministic metadata
    /// key `noop:<deviceId>:<HK id>:<day>` — never touches another app's data. `sleepPerf` has no
    /// Health sample, so it is a no-op that still returns true. No-op when unauthorized / Health
    /// unavailable; delete failures are swallowed (nothing to delete on first run).
    @discardableResult
    func deleteVitalCellFromHealth(day: String, key: VitalCellKey) async -> Bool {
        let ids: [HKQuantityTypeIdentifier] = switch key {
        case .restingHr: [.restingHeartRate]
        case .hrv: [.heartRateVariabilitySDNN]
        case .respRate: [.respiratoryRate]
        case .spo2: [.oxygenSaturation]
        case .skinTemp: [.bodyTemperature]
        case .sleepPerf: []
        }
        guard !ids.isEmpty else { return true }
        guard HKHealthStore.isHealthDataAvailable(), auth == .authorized else { return false }
        let bySource = HKQuery.predicateForObjects(from: HKSource.default())
        var ok = true
        for id in ids {
            guard let type = HKQuantityType.quantityType(forIdentifier: id) else { continue }
            let hkKey = "noop:\(noopDeviceId):\(id.rawValue):\(day)"
            let byKey = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID,
                                                    allowedValues: [hkKey])
            let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [bySource, byKey])
            do {
                try await store.deleteObjects(of: type, predicate: pred)
            } catch {
                ok = false
            }
        }
        return ok
    }

    /// Write each BRIDGED NIGHT (#364) as one `.inBed` sample plus one category sample per stage
    /// segment (`deep → .asleepDeep`, `rem → .asleepREM`, `light → .asleepCore`, `wake → .awake`) —
    /// the same shape Oura and Apple Watch write, so Health renders the full hypnogram. A night the
    /// detector split on a brief mid-night wake exports as ONE entry whose gap is an explicit
    /// `.awake` segment (grouped by `SleepStageTotals.bridgedNightGroups`, the SAME bridge the daily
    /// totals score with, #561); naps never bridge and stay their own entries. Fragments whose
    /// `stagesJSON` carries no timing (the legacy aggregate-minutes shapes) get one honest
    /// `.asleepUnspecified` block instead of fabricated stage placement.
    ///
    /// Dedup: every sample of a night carries `HKMetadataKeyExternalUUID =
    /// noop:<deviceId>:sleep:<startTs>` keyed by the group's EARLIEST fragment's immutable detected
    /// onset (a user edit moves the span, never the key). The delete predicate carries EVERY
    /// fragment's key, so a night previously written as two entries fully clears when it becomes
    /// one; delete-then-write scoped to our own `HKSource`, like the vitals.
    private func writeSleep(sessions: [CachedSleepSession]) async throws {
        guard !HealthWriteFeature.isDisabled(.sleep) else { return }   // Settings › Apple Health gate
        guard let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis),
              store.authorizationStatus(for: type) == .sharingAuthorized else { return }
        let blocks = sessions.map { SleepStageTotals.NightBlock(start: $0.effectiveStartTs, end: $0.endTs) }
        let groups = SleepStageTotals.bridgedNightGroups(blocks, offsetSec: TimeZone.current.secondsFromGMT())
            .map { g in
                g.indices.map { i -> HealthWriteback.SleepFragment in
                    let s = sessions[i]
                    return .init(startTs: s.startTs, effectiveStartTs: s.effectiveStartTs,
                                 endTs: s.endTs, stagesJSON: s.stagesJSON)
                }
            }
        var samples: [HKCategorySample] = []
        var keys: [String] = []
        for entry in HealthWriteback.mergedSleepPlan(groups: groups) {
            let key = "noop:\(noopDeviceId):sleep:\(entry.keyStartTs)"
            let meta = [HKMetadataKeyExternalUUID: key]
            keys.append(contentsOf: entry.allKeyStartTs.map { "noop:\(noopDeviceId):sleep:\($0)" })
            samples.append(HKCategorySample(type: type, value: HKCategoryValueSleepAnalysis.inBed.rawValue,
                                            start: Date(timeIntervalSince1970: TimeInterval(entry.spanStart)),
                                            end: Date(timeIntervalSince1970: TimeInterval(entry.spanEnd)),
                                            metadata: meta))
            for seg in entry.intervals {
                let value: HKCategoryValueSleepAnalysis
                switch seg.kind {
                case .awake:       value = .awake
                case .light:       value = .asleepCore
                case .deep:        value = .asleepDeep
                case .rem:         value = .asleepREM
                case .unspecified: value = .asleepUnspecified
                }
                samples.append(HKCategorySample(
                    type: type, value: value.rawValue,
                    start: Date(timeIntervalSince1970: TimeInterval(seg.start)),
                    end: Date(timeIntervalSince1970: TimeInterval(seg.end)),
                    metadata: meta))
            }
        }
        guard !samples.isEmpty else { return }
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: keys),
        ])
        _ = try? await store.deleteObjects(of: type, predicate: pred)
        try await store.save(samples)
    }

    /// UserDefaults key for the HR write cursor (the newest bucket ts we've written). Per-strap so a
    /// device switch restarts the backfill for the new strap instead of resuming mid-stream.
    private var hrWriteCursorKey: String { "hkHRWriteCursor.v1.\(noopDeviceId)" }

    /// Write the strap's continuous heart rate as 1-minute mean samples — the same `hrBuckets` SQL
    /// the charts read (measured-first, PPG fallback), so Health sees exactly what NOOP plots. Raw
    /// ~1 Hz is deliberately downsampled: a fully-worn day is ~86k samples, which bloats the Health
    /// store; 1/min matches Apple Watch's background cadence.
    ///
    /// Dedup: forward-only cursor plus a 48 h rewrite window. Each run deletes OUR OWN prior HR
    /// samples in `[windowStart, now]` (source-scoped, date-range predicate — far cheaper than per-
    /// sample external-UUID keys at this volume) and rewrites the window, so a strap offload that
    /// backfills a recent night reconciles. Offloads older than 48 h behind the cursor are missed
    /// until the cursor is cleared — accepted trade-off for not re-walking 14 days every sync.
    private func writeHeartRate(whoopStore: WhoopStore, fromTs: Int, nowTs: Int) async throws {
        // Gate BEFORE the cursor is read or advanced: a disabled stretch must not consume the write
        // window, so re-enabling backfills the gap instead of leaving a permanent hole in the stream.
        guard !HealthWriteFeature.isDisabled(.heartRate) else { return }   // Settings › Apple Health gate
        guard let type = HKQuantityType.quantityType(forIdentifier: .heartRate),
              store.authorizationStatus(for: type) == .sharingAuthorized else { return }
        let cursor = UserDefaults.standard.integer(forKey: hrWriteCursorKey)
        let windowStart = cursor > 0 ? max(fromTs, cursor - 48 * 3600) : fromTs
        var byStart: [Int: HRBucket] = [:]
        for id in repo.importedReadIds {
            for b in (try? await whoopStore.hrBuckets(deviceId: id, from: windowStart,
                                                      to: nowTs, bucketSeconds: 60)) ?? [] where byStart[b.ts] == nil {
                byStart[b.ts] = b
            }
        }
        let buckets = byStart.values.sorted { $0.ts < $1.ts }
        guard !buckets.isEmpty else { return }

        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForSamples(withStart: Date(timeIntervalSince1970: TimeInterval(windowStart)),
                                        end: Date(timeIntervalSince1970: TimeInterval(nowTs) + 60),
                                        options: []),
        ])
        _ = try? await store.deleteObjects(of: type, predicate: pred)

        let unit = HKUnit.count().unitDivided(by: .minute())
        var samples: [HKQuantitySample] = []
        samples.reserveCapacity(buckets.count)
        for b in buckets {
            let start = Date(timeIntervalSince1970: TimeInterval(b.ts))
            // Span the bucket, clamped so a bucket at the window edge can't end in the future
            // (HealthKit rejects future-dated samples).
            let end = Date(timeIntervalSince1970: TimeInterval(min(b.ts + 60, nowTs)))
            samples.append(HKQuantitySample(type: type,
                                            quantity: .init(unit: unit, doubleValue: b.bpm),
                                            start: start, end: max(start, end)))
        }
        // First run backfills ~20k samples (14 d × 1440/day); chunk the saves so no single HealthKit
        // transaction is oversized. Cursor only advances past what actually saved.
        var lastSaved = cursor
        var pending = samples[...]
        var pendingTs = buckets.map(\.ts)[...]
        while !pending.isEmpty {
            let chunk = Array(pending.prefix(5000))
            let chunkTs = Array(pendingTs.prefix(5000))
            pending = pending.dropFirst(chunk.count)
            pendingTs = pendingTs.dropFirst(chunk.count)
            try await store.save(chunk)
            lastSaved = max(lastSaved, chunkTs.last ?? lastSaved)
            UserDefaults.standard.set(lastSaved, forKey: hrWriteCursorKey)
        }
    }

    /// Write strap-detected and manual workouts into Health via `HKWorkoutBuilder`, with an
    /// `activeEnergyBurned` sample when the row has energy and a distance sample for distance
    /// sports. Workouts whose source is `apple-health` are EXCLUDED — those were imported FROM
    /// Health, and writing them back would duplicate the user's own Apple Watch/gym-app workouts.
    ///
    /// Dedup: `HKMetadataKeyExternalUUID = noop:<deviceId>:workout:<startTs>` in the workout
    /// metadata; delete-then-write scoped to our own source, like sleep and the vitals.
    private func writeWorkouts(whoopStore: WhoopStore, fromTs: Int, toTs: Int) async throws {
        guard store.authorizationStatus(for: .workoutType()) == .sharingAuthorized else { return }
        let mine = (try? await whoopStore.workouts(deviceId: noopDeviceId, from: fromTs, to: toTs, limit: 500)) ?? []
        let computed = (try? await whoopStore.workouts(deviceId: computedDeviceId, from: fromTs, to: toTs, limit: 500)) ?? []
        var byKey: [String: WorkoutRow] = [:]
        for w in computed + mine where w.source != HealthKitBridge.appleWorkoutSource {
            byKey["\(w.startTs):\(w.sport)"] = w
        }
        let rows = byKey.values.sorted { $0.startTs < $1.startTs }
        guard !rows.isEmpty else { return }

        func key(_ row: WorkoutRow) -> String { "noop:\(noopDeviceId):workout:\(row.startTs)" }
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID,
                                        allowedValues: rows.map(key)),
        ])
        _ = try? await store.deleteObjects(of: .workoutType(), predicate: pred)

        for row in rows {
            let start = Date(timeIntervalSince1970: TimeInterval(row.startTs))
            let end = Date(timeIntervalSince1970: TimeInterval(row.endTs))
            guard end > start else { continue }
            let config = HKWorkoutConfiguration()
            config.activityType = Self.activityType(forSport: row.sport)
            let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: .local())
            do {
                try await builder.beginCollection(at: start)
                try await builder.addMetadata([HKMetadataKeyExternalUUID: key(row)])
                var extras: [HKSample] = []
                if let kcal = row.energyKcal, kcal > 0,
                   let t = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned),
                   store.authorizationStatus(for: t) == .sharingAuthorized {
                    extras.append(HKQuantitySample(type: t, quantity: .init(unit: .kilocalorie(), doubleValue: kcal),
                                                   start: start, end: end))
                }
                if let meters = row.distanceM, meters > 0,
                   let id = Self.distanceTypeId(forSport: row.sport),
                   let t = HKQuantityType.quantityType(forIdentifier: id),
                   store.authorizationStatus(for: t) == .sharingAuthorized {
                    extras.append(HKQuantitySample(type: t, quantity: .init(unit: .meter(), doubleValue: meters),
                                                   start: start, end: end))
                }
                if !extras.isEmpty { try await builder.addSamples(extras) }
                try await builder.endCollection(at: end)
                _ = try await builder.finishWorkout()
            } catch {
                builder.discardWorkout()
                throw error
            }
        }
    }

    /// Minimum foreign (non-NOOP) active energy a day must already report for the gap-fill to be
    /// skipped (kcal). Apple Health without an Apple Watch or other fitness tracker records
    /// essentially zero; genuine exercise energy sits well above this. `collect` reads it with the
    /// `notNoopAuthored` predicate, so NOOP's own step-derived (and workout) energy never counts
    /// here — a re-run never gates itself off.
    private static let activeEnergyGapFillFloorKcal: Double = 25.0
    /// The smallest step-derived estimate worth writing (kcal). A near-sedentary day stays empty in
    /// Health rather than stuffing the Move ring with a noisy sub-10 kcal figure.
    private static let activeEnergyMinWriteKcal: Double = 10.0

    /// GAP-FILL a day's Apple Health active energy from its own step count.
    ///
    /// A watch-free iPhone reports almost no `activeEnergyBurned` — the iPhone's Motion & Fitness
    /// step data is there, but the Move ring stays ~empty without an Apple Watch exercising it.
    /// For each civil day in the window whose FOREIGN active energy is below
    /// `activeEnergyGapFillFloorKcal`, award a distance-based estimate derived from that day's OWN
    /// Health step total, scaled by body mass (~0.0005 kcal/step/kg — the "10k steps ≈ 350 kcal
    /// for 70 kg" figure). A day that already reports energy (an Apple Watch walked/ran it, or a gym
    /// app logged it) is SKIPPED, so NOOP's estimate can never double-count or overwrite real,
    /// HR-derived exercise energy.
    ///
    /// The estimate intentionally uses Health's own `stepCount` (not the strap's motion-tick
    /// estimate): this is a Health→Health reconciliation, works even when the strap is off-wrist,
    /// and reflects exactly what Health itself would credit a day's walking.
    ///
    /// Dedup: one sample per civil day, `HKMetadataKeyExternalUUID =
    /// noop:<noopDeviceId>:active_kcal_steps:<day>`, delete-then-write scoped to our own source —
    /// the vitals discipline. The sample spans the full local civil day (today clamped to now, never
    /// future-dated) so Health sums it into that day's Move ring as one cumulative batch. Re-running
    /// a pass recomputes the same keys, and today's partial total heals as the day fills.
    ///
    /// Estimates are APPROXIMATE (walking-equivalent; not laboratory calorimetry or cloud/clinical
    /// parity). Written only as a gap-fill, so the honest label is "estimated from your step count".
    private func writeStepDerivedActiveEnergy(fromTs: Int, nowTs: Int) async throws {
        guard !HealthWriteFeature.isDisabled(.stepActiveKcal) else { return }   // Settings › Apple Health gate
        guard let type = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned),
              store.authorizationStatus(for: type) == .sharingAuthorized else { return }
        let now = Date()
        guard let start = Calendar.current.date(
            byAdding: .day, value: -1,
            to: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(fromTs)))
        ) else { return }

        // Window reads through the shared day-bucketed `collect` (foreign sources only).
        var stepsByDay: [String: Double] = [:]
        let stepsOk = await collect(.stepCount, unit: .count(), start: start, end: now, op: .cumulativeSum) {
            stepsByDay[$0] = $1
        }
        var energyByDay: [String: Double] = [:]
        let energyOk = await collect(.activeEnergyBurned, unit: .kilocalorie(), start: start, end: now, op: .cumulativeSum) {
            energyByDay[$0] = $1
        }
        var massByDay: [String: Double] = [:]
        let massOk = await collect(.bodyMass, unit: .gramUnit(with: .kilo), start: start, end: now, op: .discreteMostRecent) {
            massByDay[$0] = $1
        }
        // A FAILED read must not be mistaken for "no energy / no steps": that would let NOOP write
        // over genuine watch data or fabricate calories after a broken query. Bail the whole pass.
        guard stepsOk, energyOk else { return }
        // Latest-of-day body mass across the window (most recent civil day wins); 70 kg when the
        // user keeps no weight in Health — the same fallback the profile-default HR estimators use.
        let bodyMassKg = massByDay.keys.sorted().last.flatMap { massByDay[$0] } ?? 70.0

        var candidates: [HKQuantitySample] = []
        var keys: [String] = []
        for day in Set(stepsByDay.keys).union(energyByDay.keys).sorted() {
            let existing = energyByDay[day] ?? 0
            guard existing < Self.activeEnergyGapFillFloorKcal,
                  let dayStart = HealthKitBridge.date(from: day) else { continue }
            let steps = Int(stepsByDay[day] ?? 0)
            let kcal = Calories.estimateDayActiveKcalFromSteps(steps, bodyMassKg: bodyMassKg)
            guard kcal >= Self.activeEnergyMinWriteKcal else { continue }
            let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? now
            let end = min(dayEnd, now)   // today: span [midnight, now], never future-dated
            guard end > dayStart else { continue }
            let key = "noop:\(noopDeviceId):active_kcal_steps:\(day)"
            candidates.append(HKQuantitySample(
                type: type,
                quantity: .init(unit: .kilocalorie(), doubleValue: kcal),
                start: dayStart, end: end,
                metadata: [HKMetadataKeyExternalUUID: key]))
            keys.append(key)
        }
        guard !candidates.isEmpty else { return }

        // Delete-then-write, scoped to our own source — the vitals/energy discipline.
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: keys),
        ])
        _ = try? await self.store.deleteObjects(of: type, predicate: pred)
        try await self.store.save(candidates)
    }

    /// FILL a day's Apple Health resting energy (basal energy burned) from the anthropometric
    /// BMR estimate.
    ///
    /// A watch-free iPhone reports almost no `basalEnergyBurned` — the Resting Energy ring stays
    /// empty without an Apple Watch (or other tracker) writing it. Every civil day in the window
    /// receives the revised Harris–Benedict BMR × 24 h for the profile
    /// (`Calories.estimateDayRestingKcal`). Body mass is Health's own latest-of-day reading across
    /// the window (the 70 kg fallback the step-derived estimate uses); height is Health's latest
    /// sample, age and biological sex come from Health characteristics (170.0 cm / 30 y / nonbinary
    /// fall back only when Health has nothing — the `UserProfile` defaults an iOS user without any
    /// body data carries).
    ///
    /// Deliberately unconditional: the Health app resolves overlapping cumulative samples by source
    /// precedence (Apple Watch/built-in estimates outrank a third-party app for the daily total), so
    /// a day a device actually measured is governed by that source in Health's aggregate no matter
    /// what lives alongside it — and a day with only Apple's opaque in-app estimate is invisible to
    /// HealthKit queries, so no read-side gate could ever see it. Writing every day is what reliably
    /// fills the ring a watch-free user sees as empty.
    ///
    /// Dedup: one sample per civil day, `HKMetadataKeyExternalUUID =
    /// noop:<noopDeviceId>:resting_kcal:<day>`, delete-then-write scoped to our own source — the
    /// vitals/energy discipline. The sample spans the full local civil day (today clamped to now,
    /// never future-dated) so Health sums it into that day's Resting Energy ring as one cumulative
    /// batch; re-running a pass recomputes the same keys.
    ///
    /// The estimate is APPROXIMATE (anthropometric; not laboratory calorimetry or cloud/clinical
    /// parity). Written only as a gap-fill, so the honest label is "estimated from your body
    /// measurements".
    private func writeRestingEnergy(fromTs: Int, nowTs: Int) async throws {
        guard !HealthWriteFeature.isDisabled(.bmrRestingKcal) else { return }   // Settings › Apple Health gate
        guard let type = HKQuantityType.quantityType(forIdentifier: .basalEnergyBurned),
              store.authorizationStatus(for: type) == .sharingAuthorized else { return }
        let now = Date()
        guard let start = Calendar.current.date(
            byAdding: .day, value: -1,
            to: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(fromTs)))
        ) else { return }

        var massByDay: [String: Double] = [:]
        let massOk = await collect(.bodyMass, unit: .gramUnit(with: .kilo), start: start, end: now, op: .discreteMostRecent) {
            massByDay[$0] = $1
        }
        // A FAILED read must not be mistaken for "no body mass": that would estimate against an
        // arbitrary default after a broken query. Bail the whole pass.
        guard massOk else { return }
        // Latest-of-day body mass across the window (most recent civil day wins); 70 kg when the
        // user keeps no weight in Health — the same fallback the step-derived and HR estimators use.
        let bodyMassKg = massByDay.keys.sorted().last.flatMap { massByDay[$0] } ?? 70.0

        // Height from Health (latest sample), like body mass — defaults only when absent. Age and
        // biological sex are Health characteristics read directly: the app has no profile store on
        // iOS, and estimating against the `UserProfile` defaults (30 y, nonbinary) systematically
        // under- (younger males) or over- (older females) counts the BMR.
        var heightByDay: [String: Double] = [:]
        let heightOk = await collect(.height, unit: HKUnit(from: "cm"), start: start, end: now, op: .discreteMostRecent) {
            heightByDay[$0] = $1
        }
        let heightCm = heightOk ? heightByDay.keys.sorted().last.flatMap { heightByDay[$0] } : nil
        let dob = (try? store.dateOfBirthComponents())?.date
        let age = dob.flatMap {
            Calendar.current.dateComponents([.year], from: $0, to: now).year.map { Double($0) }
        }
        let sex: String
        switch (try? store.biologicalSex())?.biologicalSex {
        case .male:   sex = "male"
        case .female: sex = "female"
        default:      sex = "nonbinary"
        }
        let profile = UserProfile(weightKg: bodyMassKg, heightCm: heightCm ?? 170.0,
                                  age: age ?? 30.0, sex: sex)

        var candidates: [HKQuantitySample] = []
        var allKeys: [String] = []
        var dayStart = start
        while dayStart <= now {
            let day = HealthKitBridge.dayString(dayStart)
            let key = "noop:\(noopDeviceId):resting_kcal:\(day)"
            allKeys.append(key)
            let kcal = Calories.estimateDayRestingKcal(profile: profile)
            let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? now
            let end = min(dayEnd, now)   // today: span [midnight, now], never future-dated
            if end > dayStart {
                candidates.append(HKQuantitySample(
                    type: type,
                    quantity: .init(unit: .kilocalorie(), doubleValue: kcal),
                    start: dayStart, end: end,
                    metadata: [HKMetadataKeyExternalUUID: key]))
            }
            guard let next = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) else { break }
            dayStart = next
        }

        // Delete OUR OWN samples for every window day, then save the fresh batch — the vitals/
        // energy discipline, so a re-run never piles duplicate rows for the same day.
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: allKeys),
        ])
        _ = try? await self.store.deleteObjects(of: type, predicate: pred)
        guard !candidates.isEmpty else { return }
        try await self.store.save(candidates)
    }

    /// Reverse of `sportName`: NOOP's sport label → the `HKWorkoutActivityType` written to Health.
    /// Labels the forward map collapses (e.g. boxing/kickboxing → "Boxing") reverse to the first
    /// member; unknown labels fall back to `.other`, never dropped.
    private static func activityType(forSport sport: String) -> HKWorkoutActivityType {
        if sport == LiftingImporter.sport { return .traditionalStrengthTraining }
        switch sport.lowercased() {
        case "running":       return .running
        case "walking":       return .walking
        case "hiking":        return .hiking
        case "cycling":       return .cycling
        case "hiit":          return .highIntensityIntervalTraining
        case "core training": return .coreTraining
        case "yoga":          return .yoga
        case "pilates":       return .pilates
        case "rowing":        return .rowing
        case "elliptical":    return .elliptical
        case "stairs":        return .stairClimbing
        case "jump rope":     return .jumpRope
        case "boxing":        return .boxing
        case "basketball":    return .basketball
        case "soccer":        return .soccer
        case "football":      return .americanFootball
        case "baseball":      return .baseball
        case "badminton":     return .badminton
        case "tennis":        return .tennis
        case "table tennis":  return .tableTennis
        case "volleyball":    return .volleyball
        case "squash":        return .squash
        case "martial arts":  return .martialArts
        case "dancing":       return .dance
        case "golf":          return .golf
        case "climbing":      return .climbing
        case "skiing":        return .downhillSkiing
        case "snowboarding":  return .snowboarding
        case "swimming":      return .swimming
        case "surfing":       return .surfingSports
        case "paddling":      return .paddleSports
        default:              return .other
        }
    }

    /// Which distance quantity a sport's `distanceM` maps to; nil for sports whose Health distance
    /// type NOOP doesn't request share access for (e.g. swimming).
    private static func distanceTypeId(forSport sport: String) -> HKQuantityTypeIdentifier? {
        switch sport.lowercased() {
        case "running", "walking", "hiking": return .distanceWalkingRunning
        case "cycling":                      return .distanceCycling
        default:                             return nil
        }
    }

    private struct DayAgg {
        var restingHr: Double?; var avgHr: Double?; var maxHr: Double?; var hrv: Double?
        var spo2: Double?; var respRate: Double?; var steps: Double?
        var activeKcal: Double?; var basalKcal: Double?; var vo2max: Double?
        var weightKg: Double?; var bodyFatPct: Double?; var leanMassKg: Double?; var bmi: Double?
        var asleepMin: Double?; var deepMin: Double?; var remMin: Double?; var coreMin: Double?
        var waterMl: Double?
    }

    /// Excludes NOOP's own write-back samples from reads, so the two-way sync never reads its own
    /// output back in as "apple-health" data — which would make the strap and "Apple Health" plot the
    /// same line for a strap-only user, and bias the apple-health average for someone who also has a
    /// watch. `HKSource.default()` is this app's own source. (Reimplemented from @vulnix0x4's PR #375.)
    private static var notNoopAuthored: NSPredicate {
        NSCompoundPredicate(notPredicateWithSubpredicate: HKQuery.predicateForObjects(from: [HKSource.default()]))
    }

    /// Returns TRUE when the query completed, FALSE when HealthKit handed back an error.
    ///
    /// Every aggregate caller ignores this: a failed type simply contributes nothing to `DayAgg` and the
    /// affected fields stay nil, so no row is written for them. It matters only for a caller whose write
    /// REPLACES rather than adds (#949 imported water), where "read nothing" and "there is nothing" are
    /// the same empty result — and treating a failed query as an authoritative zero would wipe the
    /// stored figure for the whole window.
    @discardableResult
    /// Hourly cumulative step counts over `[start, end)`, mirroring `collect()`'s
    /// `HKStatisticsCollectionQuery` shape but bucketed by HOUR instead of day, so a backfill can show
    /// the shape of a day rather than one flattened total. `anchorDate` is local midnight — the same
    /// anchor `collect()` uses for its daily buckets — so hour buckets fall on local-clock hour
    /// boundaries, not UTC ones.
    ///
    /// WHAT A MISSING HOUR MEANS. Only hours with at least one step sample produce a row (HealthKit's
    /// `sumQuantity()` is nil for an empty bucket). So an absent hour means "no steps were recorded" —
    /// which covers a dead/left-behind phone AND an hour the wearer simply sat still. Step data carries
    /// no separate "was recording" signal, so a consumer must not label a gap as "phone off" on its own;
    /// it is evidence, not proof. Rows are never fabricated for empty hours.
    ///
    /// Throws on a HealthKit query error (distinguished from a genuinely-empty window, which returns
    /// zero rows) so a transient failure propagates to `sync()`'s existing `catch` instead of being
    /// mistaken for "no data".
    private func collectHourlySteps(start: Date, end: Date) async throws -> [(ts: Int, steps: Int)] {
        guard let type = HKQuantityType.quantityType(forIdentifier: .stepCount) else { return [] }
        let cal = Calendar.current
        let anchor = cal.startOfDay(for: start)
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate),
            Self.notNoopAuthored,
        ])
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[(ts: Int, steps: Int)], Error>) in
            let q = HKStatisticsCollectionQuery(quantityType: type, quantitySamplePredicate: predicate,
                                                options: .cumulativeSum, anchorDate: anchor,
                                                intervalComponents: DateComponents(hour: 1))
            q.initialResultsHandler = { _, results, error in
                if let error {
                    cont.resume(throwing: error)
                    return
                }
                var rows: [(ts: Int, steps: Int)] = []
                results?.enumerateStatistics(from: start, to: end) { stats, _ in
                    if let sum = stats.sumQuantity() {
                        let steps = Int(sum.doubleValue(for: .count()).rounded())
                        rows.append((ts: Int(stats.startDate.timeIntervalSince1970), steps: steps))
                    }
                }
                cont.resume(returning: rows)
            }
            store.execute(q)
        }
    }

    private func collect(_ id: HKQuantityTypeIdentifier, unit: HKUnit, start: Date, end: Date,
                         op: HKStatisticsOptions, sink: @escaping (String, Double) -> Void) async -> Bool {
        guard let type = HKQuantityType.quantityType(forIdentifier: id) else { return false }
        let cal = Calendar.current
        let anchor = cal.startOfDay(for: start)
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate),
            Self.notNoopAuthored,
        ])
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let q = HKStatisticsCollectionQuery(quantityType: type, quantitySamplePredicate: predicate,
                                                options: op, anchorDate: anchor,
                                                intervalComponents: DateComponents(day: 1))
            q.initialResultsHandler = { _, results, error in
                // A nil `results` with an error is a FAILED read, not an empty one — see the note on
                // the return value. Both are reported as false so the caller can tell them apart from
                // a query that genuinely found nothing.
                guard error == nil, let results else { cont.resume(returning: false); return }
                results.enumerateStatistics(from: start, to: end) { stats, _ in
                    let q: HKQuantity?
                    switch op {
                    case .cumulativeSum:     q = stats.sumQuantity()
                    case .discreteAverage:   q = stats.averageQuantity()
                    case .discreteMax:       q = stats.maximumQuantity()
                    case .discreteMostRecent: q = stats.mostRecentQuantity()
                    default:                 q = stats.averageQuantity()
                    }
                    if let q { sink(HealthKitBridge.dayString(stats.startDate), q.doubleValue(for: unit)) }
                }
                cont.resume(returning: true)
            }
            store.execute(q)
        }
    }

    private func collectSleep(start: Date, end: Date,
                              sink: @escaping (String, Double?, Double?, Double?, Double?) -> Void) async {
        guard let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: []),
            Self.notNoopAuthored,
        ])
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let q = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, _ in
                var asleep: [String: Double] = [:], deep: [String: Double] = [:]
                var rem: [String: Double] = [:], core: [String: Double] = [:]
                for case let s as HKCategorySample in samples ?? [] {
                    let mins = s.endDate.timeIntervalSince(s.startDate) / 60
                    let day = HealthKitBridge.dayString(s.endDate)
                    switch s.value {
                    case HKCategoryValueSleepAnalysis.asleepDeep.rawValue:
                        deep[day, default: 0] += mins; asleep[day, default: 0] += mins
                    case HKCategoryValueSleepAnalysis.asleepREM.rawValue:
                        rem[day, default: 0] += mins; asleep[day, default: 0] += mins
                    case HKCategoryValueSleepAnalysis.asleepCore.rawValue, HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue:
                        core[day, default: 0] += mins; asleep[day, default: 0] += mins
                    default:
                        break
                    }
                }
                for day in Set(asleep.keys) {
                    sink(day, asleep[day], deep[day], rem[day], core[day])
                }
                cont.resume()
            }
            store.execute(q)
        }
    }

    // MARK: - Workouts (#835)

    /// Read the workouts the user logged in Apple Health over `[start, end)` and map each to a
    /// `WorkoutRow` under the apple-health source. ON-DEVICE ONLY: a straight HealthKit `HKWorkout` query,
    /// no cloud or third-party API. NOOP-authored workouts are excluded (the same `notNoopAuthored`
    /// predicate the metric reads use) so our own write-back never re-imports as "Apple Health". Mirrors
    /// the macOS export importer and the Android Health Connect importer, which already ingest workouts,
    /// closing the iOS gap. The upsert is idempotent on (deviceId, startTs), so re-running a sync window
    /// refreshes rather than duplicates.
    /// Individual caffeine samples in the window, newest first (#949).
    ///
    /// A SAMPLE query, not the day-bucketed `collect`: the caffeine card estimates what is still active
    /// from a half-life decay, so it needs each intake's own timestamp. A day total would collapse a 7am
    /// coffee and a 9pm one into a single number that answers no question the card asks.
    ///
    /// Each sample keeps its HealthKit UUID as `externalId` so a re-import can tell an intake it already
    /// has from a new one. `notNoopAuthored` keeps NOOP's own samples out — we do not write caffeine
    /// today, but the predicate costs nothing and closes the loop if that ever changes.
    ///
    /// Returns nil when the read FAILED, as distinct from an empty array meaning "no caffeine logged".
    /// The caller replaces the imported set wholesale, so collapsing those two cases would let a failed
    /// query silently delete every imported intake.
    private func collectCaffeine(start: Date, end: Date) async -> [CaffeineIntake]? {
        guard let type = HKQuantityType.quantityType(forIdentifier: .dietaryCaffeine) else { return nil }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate),
            Self.notNoopAuthored,
        ])
        return await withCheckedContinuation { (cont: CheckedContinuation<[CaffeineIntake]?, Never>) in
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            let q = HKSampleQuery(sampleType: type, predicate: predicate,
                                  limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) { _, samples, error in
                // The CAST is part of the failure test, not a fallback. `?? []` here would turn an
                // unexpected sample type into "no caffeine tonight", and the caller replaces the imported
                // set wholesale — so a cast that ever failed would silently delete every imported intake.
                // Same reasoning as the error check beside it.
                guard error == nil, let samples = samples as? [HKQuantitySample] else {
                    cont.resume(returning: nil); return
                }
                let out: [CaffeineIntake] = samples.compactMap { s in
                    let mg = s.quantity.doubleValue(for: .gramUnit(with: .milli))
                    // A zero or non-finite sample carries no dose worth showing; skip it rather than log
                    // a 0 mg intake, which would pad the "intakes still active" count with nothing.
                    guard mg.isFinite, mg > 0 else { return nil }
                    // The sample's OWN uuid as the intake id, not a fresh one. `CaffeineIntake` defaults
                    // `id` to `UUID()`, so minting one here would give the same coffee a different
                    // identity on every sync: `replaceImported`'s no-op guard would never match (a
                    // pointless JSON rewrite + republish each time), and `ForEach` would see the whole
                    // logged list as new rows and rebuild it. HealthKit sample uuids are stable.
                    return CaffeineIntake(id: s.uuid, at: s.startDate, mg: mg,
                                          externalId: s.uuid.uuidString)
                }
                cont.resume(returning: out)
            }
            store.execute(q)
        }
    }

    private func collectWorkouts(start: Date, end: Date) async -> [WorkoutRow] {
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate),
            Self.notNoopAuthored,
        ])
        return await withCheckedContinuation { (cont: CheckedContinuation<[WorkoutRow], Never>) in
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
            let q = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: predicate,
                                  limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) { _, samples, _ in
                var rows: [WorkoutRow] = []
                for case let workout as HKWorkout in samples ?? [] {
                    let startTs = Int(workout.startDate.timeIntervalSince1970)
                    let endTs = max(Int(workout.endDate.timeIntervalSince1970), startTs)
                    let duration = workout.duration > 0 ? workout.duration : Double(endTs - startTs)
                    rows.append(WorkoutRow(
                        startTs: startTs,
                        endTs: endTs,
                        sport: Self.sportName(workout.workoutActivityType),
                        source: HealthKitBridge.appleWorkoutSource,
                        durationS: duration,
                        energyKcal: workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()),
                        avgHr: nil,
                        maxHr: nil,
                        strain: nil,
                        distanceM: workout.totalDistance?.doubleValue(for: .meter()),
                        zonesJSON: nil,
                        notes: nil, steps: nil))
                }
                cont.resume(returning: rows)
            }
            store.execute(q)
        }
    }

    /// Source tag stamped on workouts imported from Apple Health. Matches the macOS importer's
    /// `WorkoutSource.appleHealthSource` ("apple-health") and `appleDeviceId`, so the workout list and
    /// source filters treat an iOS-read workout exactly like a macOS-imported one.
    static let appleWorkoutSource = "apple-health"

    /// Map an `HKWorkoutActivityType` to NOOP's human sport label. Strength training routes to the
    /// shared lifting sport so a gym session lands in the Lifting lane; anything we don't name explicitly
    /// falls back to a generic "Workout" rather than an opaque numeric type.
    private static func sportName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running:                    return "Running"
        case .walking:                    return "Walking"
        case .hiking:                     return "Hiking"
        case .cycling:                    return "Cycling"
        case .traditionalStrengthTraining,
             .functionalStrengthTraining: return LiftingImporter.sport
        case .highIntensityIntervalTraining: return "HIIT"
        case .coreTraining:               return "Core training"
        case .yoga:                       return "Yoga"
        case .pilates:                    return "Pilates"
        case .rowing:                     return "Rowing"
        case .elliptical:                 return "Elliptical"
        case .stairClimbing, .stairs:     return "Stairs"
        case .jumpRope:                   return "Jump rope"
        case .boxing, .kickboxing:        return "Boxing"
        case .basketball:                 return "Basketball"
        case .soccer:                     return "Soccer"
        case .americanFootball:           return "Football"
        case .baseball:                   return "Baseball"
        case .badminton:                  return "Badminton"
        case .tennis:                     return "Tennis"
        case .tableTennis:                return "Table tennis"
        case .volleyball:                 return "Volleyball"
        case .squash, .racquetball:       return "Squash"
        case .martialArts, .taiChi:       return "Martial arts"
        case .dance, .cardioDance, .socialDance: return "Dancing"
        case .golf:                       return "Golf"
        case .climbing:                   return "Climbing"
        case .downhillSkiing, .crossCountrySkiing: return "Skiing"
        case .snowboarding:               return "Snowboarding"
        case .swimming:                   return "Swimming"
        case .surfingSports:              return "Surfing"
        case .paddleSports:               return "Paddling"
        default:                          return "Workout"
        }
    }

    // MARK: - Entitlement detection (#348)

    /// True when this running build actually carries the `com.apple.developer.healthkit` entitlement —
    /// i.e. it can genuinely reach Apple Health. False for a free-Apple-ID / AltStore / Sideloadly
    /// re-sign, which strips the HealthKit capability: the framework links and `isHealthDataAvailable()`
    /// is still true, but `requestAuthorization` is a dead-end and the app can never appear under
    /// Settings › Health › Data Access & Devices.
    ///
    /// Resolution order (most authoritative first), mirroring `IOSDiagnostics`'s profile parse:
    ///  1. If an `embedded.mobileprovision` is present (every dev / sideloaded / TestFlight build ships
    ///     one), slice the wrapped XML plist and look for `com.apple.developer.healthkit` in its
    ///     `Entitlements` dict. A free re-sign re-writes this profile WITHOUT that key. This is the
    ///     definitive signal and is unaffected by whether the user later granted/denied permission.
    ///  2. No embedded profile → an App Store install (App Store strips it). Those are properly signed
    ///     with whatever capabilities the app declares, so treat the entitlement as PRESENT. This is the
    ///     conservative default: it never down-routes a legitimately-signed build, so a user who simply
    ///     denied permission keeps the normal Settings guidance rather than the file-import reroute.
    ///
    /// Computed once and cached: the bundle's profile can't change within a process lifetime.
    static let hasHealthKitEntitlement: Bool = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            // No embedded profile = App Store build = properly signed. Assume present.
            return true
        }
        guard let xmlStart = data.range(of: Data("<?xml".utf8)),
              let xmlEnd = data.range(of: Data("</plist>".utf8)) else {
            // Profile present but unparseable — don't claim a missing entitlement off a parse failure;
            // assume present so we never wrongly down-route a real build.
            return true
        }
        let plistData = data.subdata(in: xmlStart.lowerBound..<xmlEnd.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return true
        }
        // The key is present (and truthy) on an entitled build; a free re-sign omits it entirely.
        return entitlements["com.apple.developer.healthkit"] != nil
    }()

    // MARK: - Date helpers

    // LOCAL civil day: the rest of the store keys days by the device-local civil day —
    // AppleHealthAggregator.localDay shifts each sample into its own offset, and
    // Repository.dayFormatter leaves timeZone at the default (local) zone. The
    // HKStatisticsCollectionQuery here already buckets in Calendar.current (anchor =
    // startOfDay, interval = 1 day), so labelling those local-midnight bucket starts with a
    // matching local formatter is strictly 1:1; using UTC instead mislabelled a full local day
    // under the previous UTC date for users east of UTC, so apple-health rows never merged with
    // the strap-computed/imported rows for the same civil day.
    // `nonisolated` so the HealthKit query completion handlers — which HealthKit invokes on a private
    // background queue (a nonisolated context) — can label day buckets without a main-actor-isolation
    // warning. They only read a thread-safe DateFormatter, so this is safe off the main actor.
    nonisolated private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone.current; return f
    }()
    nonisolated private static func dayString(_ date: Date) -> String { dayFormatter.string(from: date) }
    nonisolated private static func date(from day: String) -> Date? { dayFormatter.date(from: day) }
}
#endif
