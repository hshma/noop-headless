# FORK.md — working on this headless fork

This document is the zero-context entry point for a new AI session (or contributor) working on
**this fork of NOOP** (a fully offline, on-device companion app for WHOOP 4.0/5.0 straps). It records
what the fork changes relative to upstream, how to merge and maintain those changes, and the
factual context (branches, files, HealthKit write-back, build/test walls) needed to continue
developing without re-deriving it.

Read **`CLAUDE.md`** first for the general project contract (hard scope limits, cross-platform
parity, migration rules, design-system law, derived-biosignal rule). This file only covers what is
specific to the fork. Everything on this page is the "what/why/how" of the fork; the upstream rules
still apply unless this page says otherwise.

### Fork priorities (AI sessions read this FIRST)

This fork is maintained as an **iOS-first, WHOOP-4.0-only** build. When a change touches both
platforms' or both straps' code:

- **iOS is the only app surface that matters.** macOS and Android build success is *not* required.
  The macOS `Strand` target and the Android client exist so nothing upstream breaks and so the
  iOS app can be exercised, but no fork feature is obligated to build there. If a fork change
  builds on iOS/`NOOPiOS` and somewhere else fails, fix the iOS build — not the other targets.
- **WHOOP 4.0 compatibility is the only requirement.** WHOOP 5/MG firmware-alarm support is
  unconfirmed and out of scope. The 4.0 firmware alarm arm (SET_CLOCK + 9-byte SET_ALARM_TIME) is
  the confirmed, shipped path; 5/MG rev4 stays gated behind `PuffinExperiment` and never needs to
  be implemented or presented.
- The verification bar for a fork change is: `xcodebuild … -scheme NOOPiOS … build` succeeds, and
  (where relevant) the change is validated on a real WHOOP 4.0 strap. macOS/Android walls are not
  blockers.

---

## 1. What this fork is

The fork is the **headless iOS build** of NOOP. The point of the headless variant is that the app
can be **built from source and sideloaded (Apple ID / AltStore / TestFlight-free)** — there is no
App Store / TestFlight path — while still running the parts that matter:

- the BLE pairing + offload engine (WHOOP 4.0/5.0; experimental Oura);
- the on-device analysis (recovery / strain / HRV / sleep / respiration / steps / calories);
- the **Apple Health write-back + read import** tooling;
- the Siri Shortcuts / App Intents surface.

What is **stripped** is the cosmetic/companion machinery that has no place (and no value) in a
build-from-source setup: the iOS widgets, the Live Activity, the watch app + complications, and
their shared scaffolding. The app shell on iOS is `RootTabView` plus a small headless tab set
(`HeadlessTabViews.swift`).

Everything remains **offline, on-device, no server, no account, no cloud sync, no telemetry** —
unchanged from upstream's hard constraints.

---

## 2. Branch topology & history

- **Remotes:** `upstream` → `https://github.com/ryanbr/noop` (tracks `upstream/main`).
- **`main` (local)** = upstream main. Currently at `d4b7cc8a` = **Release 10.1.0**.
- **`local` (local)** = the fork / development branch. Currently at `ec67f8a8`.

History chain:

```
d4b7cc8a  (upstream/main, main)  Release 10.1.0: add to AltStore source
    |
    | (one-time merge with --allow-unrelated-histories)
    v
3163dfdc  local snapshot: headless iOS + vitals wake offset   <- fork base (~10.0.0-era + headless work)
    +  d4b7cc8a
    = ae9ed0df  merge upstream/main (10.1.0) into local
        |
        | (earlier fork commits, not shown)
        v
    734a61f3  Publish nightly wrist-temperature mean to Apple Health
    be980611  Defer Apple Health sync while the strap is mid-backfill
    f62ff901  Make body-temperature write authorization actually fire and clear
    ec67f8a8  Award step-derived active calories into Apple Health's energy gaps   <- HEAD of `local`
```

Because the fork started as an unrelated history snapshot, the first upstream merge had to be forced
with `--allow-unrelated-histories`. **That is done.** From now on, a new upstream tag lands via a
normal `git merge` (see §7) — no special flag needed.

`local` = fork base (`3163dfdc`) + upstream 10.1.0 (`d4b7cc8a`), resolved and committed as
`ae9ed0df`, then fork feature commits on top to `ec67f8a8` (the four newest — the Apple Health
wrist-temp + active-calorie work — are in the chain above). Working tree is clean (ignoring the
build-generated `.xcstrings`/entitlements churn, which is reverted before each commit).
`MARKETING_VERSION` is **10.1.0** (adopted from upstream).

---

## 3. Deliberate divergences from upstream `main`

`git diff main local` lists 65 files. Grouped by concern, the local-only decisions are:

