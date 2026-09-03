# FORK.md — working on this headless fork

This document is the zero-context entry point for a new AI session (or contributor) working on
**this fork of NOOP** (a fully offline, on-device companion app for WHOOP 4.0/5.0 straps). It records
what the fork changes relative to upstream, how to merge and maintain those changes, and the
factual context (branches, files, HealthKit write-back, build/test walls) needed to continue
developing without re-deriving it.

Read **`CLAUDE.md`** first for the general project contract (hard scope limits, migration rules,
design-system law, derived-biosignal rule). This file only covers what is
specific to the fork. Everything on this page is the "what/why/how" of the fork; the upstream rules
still apply unless this page says otherwise.

### Fork priorities (AI sessions read this FIRST)

This fork is maintained as an **iOS-first, WHOOP-4.0-only** build. When a change touches both
platforms' or both straps' code:

- **iOS is the only app surface that matters.** macOS build success is *not* required. The macOS
  `Strand` target exists so nothing upstream breaks and so the iOS app can be exercised, but no fork
  feature is obligated to build there. If a fork change builds on iOS/`NOOPiOS` and somewhere else
  fails, fix the iOS build — not the other targets.
- **WHOOP 4.0 compatibility is the only requirement.** WHOOP 5/MG firmware-alarm support is
  unconfirmed and out of scope. The 4.0 firmware alarm arm (SET_CLOCK + 9-byte SET_ALARM_TIME) is
  the confirmed, shipped path; 5/MG rev4 stays gated behind `PuffinExperiment` and never needs to
  be implemented or presented.
- The verification bar for a fork change is: `xcodebuild … -scheme NOOPiOS … build` succeeds, and
  (where relevant) the change is validated on a real WHOOP 4.0 strap. macOS walls are not blockers.