### 3.1 Headless shell removed (not present in `local`)
- `NOOPWatch/` (whole watch app)
- `NOOPWatchComplications/`
- `StrandiOSWidgets/` (widget bundle, live activity, entitlements)
- `StrandiOSShared/` (`LiveActivityAttributes.swift`, `WidgetSnapshot.swift`)
- `StrandiOS/Widgets/` (`LiveActivityController.swift`, `WidgetPublish.swift`)
- `Strand/Screens/BiofeedbackPrefs.swift` was **moved** to `Strand/Data/BiofeedbackPrefs.swift`

### 3.2 Headless app files kept "ours" on merge
These files carry fork-specific intent and are deliberately **not** taken from upstream on a merge
(they are in the "keep ours" bucket — see §7):
- `StrandiOS/App/StrandiOSApp.swift` (shell; wires `healthWriteBack`, `isStrapBackfilling`, `scenePhase`
  sync, and the foreground `.notDetermined`-only share re-request — §3.12)
- `StrandiOS/App/RootTabView.swift` (iOS tab shell)
- `StrandiOS/App/HeadlessTabViews.swift` (**local-only**; not in upstream)
- `StrandiOS/System/NOOPAppIntents.swift`
- `StrandiOS/Resources/Info.plist`
- `StrandiOS/Resources/NOOP.entitlements`
- `.github/workflows/app-build.yml`, `.github/workflows/fork-release.yml`
- `Config/BundleId.xcconfig`, `Config/BundleIdSecrets.example.xcconfig`
- `android/gradlew.bat` (fork-local wrapper, otherwise unrelated to iOS)
- `docs/IOS.md` (headless narrative — kept ours)

### 3.3 Type relocation to shared locations
The fork moves UI types out of the `Strand/Screens/*` views and into shared files so the iOS and
macOS targets share one definition (upstream still **inlines** these in the screen files):
- `Strand/System/SignalBars.swift` (from `DevicesView.swift`)
- `Strand/System/StressNudgeCenter.swift` (from `StressCheckInCard.swift`)
- `Strand/System/AvatarImage.swift` (from `ProfileAvatarView.swift`)
- `Strand/Data/LabBookFormat.swift` (from `LabBookView.swift`)
- `Strand/Data/SyncChipState.swift` (from `TodayView.swift`)
- `Strand/Data/FusedRecord.swift` (+ `FusedRow`/`FusedRecord`, from `FusedRecordView.swift`)
- `Strand/Data/PageCacheModels.swift` (`AppleHealthLoadCache` from `AppleHealthView.swift`,
  `InsightsLoadCache` from `InsightsView.swift`, `TodayHistoryWideCache` + `TodayDayScopedCache`
  from `TodayView.swift`)
- `Strand/Data/StrainRangeFormat.swift` (extracted; upstream has **no** inline copy — no surgery on merge)

The screen files are edited to remove the inlined copies; the relocated bodies are byte-identical
to the upstream inline definitions (only doc headers differ).

### 3.4 HealthKit vitals offset (the fork's signature change)
In `StrandiOS/Health/HealthKitBridge.swift`, `writeVitals` stamps the nightly vitals (RHR, HRV, SpO₂,
respiratory rate) **30 minutes before that day's wake instant**, where "wake" is the sleep session's
`endTs`. Noon is used **only** as the fallback for days with no detected sleep/wake session — it is
never the normal stamp:

```swift
let at = wakeByDay[row.day]?.addingTimeInterval(-30 * 60) ?? noon
```

The value belongs in the night it describes (just before the strap comes off at wake), so a normal
night's sample lands near the wake minute, around 04:00–10:00 local, not at midday. Dedup keys are
unchanged, so re-stamped samples replace the noon ancestors written before the offset existed. Other
merged-kept HealthKit bits:
- `writeDenied = [.appleSleepingWristTemperature]` — kept read-only ids out of every share set (#1366 crash guard)
- genuine-SDNN export: `.heartRateVariabilitySDNN` written from `row.avgSdnn ?? row.avgHrv`
- `avgSdnn` mirrored into the Apple-health read path (`avgSdnn: a.hrv`)

### 3.5 AppModel headless patches (`Strand/App/AppModel.swift`)
On a merge, `AppModel.swift` is **upstream base + two headless patches** (do not take it wholesale
"ours", because upstream's `SourceCoordinator` needs upstream's `polarDebugLoggingKey`):
- `refreshAfterCompletedBackfill()` does **not** call `await WidgetSnapshot.publish(from:)` (that
  type is stripped), but **does** keep `await healthWriteBack?()` under `#if os(iOS)`.
- `evaluateStrainTarget()` computes `target21` with a **statement-level** `#if os(macOS)`
  (`CoupledView.optimalStrainRange(...)?.lowerBound` on macOS, `let target21: Int? = nil` otherwise).
  Putting `#if` inside an argument list fails to compile ("Expected expression in list of
  expressions").
- Carries upstream `polarDebugLoggingKey` (`"noopPolarDebugLogging"`), required by upstream
  `SourceCoordinator.swift:309`.

### 3.6 `project.yml` (hand-merged; base = ours)
- Headless **target/dependency set preserved** — no `APP_GROUP_ID`, no widget/watch/LiveActivity/
  `StrandiOSShared` targets.
- `MARKETING_VERSION` = `10.1.0`.
- Added upstream **PolarProtocol** package (global + `Strand` deps + `NOOPiOS` deps).
- Added iOS capabilities/plist keys adopted from upstream: background modes `location` + `fetch`,
  `BGTaskSchedulerPermittedIdentifiers: $(PRODUCT_BUNDLE_IDENTIFIER).debugexport`,
  `NSLocationWhenInUseUsageDescription`, `NSMotionUsageDescription`,
  `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`.
- `StrandTests` source excludes `WidgetSnapshotTests.swift` (that test targets the stripped
  `WidgetSnapshot`).

### 3.7 Adopted from upstream 10.1.0 (not fork-specific, just not to regress on next merge)
- HRV over-count collapse fix (#1008/#1118/#1331) — present on **both** platforms:
  Swift `HRVAnalyzer.collapseOverCount`, `RrCoverageVerdict`, `classifyCoverage` (+
  `HrvCollapseOverCountTests`), Kotlin twin `HrvAnalyzer.kt:512` (+ `HrvCollapseOverCountTest.kt`).
- HealthKit #1366 (writeDenied) + SDNN export (see 3.4).
- PolarProtocol package.

### 3.8 Local-only files (not in upstream `main`)
- `StrandiOS/App/HeadlessTabViews.swift`
- `Strand/System/*`, `Strand/Data/*` relocations (see 3.3)
- `Packages/StrandAnalytics/Sources/StrandAnalytics/HapticClockEncoder.swift`
  + `Packages/StrandAnalytics/Tests/StrandAnalyticsTests/HapticClockEncoderTests.swift`
  (present in this workspace; if it is not something you recognise, treat it as fork work — do not
  delete it on a merge without checking why it is there).

> Note: `StrandiOS/App/AppModel+iOS.swift`, `ShortcutExportSettingsView.swift`,
> `SiriShortcutsSettingsView.swift`, `StrandiOS/System/HomeScreenQuickActions.swift` are **not** in
> the diff — they are identical to upstream and need no special handling.

### 3.9 Alarm: native WHOOP 4.0 band-side alarm only (fork)
The fork's alarm story converged on the **native band-side alarm**: the upstream smart alarm
(`AppModel.applySmartAlarm`) arms the strap's own firmware alarm over BLE — SET_CLOCK + the confirmed
9-byte SET_ALARM_TIME path, **confirmed buzzing on a real WHOOP 4.0** (community wire capture +
on-device test, #535) — so the strap fires even when the phone is asleep or NOOP is closed.

**History:** the fork originally ADDED a "phone buzz alarm" (a phone-driven timer that sent the
one-shot `buzzStrapOnce()` buzz at the set time, repeated every 8 s until a double-tap) because the
firmware-alarm packet was thought unreliable. Once the native 4.0 alarm was confirmed working, the
fork **removed that phone-driven alarm entirely** in favour of the native one. The removal made four
app-target edits: `BehaviorStore` (dropped the `phoneBuzz*` trio + keys), `AppModel` (dropped
`applyPhoneBuzzAlarm` / the repeat-loop / `silencePhoneBuzzStrap` / the phone-buzz backup notification,
and restored `onSmartAlarmFired` + `handleDoubleTap` to smart-alarm-only), `SmartAlarmView` (macOS)
and `HeadlessTabViews` (iOS). No schema/`.noopbak` change; no Android twin needed.

What remains, per platform:
- `Strand/App/AppModel.swift` — `applySmartAlarm()` (upstream, arms/disarms the strap firmware alarm +
  the best-effort iOS backup notification), `scheduleDailySmartAlarmRearm()` (daily re-arm so an
  always-on strap keeps waking the user past the first fire), and the `STRAP_DRIVEN_ALARM_EXECUTED`
  re-arm via `onSmartAlarmFired`. Unchanged from upstream.
- `Strand/Screens/SmartAlarmView.swift` (macOS surface, `"Screens"` excluded from `NOOPiOS` —
  `project.yml` note in §3.6): `strapAlarmCard` + `weekdayPicker(for:)`. The fork's one-time
  `phoneBuzzAlarmCard` addition is gone (the file is now upstream-identical for the alarm surface).
- `StrandiOS/App/HeadlessTabViews.swift` (iOS surface — `SmartAlarmView` is macOS-only in this build,
  so the fork duplicates the strap-alarm control set here): Alarms `Section` in `SettingsTab` with a
  toggle, a compact `DatePicker` (`alarmTimeBinding`), Monday-first weekday chips, summary + honest
  footer, and `.onChange(of:)` → `model.applySmartAlarm()`. `SettingsTab` reads `BehaviorStore` from
  the environment.
- `StrandiOS/App/StrandiOSApp.swift`: injects `.environmentObject(model.behavior)` and re-arms
  `model.applySmartAlarm()` in the `scenePhase == .active` handler, so a suspension can't permanently
  lose the single-instant firmware arm (iOS can't re-arm while suspended).

### 3.10 Background catch-up sync (fork — iOS only)
The headless agent's biggest gap was that a night's strap data only reached the store + Apple Health
when the app was next **opened**: the only sync triggers were `scenePhase == .active`, the 900 s
periodic timer (which stops when suspended), and the `fetch` background mode — declared but never
implemented. The fork adds `Strand/System/BackgroundSync.swift`: a `BGAppRefreshTask` (identifier
`$(PRODUCT_BUNDLE_IDENTIFIER).sync`, permitted in `project.yml` → Info.plist alongside `.debugexport`)
that, whenever iOS delivers a window, wakes, attaches to the bonded strap (system-initiated connect,
reusing an OS-held link when the system kept one) and runs a **bounded** ~25 s catch-up via the existing
`BackfillPolicy.requestSync(.background)` path, then pushes whatever landed into Apple Health via the
same `HealthSyncRefreshCoordinator` stairs the scenePhase handler uses — no reopen needed.

- **Default ON** — a headless sync agent that stays silent in the background is the bug being fixed; the
  Settings tab toggle (`HeadlessTabViews.swift` → Settings › Background catch-up) turns it off.
- `BackfillTrigger.background` is un-floored like `.manual` (a delivered window is precious; iOS delivery
  cadence + `BackgroundSync.resubmitFloorSeconds` rate-limit it) and never clock-untrusted-skipped (no
  live HR to starve while backgrounded).
- Honest copy in Settings (delivery is opportunistic; the data-protected store is unreadable while the
  phone is locked, so catch-up lands best when unlocked or charging).
- Refactor shared with `.debugexport`: `ScheduledDebugExport`'s private `TaskCompletionGuard` moved to
  `Strand/System/TaskCompletionGuard.swift` (module-level, both handlers use it).
- Upstream has **no** background-catch-up on iOS (its `fetch` mode is similarly dormant); this is fork
  iOS-only, no Android twin. Mirror the `BackfillTrigger` addition sink if upstream ever grows one.

### 3.11 Connect-up reliability: devices-list seed + battery-at-connect (fork — iOS only)
Two headless user-facing fixes in `Strand/BLE/BLEManager.swift`, both iOS-exercisable (macOS `Strand`
just mirrors the shared code):

- **Devices-list seed (`scanForWhoops`, ~1496).** A connected WHOOP usually stops advertising, so the
  Add-a-WHOOP wizard's present-scan alone listed nothing even though the strap was clearly reachable and
  already paired — the Devices tab looked empty on an already-connected build. The scan now seeds
  `discoveredWhoops` with the currently-held peripheral (`p.state == .connected`, matched on the held
  `CBPeripheral`'s identity), so an already-connected strap appears in the pick list and can be
  re-added/activated instead of looking "missing".
- **Battery-at-connect (`refreshBattery` ~1775 + `scheduleBatterySeed` ~1764).** WHOOP 4.0's standard
  0x2A19 Battery Level characteristic is a STUB that reports a constant 100 — the real charge only comes
  from the proprietary `GET_BATTERY_LEVEL` command (`COMMAND_RESPONSE`, u16/10, decoded in
  `FrameRouter.swift:88`). Before the fix, `LiveState.batteryPct` started nil and stayed blank until the
  first ~60 s keep-alive poll (or the strap's ~8 min pushed `BATTERY_LEVEL` event). Now:
  - `refreshBattery()` (family-branched: 4.0 → `GET_BATTERY_LEVEL`, 5/MG → 0x2A19 read) seeds `batteryPct`
    at connect-time after the post-bond handshake instead of waiting for the poll.
  - A one-shot **delayed** re-seed, `scheduleBatterySeed()` (3 s after scheduling, so the packet rides a
    link settled past the bonding writes), is wired into `enableLiveNotifications` — the funnel that fires
    from **every** reconnect flavor (post-bond, already-connected / manual-refresh, start-realtime,
    keep-alive), so a 4.0 that skips the handshake still seeds its battery promptly. Throttled by the
    same `shouldPollWhoop5Battery` rule as the 5/MG read: the first call of a connection always schedules
    (`lastBatteryReadAt == nil`, reset on disconnect), keep-alive re-seeds at most every ~60 s — matching
    the Android twin's cadence. The old `keepAliveTick % 2 == 0` GET_BATTERY_LEVEL in the keep-alive tick
    was removed (the funnel now owns the 4.0 poll; keeping both doubled the cadence). Pending seeds are
    cancelled on disconnect (`batterySeedWorkItem?.cancel()`, ~4761).
- Upstream has **no** equivalent; this is fork iOS-side only, no Android twin. On a merge, watch for
     upstream re-adding a keep-alive-side 4.0 battery poll or re-introducing a bare 0x2A19 read for WHOOP 4.

### 3.12 Nightly wrist-temperature to Apple Health + mid-backfill defer + legacy share re-request (fork — iOS)
The fork publishes the WHOOP strap's worn nightly skin-temperature mean into Apple Health
(`734a61f3`, `be980611`, `f62ff901`), the current signature write workstream:

- **Analytics persist (both platforms):** `IntelligenceEngine.swift` (~1351) persists the wear-gated
  nightly absolute mean (°C) to metricSeries as `skin_temp_mean` under the `-noop` computed device id;
  the Kotlin twin `IntelligenceEngine.kt` persists the same key. No schema migration (existing EAV).
- **The write (`writeVitals`, HealthKitBridge):** a `.bodyTemperature` sample (degreeCelsius,
  delete-then-write keyed `noop:<id>:bodyTemperature:<day>`, stamped `wake − 30 min` like the other
  vitals). `.appleSleepingWristTemperature` is Apple-Watch-reserved (the `writeDenied` #1366 crash
  guard), so `.bodyTemperature` is the writable slot. WHOOP 4.0 values are **provisional** (per-device
  anchor + slope, #938); 5/MG is exact centidegrees. Written as wrist-relative, never clinical.
- **Mid-backfill defer:** `isStrapBackfilling` closure on the bridge (default `{ false }`), wired in
  `StrandiOSApp` to `model?.live.backfilling`; `sync(days:)` **and** `writeBackAfterNewData()` return
  early while true, so an Apple Health pass never races the chunk-by-chunk history offload (the #1021
  write race, read side).
- **Legacy share re-request:** a pre-update Health grant never asked for `.bodyTemperature` on its
  WRITE side, so it stayed `.notDetermined`. `requestPendingShareTypesIfNeeded()` (HealthKitBridge
  ~227) re-asks at foreground entry and at the **top** of `sync()` — auth asks run BEFORE the backfill
  gate because they never touch the store — throttled 120 s, counting ONLY `.notDetermined` write
  types. A `.sharingDenied` type is an answered "no" HealthKit never re-promotes and `writeVitals`
  already skips silently, so it must not keep the request alive (a permanently-useless "Request
  access" button). `needsWritePermission` (`refreshNeedsWritePermission`, ~69) is explicit `@Published`
  state recomputed on each auth/request/write path and on Sync-card `.onAppear` — SwiftUI cannot
  observe `authorizationStatus(for:)` directly.

### 3.13 Step-derived active-calorie gap-fill into Apple Health (fork — iOS)
A watch-free iPhone records its step total (Motion & Fitness) but reports almost no
`activeEnergyBurned`, so the Move ring sits ~empty without an Apple Watch. `ec67f8a8` adds a gap-fill
that awards those days an estimate derived from the day's **own Health step count**:

- **Formula (both platforms):** `Calories.estimateDayActiveKcalFromSteps(steps:bodyMassKg:)` in
  StrandAnalytics — `kcal = steps × 0.0005 × bodyMassKg` (Hatano, "10k steps ≈ 350 kcal for a 70 kg
  person") — with a byte-identical Kotlin twin in `WorkoutDetector.kt`'s `Calories`. Pinned by matching
  `StepCaloriesTests` / `StepCaloriesTest` literals (the parity contract).
- **The write (`writeStepDerivedActiveEnergy`, HealthKitBridge ~1110, part of `writeBack`):** reads the
  window's FOREIGN steps, active energy and latest body mass via the shared `collect()`
  (`notNoopAuthored`, so NOOP's own energy never gates it), then for each civil day whose foreign
  `.activeEnergyBurned` < 25 kcal writes ONE `.activeEnergyBurned` sample spanning the day (today
  clamped to now, never future-dated). Estimates < 10 kcal are skipped; a FAILED read bails the whole
  pass rather than filling over real data. Dedup key `noop:<id>:active_kcal_steps:<day>`,
  delete-then-write source-scoped, so re-runs recompute the same keys and today's partial total heals.
- **Gap-fill only by design:** a day that already reports energy (Apple Watch, gym apps) is left
  untouched — the estimate can never double-count or overwrite real HR-derived exercise energy.
- Write path is iOS-only (Apple API). The formula twin satisfies the analytics parity rule; there is
  no store schema/`.noopbak` change.

---

## 4. Apple Health write-back (outbound) reference

Everything below is in `StrandiOS/Health/HealthKitBridge.swift` (line numbers approximate at time of
writing).

### Data points written to Health (each feature gated on its own type's `sharingAuthorized`)
1. **Sleep** — `writeSleep` (`~911`): `.sleepAnalysis` category samples per bridged night: one
   `.inBed` + one **per stage segment** (`deep→.asleepDeep`, `rem→.asleepREM`, `light→.asleepCore`,
   `wake→.awake`; no timing → `.asleepUnspecified`). Naps stay separate entries.
2. **Continuous HR** — `writeHeartRate` (`~972`): `.heartRate` **1-minute mean samples** (the same
   60 s `hrBuckets` the charts plot). First run backfills ~14 days (~20k samples, chunked 5000/save);
   afterwards only the **last 48 h rewrite window** past a forward-only cursor
   (`hkHRWriteCursor.v1.<deviceId>`).
3. **Workouts** — `writeWorkouts` (`~1024`): one `HKWorkoutBuilder` per strap/manual workout with
   sport→`HKWorkoutActivityType`; attaches `.activeEnergyBurned` (kcal>0) and a distance sample
   (`.distanceWalkingRunning`/`.distanceCycling` by sport). **Skips** `apple-health`-sourced workouts
   (no echo-backs).
4. **Nightly vitals** — `writeVitals` (`~796`): one instantaneous sample per day (`wake − 30 min`
   where the day has a sleep session; **noon only when the day has no detected wake/sleep**), from
   computed (`-noop`) dailies union imported (`noopDeviceId`) rows (imported override):
   - `.restingHeartRate` (bpm)
   - `.heartRateVariabilitySDNN` — genuine SDNN (`avgSdnn`) when present, RMSSD `avgHrv` fallback
   - `.oxygenSaturation` (0–1)
   - `.respiratoryRate` (breaths/min)
   - `.bodyTemperature` (°C, from the persisted `skin_temp_mean`) — the §3.12 fork addition
5. **Step-derived active energy** — `writeStepDerivedActiveEnergy` (`~1110`, §3.13): one
   `.activeEnergyBurned` sample per day, but only GAP-FILLED — days whose FOREIGN active energy is
   already ≥ `activeEnergyGapFillFloorKcal` (25) or whose estimate is `< activeEnergyMinWriteKcal`
   (10) are skipped.

Write sets: `quantityWriteIds` = RHR/HRV/O₂/Resp (`~144`); `highResQuantityWriteIds` = HR stream +
energy + distances (`~165`); `writeDenied` filters `.appleSleepingWristTemperature` (`~156`).
`.bodyTemperature` sits in `highResQuantityWriteIds` (nightly temp export) **and** `quantityReadIds`
(Watch-temp import); `.stepCount` is read in `quantityReadIds` and consumed by the step-derived
active-energy gap-fill. The rest of `quantityReadIds` (VO₂max, body comp, water, caffeine…) is
**read-only** import — never written back.

### When / frequency
Outbound writes happen from two funnels, both behind the `isStrapBackfilling()` defer (§3.12) and the
foreground 30 s write throttle:
- **`writeBackAfterNewData()`** (`~673`), wired from `model.healthWriteBack` (`StrandiOSApp.swift:49`)
  into `AppModel.refreshAfterCompletedBackfill()` (`AppModel.swift:550`). Fires whenever a strap
  backfill completes and stamps new data (the debounced `lastSyncedAt` sink, `AppModel.swift:353–359`,
  2 s after the last `HISTORY_COMPLETE` slice). Sources: app foregrounded (`scenePhase == .active`
  requests `.foreground` sync), the 900 s (15 min) periodic backfill tick
  (`BLEManager.backfillIntervalSeconds`), **background catch-up windows** (§3.10: `BackgroundSync` runs
  `requestSync(.background)` → `lastSyncedAt` → `writeBackAfterNewData()`), and reconnects/incidental
  syncs — **background offloads** work too because `refreshAuthIfPreviouslyGranted()` (~286) resumes a
  prior grant with `auth == .unknown`.
- **`sync(days:)`** (`~454`) — the two-way pass (foreground entry, the "Sync now" button,
  observer wakes) — reads Health into the store **and** finishes with the same `writeBack` before
  advancing `lastSync`/clearing `lastError`. It also runs the auth machinery first, BEFORE the
  backfill gate: `requestNewReadTypesIfNeeded()` then `requestPendingShareTypesIfNeeded()` (§3.12).

Each write covers the **last 14 days** (`writeBack(whoopStore:days:14)`) with delete-then-write dedup
scoped to `HKSource.default()` via `HKMetadataKeyExternalUUID`: vitals per-day, sleep per-fragment,
workouts per `startTs:sport`, step-derived energy per-day; HR only rewrites its 48 h window.

### Known diagnostic finding (do not "fix" casually)
- **Oxygen saturation never appears in Health for a strap-only user — by design.** On-device scored
  daily rows hardcode `spo2Pct: nil` (`Packages/StrandAnalytics/Sources/StrandAnalytics/AnalyticsEngine.swift:815`)
  and `writeVitals` only writes O₂ `if let spo2 = row.spo2Pct`. SpO₂ % only ever exists on **imported**
  rows (WHOOP CSV, Health-read-backed rows). The strap's raw red/IR ADC (`nightlySpo2Raw`) is
  deliberately **not** a calibrated %, and the v18 `@82` candidate is a default-off experimental toggle
  never banked to `spo2Pct` (#103). CLAUDE.md's derived-biosignal rule forbids gating on it.

---

## 5. Build & verification for this fork

iOS is the verification bar. macOS compile is checked as a secondary wall (shared files must compile
for both). Default CI does **not** cover app targets (`app-build.yml` is disabled) — you must build
locally after touching any app-target Swift.

```bash
# Regenerate the Xcode project after any project.yml change:
xcodegen generate

# iOS (the fork's primary target):
xcodebuild -project Strand.xcodeproj -scheme NOOPiOS \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# macOS (secondary wall for shared files):
xcodebuild -project Strand.xcodeproj -scheme Strand \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build

# Pure package tests (fast; no Xcode/strap needed):
cd Packages/WhoopProtocol && swift build && swift test
cd Packages/StrandAnalytics && swift test    # includes the HRV collapse + step-calorie suites
```

Bounds on the loop: only `WhoopProtocol`/`OuraProtocol` build and test on Linux; everything GRDB-linked
(`WhoopStore`, `StrandImport`, `StrandAnalytics` via store, `NoopLocalAccess`) and anything SwiftUI needs
macOS. BLE behavior can only be validated on a real strap — compile-success proves nothing about
connection behavior.

---

## 6. Conventions & hard rules (summary — see CLAUDE.md for depth)

- **No server / account / cloud sync / telemetry** — out of scope, period.
- **Cross-platform parity is the #1 rule**: analytics + stored data must be byte-identical across Swift
  and Kotlin; change the twin in the same PR. Cross-boundary hashes/dedup keys via platform-neutral
  algorithms (FNV-1a over UTF-16 code units), never `hashValue`/`hashCode`. `.noopbak` whitelist is a
  byte-identical contract. Room (Android) and GRDB (iOS) migrations must agree.
- **Design system is law** — tokens only (`StrandPalette`/`StrandFont` Apple, `Palette`/`Metrics`
  Android). No hardcoded colors/fonts/spacing.
- **Migrations**: additive/transactional, versioned, with a test; never mutate an existing migration.
- **Derived biosignals**: validate against a varying input, not one matched night; land as
  instrumentation or a default-off Experimental toggle — never gate recovery/illness on thin evidence.
- **Never hand-edit or commit `Strand.xcodeproj`** (generated by `xcodegen generate`; commit
  `project.yml`). Keep `build/`, `.build/`, `*.app`, DerivedData out of git.
- **No hardcoded hex frame bytes in app code**; CRC-gate every inbound frame; never add destructive/write
  commands to hardware.
- Never add `import AppKit`/`import UIKit`/`import CoreBluetooth` under `Packages/`; guard with
  `#if canImport(...)`.

---

## 7. Merging upstream (maintenance procedure)

Whenever upstream tags a new release, bring it into `local`:

1. **Fetch**
   ```bash
   git checkout local
   git fetch upstream
   ```

2. **Merge as a normal merge** (do **not** use `--allow-unrelated-histories` anymore — history is joined)
   ```bash
   git merge upstream/main          # or upstream/<tag>
   ```

3. **Resolve conflicts with the bucket method.** Classify every conflict as "ours", "theirs", or
   "manual":
   - **Theirs** (take upstream): most files, especially anything under `Packages/`, `Strand/Screens/`,
     protocol/analytics/storage. Bulk-resolve with `git checkout --theirs -- <file...>`.
   - **Ours** (keep fork): the headless app files in §3.2 and their `Info.plist`/`NOOP.entitlements`,
     the workflows, the BundleId xcconfigs, `docs/IOS.md`. Bulk-resolve with `git checkout --ours --`.
   - **Manual** (hand-merge, base = ours where it matters): `project.yml`, `HealthKitBridge.swift`,
     `AppModel.swift`, `docs/IOS.md`.
   > **Quirk:** `git checkout --theirs/--ours` updates the worktree but leaves the index stages; run
   > `git add -A` afterward to settle the merge state.

4. **Re-apply fork invariants after the resolution** (the change set above can drift with upstream):
   - **De-inline re-introduced duplicates**: upstream will keep adding inline copies of the relocated
     types in `Strand/Screens/*`. Search for them and de-inline to the shared `Strand/System/*` /
     `Strand/Data/*` files (bodies must stay identical to the inline originals). Watch for duplicate
     symbol / "invalid redeclaration" / "ambiguous type" build errors — they are the signal.
- **AppModel**: confirm `WidgetSnapshot.publish` was not re-added to `refreshAfterCompletedBackfill`
      and `CoupledView` is still macOS-gated (a reintroduction breaks the iOS build with
      "type 'AppModel' has no member 'polarDebugLoggingKey'" or "cannot find 'CoupledView'").
    - **Phone buzz alarm removed (§3.9)**: the fork deleted its one-time phone-driven alarm in favour of
      the confirmed native WHOOP 4.0 alarm. On a merge, confirm none of `phoneBuzz*` /
      `applyPhoneBuzzAlarm` / the repeat-loop / `silencePhoneBuzzStrap` were re-introduced from
      upstream and that the iOS `HeadlessTabViews` Alarms section still drives `model.applySmartAlarm()`.
Watch for upstream having refactored `nextSmartAlarmDate`, the backup-notification helpers, or
       `applySmartAlarm` — the iOS surface delegates to all three.
    - **Background catch-up sync (§3.10)**: fork-only on iOS. On a merge, confirm `BackfillTrigger` still
      carries `.background` (and it stays grouped with `.manual`/`.autoContinue` as un-floored), the
      `$(PRODUCT_BUNDLE_IDENTIFIER).sync` identifier survives in `project.yml` →
      `BGTaskSchedulerPermittedIdentifiers`, `StrandiOSApp.init()` still calls `BackgroundSync.register(...)`
      + `activateIfEnabled()`, and `TaskCompletionGuard` stayed module-level (upstream may re-inline a
      private copy in `ScheduledDebugExport` — if it did, re-extract). Watch for upstream refactoring
      `requestSync`/`BackfillPolicy` such that a non-`.foreground`/`.manual` trigger no longer bypasses the
      guards this feature relies on.
    - **Connect-up reliability (§3.11)**: fork-only on iOS. On a merge, confirm `scanForWhoops` still
      seeds `discoveredWhoops` with the held connected peripheral, `enableLiveNotifications` still funnels
      a throttled 4.0 battery re-seed (WHOOP 4.0 battery must come from `GET_BATTERY_LEVEL`, never a bare
      0x2A19 read), and the keep-alive tick does **not** regress to a separate un-throttled 4.0 battery
      poll. Upstream may re-introduce a WHOOP4-only `send(.getBatteryLevel, …)` in keepAliveFire.
   - **project.yml**: confirm the headless target set survived (no APP_GROUP_ID / widget / watch /
     LiveActivity / StrandiOSShared) and `StrandTests` still excludes `WidgetSnapshotTests.swift`.
- **HealthKitBridge**: confirm the `wake − 30 min` vitals offset is intact (noon remains the
      fallback only for no-sleep days) and the `writeDenied` / SDNN bits are present. Also confirm the
      fork's write set survived: the `.bodyTemperature` nightly export + `skin_temp_mean` persist,
      the `isStrapBackfilling` defer in both `sync` and `writeBackAfterNewData`, the `.notDetermined`-only
      `requestPendingShareTypesIfNeeded()` (auth asks BEFORE the backfill gate), and the
      `writeStepDerivedActiveEnergy` gap-fill — and that upstream didn't re-introduce a stale
      `.sharingDenied`-counting write-permission gate or a bare `queryAuthorizationStatus`-driven button.
   - **Stripped surfaces**: if upstream adds new widget/watch/LiveActivity/shared files, `git rm` them
     the same way as §3.1.

5. **Regenerate + verify**
   ```bash
   xcodegen generate
   # iOS build (priority), macOS build (secondary), package tests — §5
   ```

6. **Commit** as a normal merge commit (e.g. `merge upstream/main (X.Y.Z) into local`). Verify with
   `git log -1 --stat` (parents = `local` + the upstream commit). Do **not** push unless asked.

### Gotchas to keep in mind
- **`xcodegen generate` drops empty-array entitlements** properties from generated files even when
  declared (e.g. `com.apple.developer.healthkit.access: []` at `project.yml:318` is dropped from
  `StrandiOS/Resources/NOOP.entitlements`). The committed `NOOP.entitlements` keeps the empty array;
  after a regenerate, if the diff is unwanted, restore with `git checkout -- StrandiOS/Resources/NOOP.entitlements`.
- **Xcode auto-reformats `.xcstrings`** on build; revert that churn before committing (it needlessly
  bloats the diff).
- Version bump together: `MARKETING_VERSION` in `project.yml` **and** `versionName` in
  `android/app/build.gradle.kts`. Parts are counters, not decimals (`2.0.10` follows `2.0.9`).
- HealthKit vitals invariant to preserve: nightly vitals stamped `wake − 30 min` (`-30 * 60`, wake =
  the sleep session's `endTs`); **noon only** when a day has no detected wake/sleep.

---

## 8. Tooling quirks & gotchas (accumulated)

- `git checkout --theirs/--ours` updates the worktree but leaves index merge stages until a `git add -A`.
- `xcodegen generate` drops empty-array entitlements properties (`com.apple.developer.healthkit.access`) —
  restore `NOOP.entitlements` with `git checkout --` if the generated diff is unwanted.
- Xcode auto-reformats `Localizable.xcstrings` on every build — revert that churn to keep diffs clean.
- `#if os(macOS)` inside a Swift **argument list** does not compile ("Expected expression in list of
  expressions"); use a statement-level local instead.
- macOS `StrandTests` (`xcodebuild test`) was historically **not** run for this fork (user-aborted);
  iOS is the verification bar. If you change shared files, still compile the `Strand` (macOS) scheme.
- Android JVM unit tests run on Linux/macOS without a device; the Android app compiles with
  `./gradlew compileFullDebugKotlin`.

---

## 9. The reciprocal rule

Any fix/feature that applies to both platforms must be done on **both** Swift and Kotlin in the same
change (or explicitly say why not) — that includes the HRV collapse and any future Health/analytics
arithmetic. Android is an independent reimplementation, not a port; never assume a Swift change is
automatically mirrored.