- **Build-side-effect trap:** every local `xcodebuild` run rewrites `StrandiOS/Resources/NOOP.entitlements`
  (drops `healthkit.background-delivery` in favour of an empty `healthkit.access` array — Xcode's
  signing normalization under `CODE_SIGNING_ALLOWED=NO`) and may resync `Localizable.xcstrings`.
  Neither is an intended change: `git checkout` both before committing anything, and NEVER ship the
  entitlements rewrite (the app's HealthKit background observer needs that key).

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
- **`upstream/main`** = `8ddfbe0e` = **Release 10.5.0** (merged into `local` as `e108c3ed`).
- **`local` (local)** = the fork / development branch. HEAD `768f60cf` sits ~40 commits above the
   10.5.0 merge `e108c3ed` (chain below): the fork feature arc (sleep-history menu + frontier,
   recompute button, sync-page persistence, alarm-decode fix, Smart wake [added `6b7016a2`, removed 2026-08-27], per-type Health write
   toggles) plus a four-track correctness audit whose fixes are itemized in §3.23/§3.27/§3.28.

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
        | (phone buzz-alarm saga, added then removed — see §3.9)
        v
    c5d17617  Remove the phone-driven alarm; native WHOOP 4.0 alarm is the only alarm
    46ce0a59  Headless background catch-up sync on iOS
    5f97731f  Fix devices-not-showing + battery-at-connect seed
    987983c3  Seed battery via the enableLiveNotifications funnel
    bce7c33a  Move strap battery indicator to the Devices tab
    42b0db85  Stop per-second Apple Health observer churn on iOS
    306c0db9  Add Diagnostics share buttons to headless Settings tab
    734a61f3  Publish nightly wrist-temperature mean to Apple Health
    be980611  Defer Apple Health sync while the strap is mid-backfill
    f62ff901  Make body-temperature write authorization actually fire and clear
    ec67f8a8  Award step-derived active calories into Apple Health's energy gaps
    2d70910f  docs: update FORK.md for wrist-temp + step-calorie Health work
    09ef58d6  Fix Apple Health HR write-back to read the active strap's HR union
    a3df2043  Scrub Android claims from shipped UI copy
    72b6f41c  Remove the Android client; finish the Apple-only fork restructure
    c59c7b2e  Award BMR resting calories into Apple Health's resting-energy gaps
    ca288cc9  Write resting-energy BMR fills unconditionally
    9938afac  Feed the BMR profile real height, age, and sex from HealthKit
    92510ef0  Sync Apple-Watch-style resting HR to Health instead of the nightly floor
    e6b7a6e2  Add Show firmware to the headless Devices tab's long-press menu
    e6fabe76  Fingerprint the analyze watermark over the canonical plus live devices
    75f5721c  Limit the add-device wizard to WHOOP band types
        |
        v
    e108c3ed  merge upstream/main (10.5.0) into local                      <- merge milestone
         (one unpinned docs-pin commit sits on top of this merge)
    a33b2b7d  Change bundle identifier to match current contributor
    a505e51f  Revert health sync defer during strap syncing which was mistakenly believed to distrupt strap sync
        |
        | (sleep-history editor + frontier arc, then the Aug-22/23 field-bug fixes,
        |  the Smart wake + Health-toggles features, and the four-track audit —
        |  full itemization in §3.20–3.28; condensed below)
        v
    f012c19a  Sleep history editor in Settings + data frontier “Data synced up to”   (§3.20/3.21)
    a7831939…e5a5edf5  Recompute button + owner/Health/missing-daily fixes            (§3.22)
    325e829a/d0170893  docs pins + ignore backups
    a3f1d2ca…fb80b262  Frontier fixes (edited-day precedence, no live-HR fallback,
                       honest recompute feedback, beforeTs tests)                    (§3.21)
    2682bb0c  Frontier stale-key fix: refresh on EVERY backfill edge + after adoption (§3.21)
    872f6058  Bank sleep sessions BEFORE dailies + orphaned-daily self-heal probe     (§3.23)
    f4d1ded0  Alarm readback decode: two-flag-byte layout on fw 41.17.6.0             (§3.24)
    bb470c1d/114129a9  Per-type Apple Health write toggles (8 types)                (§3.25)
    d7c66ad5  Sleep-history rows dated by WAKE day + Edited/Detected pill             (§3.20)
    b65d6d55  Backgrounded rescore window (8d) + zero-progress offload cut (25 s)     (§3.27)
    6b7016a2  Smart wake: light-sleep window before the alarm — REMOVED 2026-08-27    (§3.26)
    bb7b186e…4c7b4a81  Audit rounds 1–3: fork bugs (SmartWake self-baseline [removed with feature],
                       BGTask starvation, import slots) + upstream fixes
                       (tombstone order, watermark gating, PPG fingerprint,
                       DST bucketing, drain latch, heal race, sync read-half,
                       eviction guard, planBank) + wire-buffer hardening          (§3.28)
    6ab47c5b  Gate the nightly RHR floor behind #686 artifact checks                  (§3.17)
    768f60cf  Smart wake defers while an offload is active
        |
        | (PSG-measured stager loop, audit round 4, sleep-synced indicator,
        |  CK calibration docs — §3.29; then the Aug-24 audit-driven corrections
        |  and the drain-chain relaunch persistence — §3.30)
        v
    3215afd0…<relaunch fix>  §3.29/§3.30 arc
    <10.5.1 bump>  Release 10.5.1 (build 231): sleep-sync latency cluster          <- HEAD of `local`
```

Because the fork started as an unrelated history snapshot, the first upstream merge had to be forced
with `--allow-unrelated-histories`. **That is done.** From now on, a new upstream tag lands via a
normal `git merge` (see §7) — no special flag needed.

`local` = fork base (`3163dfdc`) + upstream 10.1.0 (`d4b7cc8a`), resolved and committed as
`ae9ed0df`, the fork feature chain on top to `75f5721c`, then the **10.5.0 merge** (`e108c3ed` ←
`upstream/main` `8ddfbe0e`). The August-2026 arc on top now runs through `768f60cf`: the Apple-only
restructure and HealthKit write work (§3.14–3.18), the sleep-history/frontier/recompute feature set
(§3.20–3.22), the field-bug hardening from two real-device reports (§3.23/§3.27), the Smart wake +
Health-toggle features (§3.25–3.26), and the four-track audit with its fix rounds (§3.28). Working
tree is clean at HEAD (build-generated `.xcstrings`/entitlements churn reverted before each commit).
`MARKETING_VERSION` is **10.5.0** / build **230** (adopted from upstream, `project.yml:20`).

---

## 3. Deliberate divergences from upstream `main`

`git diff main local` is large (~1000 files) because the Android client was removed (§3.18) and the
fork restructured; the decisions that matter on a merge are the local-only files and edits below.
Grouped by concern:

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
On a merge, `AppModel.swift` is **upstream base + three headless patches** (do not take it wholesale
"ours", because upstream's `SourceCoordinator` needs upstream's `polarDebugLoggingKey`):
- `refreshAfterCompletedBackfill()` does **not** call `await WidgetSnapshot.publish(from:)` (that
  type is stripped), but **does** keep `await healthWriteBack?()` under `#if os(iOS)` and now also
  `refreshSyncedDataFrontier()` (`§3.21` — `LiveState.lastSyncedDataTs` from `Repository`).
- `evaluateStrainTarget()` computes `target21` with a **statement-level** `#if os(macOS)`
  (`CoupledView.optimalStrainRange(...)?.lowerBound` on macOS, `let target21: Int? = nil` otherwise).
  Putting `#if` inside an argument list fails to compile ("Expected expression in list of
  expressions").
- Carries upstream `polarDebugLoggingKey` (`"noopPolarDebugLogging"`), required by upstream
  `SourceCoordinator.swift:309`.

### 3.6 `project.yml` (hand-merged; base = ours)
- Headless **target/dependency set preserved** — no `APP_GROUP_ID`, no widget/watch/LiveActivity/
  `StrandiOSShared` targets.
- `MARKETING_VERSION` = `10.5.0` / build `230` (`project.yml:20`, `CURRENT_PROJECT_VERSION:230`).
- Added upstream **PolarProtocol** package (global + `Strand` deps + `NOOPiOS` deps).
- Added iOS capabilities/plist keys adopted from upstream: background modes `location` + `fetch`,
  `BGTaskSchedulerPermittedIdentifiers: $(PRODUCT_BUNDLE_IDENTIFIER).debugexport` (+ `.sync` and
  `.healthwriteback` for background catch-up and Health write-back), `NSLocationWhenInUseUsageDescription`,
  `NSMotionUsageDescription`, `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`.
- `StrandTests` source excludes `WidgetSnapshotTests.swift` (that test targets the stripped
  `WidgetSnapshot`).

### 3.7 Adopted from upstream 10.1.0 (not fork-specific, just not to regress on next merge)
- HRV over-count collapse fix (#1008/#1118/#1331): `HRVAnalyzer.collapseOverCount`,
  `RrCoverageVerdict`, `classifyCoverage` (+ `HrvCollapseOverCountTests`).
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
and `HeadlessTabViews` (iOS). No schema/`.noopbak` change.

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
  iOS-only. Mirror the `BackfillTrigger` addition sink if upstream ever grows one.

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
    (`lastBatteryReadAt == nil`, reset on disconnect), keep-alive re-seeds at most every ~60 s.
    The old `keepAliveTick % 2 == 0` GET_BATTERY_LEVEL in the keep-alive tick
    was removed (the funnel now owns the 4.0 poll; keeping both doubled the cadence). Pending seeds are
    cancelled on disconnect (`batterySeedWorkItem?.cancel()`, ~4761).
- Upstream has **no** equivalent; this is fork iOS-side only. On a merge, watch for
     upstream re-adding a keep-alive-side 4.0 battery poll or re-introducing a bare 0x2A19 read for WHOOP 4.

### 3.12 Nightly wrist-temperature to Apple Health + mid-backfill defer + legacy share re-request (fork — iOS)
The fork publishes the WHOOP strap's worn nightly skin-temperature mean into Apple Health
(`734a61f3`, `be980611`, `f62ff901`), the current signature write workstream:

- **Analytics persist:** `IntelligenceEngine.swift` (~1351) persists the wear-gated
  nightly absolute mean (°C) to metricSeries as `skin_temp_mean` under the `-noop` computed device id.
  No schema migration (existing EAV).
- **The write (`writeVitals`, HealthKitBridge):** a `.bodyTemperature` sample (degreeCelsius,
  delete-then-write keyed `noop:<id>:bodyTemperature:<day>`, stamped `wake − 30 min` like the other
  vitals). `.appleSleepingWristTemperature` is Apple-Watch-reserved (the `writeDenied` #1366 crash
  guard), so `.bodyTemperature` is the writable slot. WHOOP 4.0 values are **provisional** (per-device
  anchor + slope, #938); 5/MG is exact centidegrees. Written as wrist-relative, never clinical.
- **Mid-backfill defer (RETIRED):** `isStrapBackfilling` closure on the bridge (default `{ false }`) and
  its `sync`/`writeBackAfterNewData` early-returns existed so an Apple Health pass could never race the
  chunk-by-chunk history offload (#1021). The defer was **disabled** by reverting that behaviour on
  2026-08-21 (`a505e51f`) — the closure remains wired but both guards read as no-ops today, and §4's
  "behind the `isStrapBackfilling()` defer" phrasing below is historical. The write-race concern it
  covered is now served by the forward-only cursors + last-48h rewrite window instead.
 - **Legacy share re-request:** a pre-update Health grant never asked for `.bodyTemperature` on its
   WRITE side, so it stayed `.notDetermined`. `requestPendingShareTypesIfNeeded()` (HealthKitBridge
   ~227) re-asks at foreground entry and at the **top** of `sync()` — auth asks run BEFORE the backfill
   gate because they never touch the store — throttled 120 s, counting ONLY `.notDetermined` write
   types. A `.sharingDenied` type is an answered "no" HealthKit never re-promotes and `writeVitals`
   already skips silently, so it must not keep the request alive (a permanently-useless "Request
   access" button). `needsWritePermission` (`refreshNeedsWritePermission`, ~69) is explicit `@Published`
   state recomputed on each auth/request/write path and on Sync-card `.onAppear` — SwiftUI cannot
   observe `authorizationStatus(for:)` directly.
 - **Beat-to-beat not shipped (future, see `docs/HEALTHKIT_HEARTBEAT_SERIES.md`):** writing raw R-R as `HKHeartbeatSeriesSample` via `HKHeartbeatSeriesBuilder` / `HKSeriesType.heartbeat()` is technically possible with the same `com.apple.developer.healthkit` entitlement — Apple reserve does not apply — but requires NOOP to supply beats from its own BLE sensor (WHOOP `rrInterval`, unbounded ~30k/night, `Reads.rrIntervals:206`). Watch PPG beats cannot be triggered on demand from iOS. Volume (`maximumCount` ~16k → ~26 shards/night for a 14-day backfill), HealthKit SDNN double-plot, iCloud replication, and the privacy invariant *“No sample of your heartbeat ever leaves the device”* mean any write must be opt-in default OFF behind a new `HealthWriteFeature` toggle. If revisited, the doc above is the handoff (read-only Watch series first, then conditional sleep-only write; cursor + 48 h window + `HKSource.default()` delete discipline like `writeHeartRate:1192`).

### 3.13 Step-derived active-calorie gap-fill into Apple Health (fork — iOS)
A watch-free iPhone records its step total (Motion & Fitness) but reports almost no
`activeEnergyBurned`, so the Move ring sits ~empty without an Apple Watch. `ec67f8a8` adds a gap-fill
that awards those days an estimate derived from the day's **own Health step count**:

- **Formula:** `Calories.estimateDayActiveKcalFromSteps(steps:bodyMassKg:)` in
  StrandAnalytics — `kcal = steps × 0.0005 × bodyMassKg` (Hatano, "10k steps ≈ 350 kcal for a 70 kg
  person"). Pinned by the `StepCaloriesTests` literals.
- **The write (`writeStepDerivedActiveEnergy`, HealthKitBridge ~1110, part of `writeBack`):** reads the
  window's FOREIGN steps, active energy and latest body mass via the shared `collect()`
  (`notNoopAuthored`, so NOOP's own energy never gates it), then for each civil day whose foreign
  `.activeEnergyBurned` < 25 kcal writes ONE `.activeEnergyBurned` sample spanning the day (today
  clamped to now, never future-dated). Estimates < 10 kcal are skipped; a FAILED read bails the whole
  pass rather than filling over real data. Dedup key `noop:<id>:active_kcal_steps:<day>`,
  delete-then-write source-scoped, so re-runs recompute the same keys and today's partial total heals.
- **Gap-fill only by design:** a day that already reports energy (Apple Watch, gym apps) is left
  untouched — the estimate can never double-count or overwrite real HR-derived exercise energy.
- Write path is iOS-only (Apple API). No store schema/`.noopbak` change.

### 3.14 WHOOP-only add-device wizard (fork — WHOOP-only scope)
`75f5721c` restricts `Strand/Screens/AddDeviceWizard.swift`'s type step to **WHOOP band types only**
(WHOOP 4.0 primary, WHOOP 5.0/MG experimental). Removed from the on-screen list: the generic
heart-rate-strap row (Polar/Wahoo/Coospo/Garmin HRM/Amazfit Helio), FTMS gym equipment, and the whole
experimental tier (Oura, Amazfit/Zepp, Mi Band, Garmin watch). The backing enum cases and the
per-type scan/connect code stay in place (unused) — only the picker shrinks, so this is one small
screen edit. Commit also carries the auto-stale `Localizable.xcstrings` additions for the removed
rows (revert that churn on build). iOS-exercisable; matching upstream's every-band list would violate
the fork's WHOOP-focused scope.

### 3.15 Analyze watermark fingerprints the canonical + live devices (fork — iOS)
`e6fabe76` fixes a **silent analysis-skip regression** in `Strand/Data/IntelligenceEngine.swift`. The
analyze pass skips re-scoring when nothing changed, gated on a UserDefaults "watermark"
(`analyzeWatermarkKey`). The key used to fingerprint ONLY the canonical `deviceId` (`my-whoop`). On a
remove+re-add (or any path that writes live raw under a fresh `whoop-<uuid>` id) the canonical id
stops changing while the strap's raw keeps landing under the new id, so the frozen watermark made
every idle tick AND every post-offload `skipIfUnchanged` rescore skip forever — a freshly-synced
night never got scored (banked days froze at the last forced pass). The key now fingerprints the SAME
union the day loop can score — the canonical id + every **non-archived** registry device —
as `id=count:maxTs|…` parts. Archived devices are excluded (their streams are never read). The
old single-id value differs from the new key, so the first pass after upgrade runs once (rescuing any
skipped nights) and then persists the union key. Validated on a real WHOOP 4.0.

**10.5.0 supersession (merge `e108c3ed`):** upstream #1392 shipped the same class of fix upstream-side —
`WhoopStore.Reads.hrFingerprint()`'s no-arg form (`Reads.swift:91`) fingerprints EVERY `hrSample` row
across all device ids (no `deviceId` filter), and `IntelligenceEngine`'s analyze/re-score gates
(`Strand/Data/IntelligenceEngine.swift:496–522`) now key on it via the same `analyzeWatermarkKey`
storage slot. The fork's union watermark was therefore **dropped on the merge**, not carried forward:
the upstream fingerprint covers the same ground (a re-added strap under a fresh `whoop-<uuid>` still
lands rows in `hrSample`, and it also sees Oura/Watch ids the fork's union did), so the watermark
still advances. Keep the upstream version; do not re-introduce the union key.

### 3.19 Adopted from upstream 10.5.0 — pinned so a later merge doesn't regress them
Not fork-specific, but each is a confirmed merge outcome worth pinning (all verified present and
green after the `e108c3ed` merge):
- **GRDB migration `v38-apple-step-hour`** (`WhoopStore/Database.swift:861`, store
  `AppleStepHourStore.swift`, `schema_oracle.json` updated) — the ONLY new migration 10.5.0 adds over
  the fork. Keep versioned ordering; never mutate.
- **Power saving (#477):** `BLEManager.setLowRefreshMode(_:)` + `lowRefreshMode` state
  (`Strand/BLE/BLEManager.swift:2628` / `:541`) with `baseBackfillInterval(lowRefresh:)` /
  `lowRefreshBackfillIntervalSeconds = 3600`. Upstream shipped the feature; the merge kept it
  wholesale except the keep-alive-side bare WHOOP 4.0 battery poll — §3.11 stays fork-owned.
- **`HealthWritebackBackgroundScheduler`** (`StrandiOS/Health/HealthWritebackBackgroundScheduler.swift`,
  wired in via `StrandiOSApp.swift` register/`updateSchedule`/cancel): BGTask id
  `$(PRODUCT_BUNDLE_IDENTIFIER).healthwriteback`; no-op when auth is missing (`updateSchedule` cancels);
  success = `writeBackAfterNewData()` Bool. Pairs with — and must not be mistaken for — the fork's own
  `.sync` background catch-up (§3.10).
- **Analytics/UI additions with their own package tests** (took THEIRS, no fork surgery):
  `ReadinessTrainingLoad`, `SleepHeartRateContrast`, `AnalyzeRecentDayCache`, `RrEmissionStats`,
  `DaytimeBaselines` (daytime-stress fold), the BreathProtocol catalog, respiratory-rate compute bits,
  and the OuraProtocol `EventTags.swift` 4-line change.
- **Merge repairs ride inside `e108c3ed`** (don't re-fix): `TodayHistoryWideCache.vo2maxToday` —
  upstream's 10.5.0 struct lacks the fork's #1391 member (`Strand/Data/PageCacheModels.swift`) — and
  the `highResQuantityWriteIds` array body, re-filled with the HR/energy/distance/temp write ids
  (`StrandiOS/Health/HealthKitBridge.swift:165`).

### 3.16 Anthropometric BMR rest-energy fill into Apple Health (fork — iOS)
A watch-free iPhone reports little `basalEnergyBurned`, so the Resting Energy ring stays empty. The
fork fills each civil day in the write-back window:
- `Calories.estimateDayRestingKcal(profile:)` (`Packages/StrandAnalytics/…/WorkoutDetector.swift`) —
  the revised Harris-Benedict BMR for the profile extended to 24 h — is the quantity written to
  `.basalEnergyBurned` (deliberately NOT `estimateDayCalories`, whose total includes the Keytel active
  rate and would double-bill exercise under the resting label). Pinned by `DayCaloriesTests`.
- `HealthKitBridge.writeRestingEnergy` writes one **midnight-anchored** sample per civil day, dedup
  key `noop:<noopDeviceId>:resting_kcal:<day>`, delete-then-write scoped to NOOP's source. Body mass,
  height, age and sex come from HealthKit (`9938afac`), profile defaults only as fallback.
- `ca288cc9` writes the fill **unconditionally**: the overlap-aware foreign-read gate (25 kcal floor +
  skip/retract) could never see Apple's own opaque in-app resting estimates — those are not HealthKit
  samples — so it gated nothing real while adding a failed-query path. Health resolves overlapping
  cumulative samples by source precedence anyway, so a device-measured day is governed by that source.
Companion to the §3.13 active-energy gap-fill; write path is iOS-only, no schema/`.noopbak` change.

### 3.17 Apple-Watch-style resting HR → Health + Show-firmware menu (fork — iOS)
- `92510ef0` adds `Packages/StrandAnalytics/…/AppleStyleRestingHR.swift` (fork-side; no Kotlin twin —
  do not mirror back) and switches the `.restingHeartRate` write in `writeVitals` from NOOP's nightly
  5-min rolling-mean floor to an **Apple-Watch-style daily resting HR**: the lowest mean over any
  in-bed 30-minute window backed by `minCoverageFraction` of its wall time in heart-rate data, the
  spans taken from the sleep stager's detected in-bed windows. The two definitions stay honest and
  separate — NOOP's `restingHr` floor is what recovery/strain/charge score from; the Apple-style
  figure is what a watch-free user's Health resting ring expects. Clean-room from Apple's published
  description (in-bed, stillness-correlated, low sustained average); explicitly hedged as an
  approximate gap-fill, overridden by real Apple Watch data via Health source precedence.
- `e6b7a6e2` adds a "Show firmware" action to the headless iOS Devices tab's long-press menu.
- **`6ab47c5b` (2026-08-23): the internal floor is now artifact-gated.** `SleepStager.sessionRestingHR`
  — the nightly `restingHr` NOOP's recovery/strain/charge score from, and the Health fallback when
  the Apple-style figure can't be computed — DELEGATES to `RecoveryScorer.restingHR`, adopting its
  #686 gates (a bin wins the floor only at ≥5 samples AND ≥25 bpm; sparse windows keep the legacy
  fallback). Previously one dropout beat alone in a sparse bin became the night's RHR. The two
  definitions REMAIN separate: `.restingHeartRate` in Health is still the Apple-style windowed
  average; only the internal floor (and that fallback) gained artifact protection.

### 3.18 Android client removed / Apple-only restructure (fork — done 2026-08-18)
`72b6f41c` removed the entire Gradle/Kotlin tree: the repo is now the macOS reference app plus the
NOOPiOS sideload build over shared Swift packages (the structural change behind CLAUDE.md's
"single-platform contract" — there is no Android twin to keep byte-identical with any more). Related
restructure-era commits: `a3df2043` scrubbed the last user-facing strings that named Android as a
supported platform (WHOOP 5/MG deep-data + ECG gates, CSV import/export copy); `09ef58d6` fixed Apple
Health HR write-back to read the **active strap's** HR union — the bridge had pinned the canonical
`my-whoop` id captured at init, while the #814 read spine re-points reads at the active strap, so HR
writes could go stale after a device change. No Kotlin mirrors exist anymore; the parity/byte-twin
language elsewhere in this doc now refers to contract stability only.

### 3.23 Sleep-session bank ordering + orphaned-daily self-heal (fork — 2026-08-22)
Field report: a scored daily (476 min) + `skin_temp_mean` persisted with **zero** `sleepSession` rows
for that wake-day — Apple Health got no sleep and vitals fell back to the noon stamp. Detection and
the store upsert both reproduce fine in isolation; the failure class is a pass killed between its two
write phases (dailies at `persistComputedScores`, sessions later), after which the watermark gate
(`hrFingerprint()`) skips every re-score forever because raw HR never moves again. Two structural
guards, both fork-side:
- **Bank-before-scores ORDER CONTRACT**: the #318/#68 suppression filter → `upsertSleepSessions` →
  per-epoch motion/band-state persists now run BEFORE `persistComputedScores`. A mid-pass kill can no
  longer strand dailies without their session rows. Strap-log lines added:
  `sleep-bank(#318/#68): suppressed …` and `sleep-bank: banked N session(s) under …`.
- **Watermark-gate orphan probe**: both skip paths (idle tick; post-offload `skipIfUnchanged`) first
  run `hasOrphanedSleepDaily(store:)` — recent computed dailies carrying `totalSleepMin > 0` whose
  wake-day holds NO stored session across any owning namespace (`-noop`, active, canonical,
  wearable-import, apple-health), excluding days explained by an edit or an overlapping dismissed span.
  When found, ONE healing pass is forced instead of the skip (throttled to once / 10 min;
  `sleep-heal:` strap-log line). This heals an already-orphaned store on the next launch with no
  hardware needed.
Merge note: upstream may reorder/rewrite this region (#1005 cache, heal #899/#1248 all live here);
keep BOTH guards when resolving.

### 3.20 Sleep history editor in Settings (fork)
Re-uses the existing durable `SleepTimeEditor` (`SleepView` hero pencil, `Repository.editSleepTimes` → `applySleepEdit` → `SleepWindowReclip`/`restageFromRaw`, `IntelligenceEngine.analyzeRecent`, `SleepEditGuard.clampedEditWindow`/`autoCorrectedBed`/`isDisjoint`) but makes it discoverable for **every** recorded night, not just last night:
- `Strand/Screens/SleepHistorySettingsView.swift` (macOS, `ScreenScaffold`/`NoopCard`) and `StrandiOS/App/SleepHistorySettingsView.swift` (iOS, `List` — `Strand/Screens` is excluded from `NOOPiOS`, so a shared file would miss `ScreenScaffold`) — lists `repo.allSleepSessions()` newest-first, row = `effectiveStartTs–endTs` + `Edited/Detected`, **Edit** re-opens the same sheet that stages from raw and survives the next sync (`userEdited` flag + overlap guard).
- `SettingsView.sleepHistoryCard` (macOS) + `HeadlessTabViews.SettingsTab` “Sleep history” `Section` (iOS) — `NavigationLink` with `repo`/`intelligence` env.
- No new store/schema, no health write on this path (the durable edit + re-score is the contract; Health is a separate concern). Kept after the vital re-score revert — the menu stays, the re-score stays upstream’s.

### 3.21 Data frontier “Data synced up to” (fork — fixes `lastSyncedAt` never moving)
`lastSyncedAt` is wall time of the last `HISTORY_COMPLETE`; a 4.0 that hands over 17 k rows then times out (`reason == "timeout"` with `rows>0`, `#1466` — now “idle-timeout after rows=…” not “stalled”) never stamps it, so the Today/Live/MenuBar chips stayed stale through partial syncs. New frontier:
- `WhoopStore.Reads.latestHRSampleTs(deviceId:beforeTs:)` + `Collector.latestHRSampleTs(beforeTs:)` — `MAX(ts) WHERE ts < before` over `hrSample`+`ppgHrSample` (keeps `MIN/MAX` index optimization) to exclude live `0x2A37` HR.
- `Repository.latestSyncedHRTimestamp(excluding 90s)` — strict-bound MAX over `importedReadIds` (`ts < now-90`). **No unfiltered fallback**: nil means nothing is banked past the live buffer, and falling back would leak live HR into "data synced up to".
- `LiveState.lastSyncedDataTs: Int?` (`UserDefaults lastSyncedDataTs`, restored in both `BLEManager` inits) — recomputed by `AppModel.refreshSyncedDataFrontier()` (union query + monotonic persist) from FOUR triggers: app init, `refreshAfterCompletedBackfill`, **every** `live.$backfilling` false-edge debounced 2 s (complete, timeout and caught-up-empty exits alike — the old `persistedSensorRows > 0` gate froze the chip on a caught-up strap), and after each read-spine adoption in `adoptActiveDevice` (repairs the init-vs-adoption race that once persisted a canonical-only, days-stale frontier). The per-exit collector task was removed — single-id and gated, strictly weaker than the union edge.
- Every surface that showed `lastSyncedAt` now prefers the frontier: `TodayView.StrapSyncRow` → “Data synced up to {relativeAgo(ts)}”, `RecordingState.dataSynced`, `SyncChipState`, `HealthView`, `LiquidTodayView`, `MenuBarContent`, `HeadlessTabViews.strapSyncLine` (adds “(data)”), `LiveView` History tile. Live HR streaming in the last 90 s is intentionally hidden — historical `hrSample` frontier advances only when the strap’s history lands.

### 3.22 Recompute edited-night vitals on demand (fork)
Sleep edits re-staged stages (`restageFromRaw`/`SleepWindowReclip`) and fixed `sleepEditedDaily` totals, but `DailyMetric` vitals (`restingHr` 5-min floor for recovery, `avgHrv`/`avgSdnn` weighted, `respRate` median, `skinMean` wear-gated) stayed from the original detected window. New on-demand path (no new math, re-uses the fork’s engines):
- `IntelligenceEngine.recomputeMetricsForEditedNights()` — groups `userEdited` `CachedSleepSession` by wake-day (`AnalyticsEngine.dayString(endTs)`), loads that day’s `DailyMetric` + detected sessions, resolves HR owner (`readOwnerByDay` or `activeDeviceId`), fetches HR/RR/skin in `[minEffectiveStart-1h, maxEnd+1h]` and per-session `SessionRestingHR`/`sessionAvgHRV`/`sessionHrvWindows` (deep vs whole via `hrvWindow`), `sdnnIndex`, `respRateFromRR` (median), `wornNightlySkinTempC` (family `forRegistryDevice` + per-device `Whoop4SkinTemp.deviceAnchorRaw` for `.whoop4`). Rebuilds `DailyMetric` via `withVitals` and `skin_temp_mean` `MetricPoint`, upserts under `deviceId + "-noop"` then `repo.refresh()`. Exposed `SleepStager.*`/`HRVAnalyzer.median`/`sdnnIndex`/`AnalyticsEngine.wornNightlySkinTempC` as `public` without changing formulas.
- UI: `SleepHistorySettingsView` (both macOS `ScreenScaffold/NoopCard` + iOS `List`) top card “Recompute metrics for edited nights” (`arrow.triangle.2.circlepath`) → `await intelligence.recomputeMetricsForEditedNights()` (returns a `RecomputeReport`: `editedDays` / `daysRecomputed`, surfaced honestly — “no edited nights”, “no usable data”, or the recomputed count; macOS never claims a Health push) → `healthForceWriteBack` (`forceWriteBackAfterNewData` bypassing 30 s throttle, `days: 30`, force propagated through `finishHealthPass`/`writeBackPendingForce`) so Health’s next `writeVitals` (still `wake-30m`, `AppleStyleRestingHR` for Health RHR) lands the new `avgSdnn ?? avgHrv`/`respRate`/`skinMean` immediately.
- **Merge-guard — edited-day precedence in `writeVitals`:** the dailies union is normally *imported overrides computed*, but a day holding a `userEdited` session keeps its COMPUTED row (that row is what this recompute wrote); without this the imported CSV daily would silently discard the correction at Health-write time. Same rule as the `sleepsByStart` userEdited preference; both must survive a merge.

### 3.24 Alarm readback decode: two-flag-byte layout (fork fix, 2026-08-22)
Field capture on fw 41.17.6.0: GET_ALARM_TIME answers `[01 01][u32 LE epoch]…` — TWO leading flag
bytes, epoch at offset **2**. The decoder only knew offsets 1 and 0, so every readback decoded the
second flag byte into the epoch → year **2043** → #34's "register corrupted / needs a reset" warning
and a daily-growing rejectStreak, while the strap had stored and fired the alarm correctly all along
(user-confirmed: works every day). Fix (`FrameRouter.armedAlarmEpoch`, pure): candidate list over
offsets {2 when `01 01` prefix, 1 when `01` prefix, 0 bare}, plausibility-gated; an optional
`sentEpoch` (what we armed) makes the ±120 s-nearest candidate win over shape order;
`readbackReportsNoAlarm` mirrors the offset-2 sentinel. Log line says **VERIFIED** when readback ≈ sent.
Merge guard: upstream owns this file — if a merge reshapes the decoder, re-check the two-flag-byte
fixture in `AlarmReadbackDecodeTests` still pins the true epoch (1787492700). Upstream #34 likely
reproduces as this parse bug on current firmware, not register corruption.

---

### 3.25 Per-type Apple Health write toggles (fork — iOS)
Settings › Apple Health exposes one toggle per synced data type; the bridge reads the same keys at
the single `writeBack` funnel, so every outbound path obeys them (auto write-back, manual "Sync now",
the §3.22 force pass). Store: `StrandiOS/Health/HealthWritePrefs.swift` (`HealthWriteFeature`, keys
`healthWrite.<raw>`, **all default ON**). Features: `sleep`, `heartRate`, `workouts`,
`restingHeartRate`, `hrvSdnn`, `respiratoryRate`, `wristTemp`, `stepActiveKcal`,
`bmrRestingKcal`. Workouts and blood oxygen are deliberately NOT toggleable — they always
write when authorized.
- **Skip-future-only semantics**: a disabled type stops being written; already-synced samples stay
  in Apple Health and re-enabling resumes on the next pass. Authorization is unaffected (all write
  types still requested up-front) — toggles are an app-level gate, not a permission change.
- **HR-cursor caution**: the `.heartRate` gate sits BEFORE the `hkHRWriteCursor.v1.<deviceId>` read,
  so a disabled stretch never consumes the 48 h rewrite window — re-enabling backfills the gap.
- Vitals gate per-`add()` inside `writeVitals`; session reads + wake-stamping stay unconditional so
  partial selections keep correct timestamps.
- UI: headless Settings tab "Apple Health" section (10 rows) + a Sync-tab hint line when any type is
  off (`HealthWriteFeature.disabledCount`). iOS-only by construction (bridge has no macOS surface).
Merge guard: if upstream ever ships its own Health write settings, map or rename keys deliberately —
do not let two preference systems race on the same writers.

### 3.26 Smart wake — light-sleep window (fork, EXPERIMENTAL) — REMOVED 2026-08-27
Experimental HR-only light-sleep window (`6b7016a2` + `bb7b186e` + `768f60cf`, `Strand/System/SmartWakeEvaluator.swift` + `StrandTests/SmartWakeEvaluatorTests.swift` + `AppModel` 60 s watcher + `BehaviorStore` `behavior.smartWakeEnabled`/`smartWakeWindowMin`/`smartWakeFiredFor` + `HeadlessTabViews` Settings section) was removed. The native WHOOP 4.0 firmware alarm (`FORK.md §3.9`, `BehaviorStore` `smartAlarmEnabled/Minutes/Weekdays`, `AppModel.applySmartAlarm`) remains the **only** alarm — it fires even when the phone is asleep or NOOP is closed. If a light-sleep heuristic is revisited, start from `docs/HEALTHKIT_HEARTBEAT_SERIES.md` and the removed evaluator's git history, not from a re-added fork of the same HR heuristic.

### 3.27 Backgrounded rescore window + zero-progress offload stall guard (fork, 2026-08-23; corrected 2026-08-24)
Second field report (Aug 23): raw for the night WAS banked, but no pass ever completed and Apple
Health went fully silent. Strap-log forensics: the app process died and relaunched every ~20–40 s
(`Restored CONNECTED peripheral` ×N), each relaunch restarting a cold full-window analysis pass that
jetsamed before finishing (backgrounded memory ceiling ≪ a cold 21-day pass's working set on a
2.7 M-row store) — so no daily was ever scored, and each silent SEND_HISTORICAL_DATA (strap handed
over ZERO chunks; ring wedged per #689) outlived every process because its 60 s watchdog timer kept
dying with them. **Correction (2026-08-24):** the original write-up blamed §3.12's mid-backfill
defer for the Health silence, but that defer had already been disabled (`a505e51f`, Aug 21) — the
mechanism below retains independent value (unsets UI state, engages empty-offload backoff), and the
§3.12 defer is retired regardless (see above).
- `AppModel.autoRescoreMaxDays` — AUTOMATIC passes (idle tick + post-offload) run `maxDays: 8`
  backgrounded (`UIApplication.applicationState != .active`) vs 21 foreground; explicit paths (edit /
  import / recompute / heal) keep the full window. Recent nights are what Health writes back anyway.
- `BLEManager.backfillZeroProgressTimeoutSeconds = 25` — an offload session with ZERO persisted rows
  is cut in 25 s (reason `timeout-no-data`) instead of 60 s, so a silent strap unsets `backfilling`
  fast even inside short-lived processes. The exit reason routes through the same branches as a
  plain timeout: TestCentre stall classification, WHOOP-4 honest sync-error / WHOOP-5 empty-offload
  streak, and auto-continue eligibility (its internal guards still stop it spinning on rows==0).
Merge guard: upstream owns both call sites and the watchdog — if reshaped, re-add the backgrounded
window distinction and the zero-progress arm.

### 3.28 Audit hardening rounds (fork, 2026-08-23)
Full four-agent audit of the NOOPiOS build surface (concurrency/lifecycle, crashers, store/SQL,
analytics math) produced 24 findings; 19 inherited from upstream, ~5 fork-introduced (all fixed:
SmartWake self-baseline [feature removed 2026-08-27], BackgroundSync expiration starvation, import-slot clobber). Post-audit
correctness rounds landed:
- **Round 2** (#dst-bucketing `d0a7c7c3`, drain-latch `f210ca10`, heal-clear race `fea6f8ce`,
  sync read-half coalesce `ba0499f2`, eviction-vs-skipped-days `7f086156`, unconditional planBank
  `b224b076`).
- **Round 3 defensive bundle**: Framing sub-minimum SOF resync, FrameRouter crc32-trailer room guard
  on both payload slicers, PostHooks negative-dataLen fallback, battery-probe slice floor,
  SleepStager.mergePeriods source-identity fix (bridges could stitch two active periods under a
  stale stage label), Oura DC accumulator clamp.
Merge guards: hrFingerprint now coalesces ppgHrSample (`f457eece`) — upstream reshaping it must keep
the union; watermark advance gated on write success (`ff35a087`); tombstone written only after a
confirmed delete (`8ac4253e`). All three change upstream-owned semantics deliberately.

### 3.29 Sleep-stager accuracy loop: study-backed terms measured against PSG (fork, 2026-08-24)
Two a-priori, literature-derived candidate terms were added to `SleepStagerV2` and each attributed solo
against human-scored PSG (`Tools/SleepPSG`, PhysioNet sleep-accel, 31 subjects / 26 773 epochs):
- **KEPT — late-night wake ramp** (`71eccb9a`): awake emission += `0.5 · max(0, c−0.70)/0.30`. Basis:
  wake propensity rises across the sleep episode (Dijk & Czeisler 1994 Neurosci Lett 166:63–68;
  Dijk & Czeisler 1995 J Neurosci 15:3526); PSG wake-bout count ~1.4× higher in the last two hours
  (Lo et al. 2002 Physica A 306:209–16). Measured in-run: κ 0.363 → 0.365, wake sensitivity 30.84 →
  31.41 %, pooled wake bias −4.92 → −4.78 pp; deep/REM fractions byte-identical.
- **REJECTED — deep-HR z term** (candidate −0.4, shipped pinned at 0.0): κ 0.365 → 0.329 and pooled deep
  bias +5.17 → +7.62 pp. The documented N3-lowest-HR ordering (PMID 24293767 / PMC3299415 / PMID
  7895347) does not survive within-night z-scoring as a discriminator among gate-eligible flat epochs —
  it pulled light into deep. The constant stays named-at-zero with the measurement recorded on it;
  the harness reproduces it as `Variants.deepHRZTerm`.
Final shipped recipe vs truth: **κ 0.365**, accuracy 59.8 %, deep F1 0.498, all four stage-fraction
biases ≤ ~5 pp. `PortValidation` PASS (12 377/12 377 epoch labels). Upstream retuning any V2 emission
must re-run this harness before shipping — the variant table is the decision instrument, κ alone is
not (§ #437 lesson).

### 3.30 Audit-driven staging corrections (fork, 2026-08-24)
A diff-level audit of every Aug-22+ sleep commit found the claims accurate but surfaced real defects
the messages did not mention; all fixed:
- **Wake ramp no longer votes on sleep onset** (`SleepStagerV2` pass 1): pass 1 exists to locate onset
  with the recipe validated against PSG (bias −3.8 min / MAE 7.4 min), but the ramp rode along in its
  emissions — on nights whose first sustained sleep run begins past c=0.70 it could delay or destroy
  that run and mis-anchor the pass-2 REM-latency guard. The ramp is now added in pass 2 only
  (`cyclePrior(includeWakeRamp:)` + `wakeRampTerm`); measured output is byte-identical (κ 0.365,
  accuracy 59.78 % reproduced). Medical basis: Dijk & Czeisler describe rising wake propensity WITHIN
  an established sleep episode — WASO, not sleep-onset latency.
- **Comment/formula contradictions fixed** (#705 scaling doubles at ≥75 % sparse, not "≥50 %" as one
  comment claimed; MA window = 3 breath cycles at 12 brpm, not "1.5"); documented that scaling
  `hrvarHi` also tightens the no-resp REM-fallback path; restored the deleted dense-cardiac CONTRAST
  assertion in the #705 golden so the fixture provably still sits on the decision boundary.
- **`timeout-no-data` routed** through all three `exitBackfilling` reason branches (TestCentre stall
  wording, WHOOP-4 sync-error / WHOOP-5 empty-offload streak, auto-continue eligibility) and the
  zero-progress verdict is now taken at FIRE time; §3.27/§3.12 corrected for the already-reverted
  HealthKit defer (`a505e51f`).
- **DST boundary fixes** (`IntelligenceEngine`): `sleepReadWindowEnd` derives the next LOCAL civil
  midnight via `startOfDay(dayStart + 30 h)` instead of a naive +86 400 step (a fall-back day's read
  window ended 1 h early, dropping the repeated hour from the night; spring-forward overshot);
  the day walk labels each day by its NOON instant, fixing the fall-back-morning anchor that keyed
  today as yesterday. Pinned by `SleepReadWindowDSTTests` (NY 25 h / 23 h days).
- **Hygiene**: production-dead `isCardiacSparse`/`cardiacSparseEpochFrac` and the superseded bulk
  `recomputeMetricsForEditedNights` removed; the orphan probe now also scans the Xiaomi import slot
  and live Oura/Huami registry namespaces (missing them caused false-positive heal churn).

### 3.31 Deep/light rebalance measured against PSG (fork, 2026-08-24, `e73d6c02`)
User-visible "light under-reported" traced to the deep over-call's mirror: pooled biases were
deep +5.17 pp / light −4.60 pp — one misallocation. Five single-lever candidates (gate threshold
0.20/0.22, gate slope 8, prior 0.15, sticky self-loop 0.80) plus two additivity probes were measured
via `Tools/SleepPSG --section variants`; the winner ships both halves:
- `priorDeep` log(0.18) → **log(0.15)** — adult-N3 population low end (Ohayon 2004; Lancet Respir Med
  2019 norms);
- `deepGateThresh` 0.25 → **0.20** — restored to the recipe's own documented pre-promotion value.
Measured: **κ 0.365 → 0.377**, accuracy 61.8 %, deep bias **+5.17 → +0.09 pp** (13.85 % predicted vs
13.76 % true), light F1 0.623 → 0.691; wake/REM byte-stable. Losing levers remain as harness variants.
On the reporter's own Aug-24 night: light 174 → 183 min, deep 132 → 124 min. Upstream retuning priors
or the deep gate must re-run the harness first (§3.29 rule).

### 3.32 External comparator: Openstrap Edge's stager measured and rejected (fork, 2026-08-24)
A claim that Edge's sleep engine (vendored app `edge-0.9.28/`; engine lives in its git dep
`OpenStrap/analytics` @ `d9362a6`, MIT) out-staged NOOP's was tested on the harness instrument:
a verbatim Swift port of `cardio_stager.dart` (`Tools/SleepPSG/Sources/sleeppsg/EdgeStager.swift`,
cold-start, no R-R — the same feed the shipped recipe gets here) scored against the incumbent row.
**Result: κ 0.184 vs 0.377, REM F1 0.395 vs 0.577, deep bias −11.74 pp (deep ≈ erased without
beats), latency MAE 61.6 vs 49.9.** Consistent with Edge's own documented held-out ceiling
(κ 0.132 on DREAMT *with* beats; cutoffs proportion-calibrated by design, "NOT calibrated to
maximise kappa"). Claim rejected; the comparator stays as a permanent variant row
(`edge-cardio`) so any future revival of the claim can be re-checked in one command.
**DREAMT confirmation (same day)**: after the reporter supplied PhysioNet `data_64Hz`
(100 nights, wrist PPG-derived HR + IBI beats + 30 s PSG labels), a dedicated runner scored
BOTH engines on identical inputs *with beats* — Edge's preferred condition: shipped V2
**κ 0.207** (acc 52.0 %, subj κμ 0.203) vs Edge **κ 0.130** (acc 44.4 %, subj κμ 0.126;
reproducing Edge's own published 0.128–0.132). All four per-stage F1s favor the shipped
recipe (wake .354/.296, light .651/.602, deep .222/.161, REM .359/.246). Neither recipe's
coefficients were tuned to this corpus. Integration remains rejected; the comparison is
closed on open-data (no-beats), vendor-self-reported (beats), and independently-measured
(beats) evidence alike.

### 3.33 Field regression: the freshest night stops computing until a pass survives (fork, 2026-08-25)

One install reported, daily since the 10.5 line: **last night's sleep never appears** (the
wake-day == today row). Store forensics on the exported `.noopbak` showed raw rows landing every
day while **zero scoring writes of any kind persisted** past the last pre-update pass (provenance,
`metricSeries`, sessions and dailies all stop at 2026-08-24) — so sync worked and analysis did not.
The strap log showed forced rescores firing at every connect and app relaunches spaced ~60–90 s,
right around a full pass's duration.

Method: the backup is a ZIP of the SQLite store, so the whole pipeline was reproduced locally
through `WhoopStore` + `AnalyticsEngine` against the export itself — same owner resolution, read
windows (`sleepReadWindowEnd`), wrist-interval pairing, V2 staging, tz. Detection scored the
"missing" night exactly (`00:01→09:05`, 544 min, eff 0.925; full 8-day pass ≈14 s on an M-series).
Analysis was never the bug: the failure class is that **every scoring write landed only at the end**
of a multi-day pass, so any pass that lost its runtime window mid-flight — background suspension
after a short BLE connect, a relaunch storm each restarting the pass, jetsam — banked nothing, and
the casualty was always the morning-fresh night.

Fixes shipped:

- **Mid-scan early-bank of the newest day** (`41278d91`): the scan walks newest-first, so the
  #318/#68 suppression windows are resolved before the scan task and the first walked day upserts
  its kept sessions plus a provisional daily immediately after its own scoring — on the fresh-scan
  route and the cache-hit route alike. A pass killed anywhere later has already banked last night;
  the end-of-pass writes still refine recovery/edit-folds idempotently over the same keys. An
  early-bank persistence failure gates the analyze watermark exactly like an end-of-pass one
  (threaded back through the scan tuple). A kill *during* today's own ~seconds-long scan still banks
  nothing by construction — the phase-timing lines decide that case from a field export.
- **Edit-fold namespace gap** (`f4e1d713`): `selfHealEditedStages` read user-edited rows from the
  singular active-derived `<active>-noop` source; after a strap re-add (#814) that source is empty
  while edited history sits under canonical `my-whoop-noop`, so the nightly edit-fold saw zero edits
  (observed: 2026-08-21 carried 170 min deep in the session vs 132.5 in the daily row). The heal now
  walks the computed UNION, healing rows in their own namespace, and the single-day recompute folds
  edited stage totals through the same aggregate.

### 3.34 Observability + backup hardening from the same install (fork, 2026-08-25)

- **Alarm-fire observability** (`38b071b8`): the strap fired 12 times (event 57, haptics included)
  while the debug export said "Last fired: never observed" — the live-only UserDefaults stamp
  misses fires the app slept through, which backfill then banks as event rows. The diagnostics
  header now reports the newest banked STRAP/APP_DRIVEN_ALARM_EXECUTED too, tagged `(banked)`;
  observability only.
- **Backup folder bookmark** (`6f2a6bf8`): the picker returned a URL but `bookmarkData` threw,
  leaving auto-backup silently unconfigured ("picked … bookmark FAILED", "none chosen").
  `saveFolder` records the thrown error for the export and, on iOS, falls back to NOOP's own
  Documents/Backups folder (#52 mechanism) so backups run.
- Small honesty fixes: the u32-max drain-trim sentinel prints as `u32max(no-trim)`; the REM-funnel
  documents that its counts scope to gated epochs, not the smoothed nightly total; the sync chip's
  sub-minute token is `<1m`, not `now` (which rendered "Synced now ago"); two long-wrong test
  fixtures repaired (`SleepReadWindowTests` epoch/DST shape, verified green with the function
  unchanged).

### 3.35 Remove incorrect data — durable per-day vitals purge (fork, 2026-09-02)
Settings › "Remove incorrect data" (iOS `VitalCorrectionView`, macOS `VitalCorrectionSettingsView`)
purges ONE nightly reading — Resting HR, HRV/SDNN, Respiratory rate, Blood oxygen, Skin temperature
(mean + deviation), Sleep performance — from NOOP **and** Apple Health, durably like a sleep edit:
- **Store:** `Repository.purgeVitalCell` nulls the DailyMetric column(s) (row kept — sleep stays) and
  deletes the metricSeries point(s) across every computed `-noop` namespace, then persists a
  `day|key` token (`vitals.dismissedCells`, `Strand/Data/DismissedVitals.swift` — no migration, same
  rule as dismissed sleep/workout spans). `DismissedVitalsTests` pins tokens/mapping.
- **No regrow:** `IntelligenceEngine` filters `dailies` + `restPoints` through the token set before
  `persistComputedScores`, and `earlyBankNewestDay` + `recomputeMetrics(forWakeDay:)` apply the same
  guard — a purged cell is not regenerated by the next pass. `allowVitalReDetection` lifts the token
  so the next pass re-derives it from raw.
- **Health:** the same Settings action calls `HealthKitBridge.deleteVitalCellFromHealth` (source-scoped
  delete of our `noop:<id>:<HK id>:<day>` sample; `sleepPerf` has no Health sample), and `writeVitals`
  skips suppressed cells so the next `writeBack` does not rewrite them. Motivated by the 2026-09-02
  hot-room skin-temp plateau (`41.7 °C` worn all night, HR flat) — now removable without deleting sleep.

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
   computed (`-noop`) dailies union imported (`noopDeviceId`) rows — **imported override, except a day
   holding a `userEdited` session keeps its computed row** (§3.22 recompute guard):
   - `.restingHeartRate` (bpm) — the **Apple-Watch-style** value (`AppleStyleRestingHR`, §3.17),
     not NOOP's nightly 5-min floor
   - `.heartRateVariabilitySDNN` — genuine SDNN (`avgSdnn`) when present, RMSSD `avgHrv` fallback
   - `.oxygenSaturation` (0–1)
   - `.respiratoryRate` (breaths/min)
   - `.bodyTemperature` (°C, from the persisted `skin_temp_mean`) — the §3.12 fork addition
5. **Step-derived active energy** — `writeStepDerivedActiveEnergy` (`~1110`, §3.13): one
   `.activeEnergyBurned` sample per day, but only GAP-FILLED — days whose FOREIGN active energy is
   already ≥ `activeEnergyGapFillFloorKcal` (25) or whose estimate is `< activeEnergyMinWriteKcal`
   (10) are skipped.
6. **BMR resting energy** — `writeRestingEnergy` (`~1253`, §3.16): one **midnight-anchored**
   `.basalEnergyBurned` sample per day written **unconditionally** — `Calories.estimateDayRestingKcal`
   (revised Harris–Benedict BMR × 24 h from the Health-derived profile). Dedup key
   `noop:<noopDeviceId>:resting_kcal:<day>`, delete-then-write scoped to NOOP's source; Health's own
   source precedence governs a day a real device measured.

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
workouts per `startTs:sport`, step-derived energy per-day; HR only rewrites its 48 h window. The Sync
card's "Last synced" stamps + persists (`hkLastSyncAt.v1`) at the `writeBack` SUCCESS funnel — the one
choke point all three callers share — and is restored in the bridge init, so it survives relaunch and
reflects auto/force passes too (a throttled skip never stamps).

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
- **iOS-only — no platform twin.** There is no Android client anymore; a change applies to the Apple
  codebase alone. The durable, version-crossing contracts survive: `.noopbak` whitelist keys + JSON
  kinds stay versioned and tested (only Int/Double/String cross the wire), hashes/dedup keys stored in
  or read from a backup use a stable algorithm (FNV-1a over UTF-16 code units, never `hashValue`), and
  GRDB migrations stay versioned + pinned with tests.
- **Design system is law** — tokens only (`StrandPalette`/`StrandFont`). No hardcoded colors/fonts/spacing.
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
      Also confirm BOTH `userEdited`-precedence guards survived: `sleepsByStart` and the `writeVitals`
      edited-day dailies exception (§3.22) — upstream's unconditional imported-override must not return.
    - **Add-device wizard (§3.14)**: confirm `AddDeviceWizard.typeStep` still exposes WHOOP 4.0 +
      WHOOP 5.0/MG ONLY. Upstream re-introducing the HR-strap / FTMS-gym / experimental-band rows
      violates the fork's WHOOP-only scope; the backing enum cases may stay, only the list must shrink.
    - **Analyze watermark (§3.15)**: confirm `IntelligenceEngine` still fingerprints the canonical id +
      **all non-archived** registry devices (not `deviceId` alone) as its analyze watermark — a
      regression to a single-id key re-introduces the silent analysis-skip.
    - **HealthKit resting-energy + resting-HR (§3.16–3.17)**: confirm `writeRestingEnergy` still
      writes the unconditional BMR fill with `noop:<noopDeviceId>:resting_kcal:<day>` keys, and that
      `writeVitals` still writes the `AppleStyleRestingHR` figure (not the nightly floor) to
      `.restingHeartRate`. Upstream has no equivalent; a merge must not re-gate the fill behind the
      removed foreign-read floor or swap the resting-HR source back.
   - **Stripped surfaces**: if upstream adds new widget/watch/LiveActivity/shared files, `git rm` them
      the same way as §3.1.
   - **Audit-round merge guards (§3.23/§3.27/§3.28, Aug 2026)** — each deliberately changed
      upstream-owned semantics; re-verify ALL survive a merge:
      `hrFingerprint` coalesces ppgHrSample (both variants); the analyze watermark advances ONLY when
      persistComputedScores + upsertSleepSessions succeeded; sleep sessions bank BEFORE
      persistComputedScores; deleteSleepSession tombstones only AFTER a confirmed delete;
      planBank adjudication is unconditional in SourceCoordinator (only the 60 s onset grid stays
      experimental); the backfill drain latch self-releases on disconnect (no force reset); analyzed
      days bucket by EACH day's own GMT offset; automatic rescores run maxDays:8 backgrounded /
      21 foreground (`AppModel.autoRescoreMaxDays`); zero-progress offloads cut at 25 s
      (`timeout-no-data`); a coalesced sync() re-runs as a full two-way pass (`syncPending`);
      timestamp-heal clears its pending flag BEFORE the awaited rescore; skipped days are excluded
      from stale-daily eviction.

5. **Regenerate + verify**
   ```bash
   xcodegen generate
   # iOS build (priority), macOS build (secondary), package tests — §5
   ```

6. **Commit** as a normal merge commit (e.g. `merge upstream/main (X.Y.Z) into local`). Verify with
   `git log -1 --stat` (parents = `local` + the upstream commit). Do **not** push unless asked.

### Gotchas to keep in mind
- **`xcodegen generate` drops extra entitlements** from generated files: declared-empty-array
  properties (e.g. `com.apple.developer.healthkit.access: []` at `project.yml:318`) AND flags the
  committed file carries but `project.yml` doesn't declare (`com.apple.developer.healthkit.background-delivery` —
  kept in `NOOP.entitlements` for HealthKit background delivery; `project.yml` only declares
  `healthkit: true` + `healthkit.access` at `:323–324`). After a regenerate, restore with
  `git checkout -- StrandiOS/Resources/NOOP.entitlements` if the diff is unwanted.
- **Xcode auto-reformats `.xcstrings`** on build; revert that churn before committing (it needlessly
  bloats the diff).
- Version bump: `MARKETING_VERSION` in `project.yml`. Parts are counters, not decimals
  (`2.0.10` follows `2.0.9`).
- HealthKit vitals invariant to preserve: nightly vitals stamped `wake − 30 min` (`-30 * 60`, wake =
  the sleep session's `endTs`); **noon only** when a day has no detected wake/sleep.

---

## 8. Tooling quirks & gotchas (accumulated)

- `git checkout --theirs/--ours` updates the worktree but leaves index merge stages until a `git add -A`.
- `xcodegen generate` drops entitlements `project.yml` can't express: empty-array properties
  (`com.apple.developer.healthkit.access`) and undeclared flags (`com.apple.developer.healthkit.background-delivery`) —
  restore `NOOP.entitlements` with `git checkout --` if the generated diff is unwanted.
- Xcode auto-reformats `Localizable.xcstrings` on every build — revert that churn to keep diffs clean.
- `#if os(macOS)` inside a Swift **argument list** does not compile ("Expected expression in list of
  expressions"); use a statement-level local instead.
- macOS `StrandTests` (`xcodebuild test`) was historically **not** run for this fork (user-aborted);
  iOS is the verification bar. If you change shared files, still compile the `Strand` (macOS) scheme.

---

## 9. Working tree state & next workstreams

The working tree is clean at HEAD `768f60cf` (2026-08-23 evening): the §3.20–3.28 arc — sleep
history/frontier/recompute, the two field-report hardening rounds, Smart wake, Health write toggles,
and the four-track audit with all 24 findings fixed — sits on top of the `e108c3ed` (10.5.0) merge;
see the §2 chain. Keep each workstream as its own revertible commit: BLE work must be validated on a
real WHOOP 4.0; analytics work lands with a `swift test`; app-target Swift must be compiled locally
because default CI does not cover the app targets. `xcodegen generate` after adding files or editing
`project.yml`; `NOOPiOS` is the bar.

Known-open items as of 2026-08-23:

- **WHOOP respiratory rate is intermittent for whole-second R-R nights.** WHOOP 4.0 refreshes its
  interval estimate ~2x per wall-clock second with whole-second stamps, so ~half of consecutive pairs
  are intra-second and `HRVAnalyzer.beatAccurateFraction` measures **~0.49–0.52** — sitting exactly
  on the shipped `beatAccuracyMinFraction = 0.5`, so a night either displays its RSA-derived
  respiratory rate or silently skips it depending on which side of the boundary it lands. Where true,
  the stored R-R values still carry genuine RSA (the ungated estimator reads ~15.0 bpm consistently
  across a night whose values run ~1300 ms). Candidate fix: lower the shared floor to ~0.40 — banked
  Oura stays at 2.6–6.6%, well below — while keeping `respPlausibleRangeBpm` (8–25) as the final
  clamp. Deprioritized by an explicit reset of the investigation; redo only on a new ask.
- **Strap-side ring bookkeeping instability (#689/#34 family) — WATCH.** Two days of logs show:
  silent SEND_HISTORICAL_DATA sessions (zero chunks handed over), GET_DATA_RANGE backlog counts that
  climb while idle and whose banked-span endpoints jump randomly between reads (2025-07 → 2024-03 →
  2025-04 across minutes), and an alarm register that rejected SET_ALARM_TIME for days. Decode-side
  causes are now ruled out (clock correlation +0 s; the alarm "2043" was NOOP's own readback
  off-by-one, §3.24). The fork's mitigations (25 s zero-progress cut, frontier self-heal) keep the
  APP healthy, but the strap itself may need a reboot/re-pair; if silent offloads persist on a fresh
  bond, capture a log before and after — it is strong upstream evidence.
- **Upstream-report candidates** (fold into issues when convenient): (1) the alarm readback
  two-flag-byte layout on fw 41.17.6.0 (§3.24 — likely explains other #34 reporters); (2) cold
  full-window analysis passes exceeding the backgrounded jetsam ceiling on large stores, which turns
  every backgrounded sync into a crash-restart loop until something shrinks the window (§3.27).
- **ASK/browser state machine** — user confirmed not viable at this time; deliberately not in the tree.
