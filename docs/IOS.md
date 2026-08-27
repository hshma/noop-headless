# iOS — Install & Build

> **iOS ships as a direct download (v9.x).** Grab **`NOOP-v<version>-ios.ipa`** from the
> [Releases](https://github.com/ryanbr/noop/releases) page and install it with **AltStore** or **SideStore** —
> see **[Install (sideload)](#install-sideload)** below. No Mac, no Xcode, no App Store, and no Apple
> Developer account needed — **and NOOP stays anonymous**, because the `.ipa` has no Apple developer
> signature and **you** sign it on your own iPhone with your own free Apple ID. It carries only a
> replaceable ad-hoc capability template so the sideloader can provision HealthKit. The app target
> (`NOOPiOS`) also builds from source in Xcode if you'd rather (**[Build from source](#build-from-source)**).
> A CI job ([`app-build.yml`](../.github/workflows/app-build.yml)) compiles both the macOS and iOS
> targets on every change so iOS can't silently break.

## What the iOS build is: a headless HealthKit sync agent

The iOS app is a deliberately **headless** shell over the same cross-platform Swift packages the macOS
app uses. It does not reproduce the analytics UI:

- **Pair your band** — the full Add-a-device wizard (`AddDeviceWizard`) drives the same BLE engine the
  Mac uses (scan → connect → bond → subscribe → offload), and the Devices tab manages the paired strap.
- **Sync, in the background** — `bluetooth-central` keeps the app alive to receive strap offloads and
  run the periodic backfill, exactly like the Mac. HealthKit's own observer + background delivery keeps
  the Apple Health side fed.
- **Write computed metrics to Apple Health** — every offload still runs the same recovery / strain /
  HRV / sleep analysis; the results are written back into Apple Health (`HealthKitBridge`). There is
  no in-app dashboard to read them — they land in Apple Health (and show up in HealthKit-capable
  fitness apps).
- **Three tabs**: **Sync** (Apple Health auth/last-sync + a Sync-now button, and a Band card with live
  HR/battery/last strap sync/backfill) · **Devices** (registry list, rename/remove, pair) · **Settings**
  (light/dark appearance, version/about).
- A `noop://import-health` deep link (and the pending-import alert) can still pull a Health export
  into the store, mirroring the macOS import path.

Everything else the macOS app shows is **stripped from this build**: the analytics/Liquid screens and
their routing payloads, the widgets and Live Activity, the embedded watchOS app, Siri App Intents and
Home-Screen quick actions, and the Shortcut (Documents) import/export views. The underlying data /
BLE / collect / analytics / HealthKit code is all still compiled in and runs; only the surfaces are gone.

```
Strand/                       # shared app-layer sources (data, BLE, collect, analytics code)
StrandiOS/                    # headless iOS shell
├── App/
│   ├── StrandiOSApp.swift            # @main; owns AppModel + HealthKitBridge, headless wiring
│   ├── RootTabView.swift             # the Sync / Devices / Settings TabView shell
│   └── HeadlessTabViews.swift        # SyncTab, DevicesTab, SettingsTab
├── Health/
│   └── HealthKitBridge.swift         # two-way Apple Health (read + write-back)
├── System/                           # Home-screen quick actions, Siri App Intents — NOT compiled
│                                     # into iOS (excluded in project.yml)
└── Resources/
    ├── Info.plist                    # bluetooth-central, Health + Bluetooth usage strings
    ├── NOOP.entitlements             # HealthKit (and HealthKit access) only — no App Group
    └── Assets.xcassets               # app icons, on-boarding scene art
```

## Install (sideload)

The `.ipa` is **not signed by an Apple developer identity** — that's what keeps the project
anonymous. Its replaceable ad-hoc signature only describes the capabilities AltStore/SideStore must
provision; iOS won't run it until the sideloader signs it **on your device, with your own free Apple
ID**. Nothing about this touches NOOP's identity or Apple's servers on our side.

1. **Install a sideloader on your computer** — [AltStore](https://altstore.io) or
   [SideStore](https://sidestore.io) (both free). Follow their one-time setup (it installs a helper +
   AltStore/SideStore onto your iPhone using your own Apple ID).
2. **Download `NOOP-v<version>-ios.ipa`** from [Releases](https://github.com/ryanbr/noop/releases) to your iPhone (or your
   computer, then AirDrop/transfer it).
3. **Open the `.ipa` with AltStore/SideStore** (Share → AltStore, or the app's "+" button). It signs
   and installs NOOP. First launch may need **Settings → General → VPN & Device Management → trust
   your Apple ID**.

### Add NOOP as a source (recommended — auto-updates)

So you never have to manually re-download, add NOOP's **source** to AltStore/SideStore once — new
releases then show up (and re-sign) automatically:

**Source URL:** `https://raw.githubusercontent.com/ryanbr/noop/main/altstore-source.json`

> Make sure you copy the **raw** URL above exactly. If a sideloader says **"given data not valid
> JSON"** when you add the source, you've pasted a normal web page URL (which returns HTML) instead of
> the raw file — use the `raw.githubusercontent.com` URL above.

- **AltStore:** open AltStore → **Browse** tab → tap **＋** (top-left) → paste the URL → **Add Source**.
  NOOP appears under the source; tap **Free** / **Get** to install. From then on it updates itself on
  AltStore's background refresh (you can also pull-to-refresh **My Apps**).
- **SideStore:** open SideStore → **Browse** / **Sources** → **＋ Add Source** → paste the same URL → add.

The source always tracks the latest release, so you're one tap from the newest build instead of
hunting for the `.ipa` each time.

> ### One honest limitation of free-Apple-ID sideloading
> **7-day expiry.** Apps signed with a *free* Apple ID stop launching after 7 days and need
> re-signing. **AltStore/SideStore refresh this automatically** in the background — keep the
> sideloader installed and NOOP keeps working. The build carries **no app extensions** (no widget, no
> watch companion, no App Group), so there is nothing extra to provision besides HealthKit. Building
> from source with your own Apple ID in Xcode and selecting your Team for the `NOOPiOS` target
> configures the HealthKit entitlement automatically.

iOS shares the cross-platform Swift packages with macOS, so the number-crunching (recovery, strain,
HRV, sleep) is the **same code** and produces the same results. iOS is newer and less battle-tested
than macOS/Android — live BLE on a real iPhone is still being validated by the community, so reports
are very welcome.

## Build from source

Prefer to build it yourself (which also grants HealthKit under your own Apple ID)? Run
`xcodegen generate`, then build the **`NOOPiOS`** scheme in Xcode.

> 🛠️ **Signing it under your own Apple ID.** Apple requires a bundle id unique to *your* developer
> account — otherwise the build collides with any other NOOP install already on your device (an
> AltStore/SideStore sideload, or someone else's build). Two steps:
> 1. `cp Config/BundleIdSecrets.example.xcconfig Config/BundleIdSecrets.xcconfig` and set
>    `BUNDLE_ID_PREFIX` to your own reverse-domain prefix (e.g. `com.yourdomain`), then re-run
>    `xcodegen generate`. This one gitignored file drives every target's bundle id
>    (`$(BUNDLE_ID_PREFIX).noop`) — nothing hard-coded in Swift, nothing else to edit, and it survives
>    future regenerates. The App Group offset this recipe used to mention is gone: this build has no
>    widgets/watch extensions sharing a group.
> 2. In Xcode, **select your Team** (Signing & Capabilities) for the `NOOPiOS` target — the one step
>    Apple still requires you to do by hand.
>
> Skip step 1 and the build still works under the default `com.noopapp` identifiers — fine if this is
> the only NOOP install on your device.

> ℹ️ **Cross-platform engineering lives in [`CROSS_PLATFORM.md`](CROSS_PLATFORM.md)** — the shared-code
> boundary across the macOS / iOS / Android clients, the `Platform.swift` shim convention, the
> Swift↔Kotlin parity discipline, and the playbook for adding a feature across all three. Read that
> first if you're building something that should land on more than one client.

This document describes how NOOP — a standalone, fully offline companion app for
WHOOP straps — is positioned for iOS, what already works, and the concrete plan
for a native iOS app target.

> **Not affiliated with WHOOP.** NOOP is an independent, unofficial project. It is
> not affiliated with, endorsed by, or connected to WHOOP, Inc. "WHOOP" is used
> nominatively only to identify the hardware the app interoperates with — your own
> device and your own data. NOOP performs no DRM circumvention and ships no WHOOP
> proprietary code, firmware, or assets. **NOOP is not a medical device;** all
> metrics (HR, HRV, recovery, strain, sleep, SpO₂, temperature) are approximations
> and not clinically validated.

The reverse-engineering that makes any of this possible is built on prior
community work: the WHOOP 4.0 protocol from **`johnmiddleton12/my-whoop`** and
the WHOOP 5.0 / MG protocol from **`b-nnett/goose`**. See [`../ATTRIBUTION.md`](../ATTRIBUTION.md).

---

# The headless shell

## App entry — `StrandiOS/App/StrandiOSApp.swift`

The iOS `@main` is a plain `WindowGroup` (no `MenuBarExtra`, no sidecar). It:

- owns the shared `AppModel` **and** the `HealthKitBridge(repo:appleDeviceId:noopDeviceId:)`;
- wires `model.healthWriteBack = { await bridge?.writeBackAfterNewData() }` so every post-backfill
  refresh pushes strap-computed metrics into Apple Health;
- on `.active`: applies the smart alarm, `model.ble.requestSync(.foreground)`, refreshes HealthKit
  auth if previously granted, and runs `HealthSyncRefreshCoordinator` (Health import → repository
  refresh);
- keeps the `noop://import-health` `onOpenURL` + pending-import alert;
- applies `AppearanceMode`, migrates the Continuous-HRV/Overnight default, applies DEBUG demo-day
  launch args, and installs the `NotificationPresenter` UNUserNotificationCenter delegate.

The shell screen is `RootTabView` — a plain `TabView` (Sync / Devices / Settings), not the macOS
`ContentView`/`RootView` split-view shell. `ContentView.swift`, `RootView.swift`,
`TabRoute.swift`, and `MoreSectionPrefs.swift` are excluded from the iOS target ([`project.yml`]).

## Pairing — reusing the real wizard

`Strand/Screens/AddDeviceWizard.swift` is pulled into the iOS build on its own even though the rest
of `Strand/Screens/` is excluded, so the headless app keeps the **full pairing flow** the Mac uses.
It is self-contained apart from `SignalBars` (moved to `Strand/System/`) and the shared
`StrandDesign` / `WhoopStore` / BLE types. The Devices tab presents it in a sheet.

## Stripped surfaces

The following never compile into `NOOPiOS` (excludes in `project.yml`, with the reasons alongside):

- `Strand/Screens/`, `Strand/Liquid/`, `Strand/App/TabRoute.swift`, `Strand/App/MoreSectionPrefs.swift`,
  `Strand/Data/NotificationSettingsStore.swift`, `Strand/Screens/NotificationSettingsView.swift`,
  `Strand/Data/WatchSessionBridge.swift`, `Strand/System/NOOPAppIntents.swift` — analytics/Liquid UI,
  notification settings, watch-side bridge, macOS App Intents.
- `StrandiOS/App/AppModel+iOS.swift`, `System/HomeScreenQuickActions.swift`, `System/NOOPAppIntents.swift`,
  `App/SiriShortcutsSettingsView.swift`, `App/ShortcutExportSettingsView.swift` — the iOS-only app-model
  tweaks, quick actions, and Siri/Shortcut surfaces.
- The small data/formatting types those UI used but that the retained code still needed were relocated
  to `Strand/Data/` and `Strand/System/` (`PageCacheModels`, `FusedRecord`, `LabBookFormat`,
  `StrainRangeFormat`, `SyncChipState`, `BiofeedbackPrefs`, `AvatarImage`, `StressNudgeCenter`).

The `NOOPiOSWidgets`, `NOOPWatch` and `NOOPWatchComplications` targets, the widget/Live-Activity
embeds, the App Group, and the `MarkdownUI` dependency are removed from the project entirely.

---

# The shared packages (unchanged)

The logic lives in five SwiftPM packages under [`Packages/`](../Packages/). Each
declares both platforms in its manifest:

| Package | Role | Platforms declared | iOS-relevant notes |
|---|---|---|---|
| `WhoopProtocol` | BLE frame parsing, CRC, command/event/packet decode — the reverse-engineering core | `.iOS(.v16)`, `.macOS(.v13)` | Platform-pure. **Never imports CoreBluetooth or any UI framework.** Exposes GATT UUIDs as plain *strings* (see `DeviceFamily.swift`); the app wraps them in `CBUUID`. |
| `WhoopStore` | GRDB/SQLite persistence (migrations, decoded streams, metric caches) | `.iOS(.v16)`, `.macOS(.v13)` | Depends on `WhoopProtocol` + GRDB.swift `6.0.0+`. GRDB supports iOS first-class. |
| `StrandAnalytics` | HRV / recovery / strain / sleep / correlation math | `.macOS(.v13)`, `.iOS(.v16)` | Pure computation; no platform APIs. |
| `StrandImport` | WHOOP CSV + Apple Health (`export.xml`, streaming) importers | `.macOS(.v13)`, `.iOS(.v16)` | Depends on `WhoopProtocol`, `WhoopStore`, ZIPFoundation `0.9.0+`. Uses a streaming `XMLParser` (SAX), so it stays memory-bounded even on iOS for multi-hundred-MB exports. |
| `StrandDesign` | SwiftUI design system (palette, components, charts) | `.macOS(.v13)`, `.iOS(.v16)` | The one package with a platform branch: `Palette.swift` resolves `Color` → sRGB components via `NSColor` under `#if canImport(AppKit)` and `UIColor` under `#elseif canImport(UIKit)`. |

> **Verify:** see each `Packages/<Name>/Package.swift`. The `platforms:` array carries
> both `.iOS(.v16)` and `.macOS(.v13)` in all five.

### The one cross-platform shim that already exists

`StrandDesign/Sources/StrandDesign/Palette.swift` is the template for how UI-framework
differences are handled across the codebase:

```swift
extension Color {
    /// Resolve to sRGB RGBA components in 0...1.
    var rgbaComponents: (r: Double, g: Double, b: Double, a: Double) {
        #if canImport(AppKit)
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b), Double(a))
        #elseif canImport(UIKit)
        let ui = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b), Double(a))
        #else
        return (0, 0, 0, 1)
        #endif
    }
}
```

Because the design system already compiles against UIKit, the SwiftUI components,
charts, and palette render on iOS as-is.

---

# CoreBluetooth on iOS

The BLE engine (`Strand/BLE/BLEManager.swift`) uses **CoreBluetooth**, which is the
same framework on iOS and macOS. The strap interaction — scan by service → connect →
discover → **bond** (one confirmed write) → subscribe → reassemble fragmented frames →
route — is identical across platforms.

The engine already discovers the WHOOP 4.0 custom service and characteristics, plus
the standard Heart Rate (`180D` / `2A37`) and Battery (`180F` / `2A19`) services. The
WHOOP 5.0 / MG service family (`fd4b0001-…`, CRC16-Modbus header, the puffin packet
types) is modeled in `WhoopProtocol/DeviceFamily.swift` and exposed as UUID strings
the app wraps in `CBUUID`.

### Background BLE — already wired

`BLEManager` implements **CoreBluetooth state restoration**, and the central is built
**with** the restoration identifier on iOS:

```swift
static let restoreID = "com.openwhoop.ble.central"

#if os(iOS)
central = CBCentralManager(
    delegate: self,
    queue: .main,
    options: [CBCentralManagerOptionRestoreIdentifierKey: BLEManager.restoreID]
)
#endif
```

When iOS relaunches the app into the background to deliver a BLE event, it calls
`centralManager(_:willRestoreState:)` with the previously-connected peripheral;
the engine reconnects that exact peripheral instead of starting a fresh scan — no
user interaction required. The macOS init deliberately does **not** pass the
restoration identifier (the source comments call state restoration "an iOS
background feature").

The iOS `Info.plist` carries the supporting pieces:

| Requirement | iOS state |
|---|---|
| Background execution | `UIBackgroundModes` in `Info.plist` includes `bluetooth-central`. |
| State restoration | `CBCentralManagerOptionRestoreIdentifierKey: BLEManager.restoreID` — in `BLEManager` under `#if os(iOS)`. |
| Usage description | `NSBluetoothAlwaysUsageDescription` in `StrandiOS/Resources/Info.plist`. |
| Reconnect on relaunch | Already handled by `willRestoreState` + `centralManagerDidUpdateState`. |
| Entitlement | iOS does not use the macOS App Sandbox entitlement; the Bluetooth capability comes from the usage-description prompt + background mode. |

The keep-alive, liveness watchdog, periodic backfill, and reconnect-on-disconnect
timers in `BLEManager` are platform-neutral `DispatchSource` timers. Note that iOS
suspends the app between BLE events, so these timers do **not** run continuously in the
background — on iOS, progress is driven by the system waking the app for BLE traffic.
The existing logic (rate-limited `requestSync`, persisted `backfillLastAt` watermark)
is designed to resume correctly across process relaunches, which is exactly the iOS
background lifecycle. (iOS 17 background BLE is scheduled by the system and is not
guaranteed-continuous; the app foregrounds — or the system relaunches it — to catch up.)

> **Not available in the Simulator.** CoreBluetooth has no simulator support. iOS BLE
> work must be tested on a physical device paired with a real strap.

---

# HealthKit: two-way Apple Health

Where macOS can only *import* `export.xml` / `export.zip`, iOS has **HealthKit**, so the
iOS build runs the full read→compute→write loop on-device:

| Direction | iOS capability |
|---|---|
| **Read** | Query HealthKit (`HKHealthStore`, observer queries) for HR, RHR, HRV SDNN, SpO₂, skin temperature, respiratory rate, sleep stages, workouts, body composition — the same types `relevantTypes` enumerates in `StrandImport/AppleHealthImporter.swift`. |
| **Write** | Write NOOP-computed values back into Apple Health — HR / HRV / SpO₂ / temperature samples decoded from the strap, sleep analysis, workouts — so strap data shows up across the user's Health ecosystem. |
| **Background delivery** | `enableBackgroundDelivery` + `HKObserverQuery` keep the on-device store in sync without the user opening the app. |

`HealthKitBridge` (`StrandiOS/Health/HealthKitBridge.swift`) is the whole two-way lane on iOS:
`requestAuthorization()`, `sync()`, `refreshAuthIfPreviouslyGranted()`, and
`writeBackAfterNewData()`. `StrandiOSApp` owns one for the app's lifetime and hands it to
`AppModel.healthWriteBack`, so every backfill refresh writes to Apple Health headlessly.

> **Entitlements/Info.plist:** `StrandiOS/Resources/NOOP.entitlements` carries
> `com.apple.developer.healthkit` (+ HealthKit access); `Info.plist` supplies
> `NSHealthShareUsageDescription` (read) and `NSHealthUpdateUsageDescription` (write).
> Both directions are strictly opt-in (`requestAuthorization()` shows Apple's own prompt)
> and on-device — consistent with NOOP's offline, no-cloud stance. There is **no App Group**
> entitlement in this build.

> **Known follow-up:** `HealthKitBridge.writeBack` reads NOOP-computed metrics under
> `deviceId = "my-whoop"`, but the on-device *computed* scores (recovery/HRV/…) are
> persisted under the **computed** id `"my-whoop-noop"` — so the Apple-Health write-back
> may read little/nothing for a strap-only user. Behavioural (not a compile issue); fix when
> the iOS HealthKit path gets device-tested.

> **Beat-to-beat (future, not shipped):** writing raw R-R as `HKHeartbeatSeriesSample` is technically possible (`HKHeartbeatSeriesBuilder`, `HKSeriesType.heartbeat()`, same `com.apple.developer.healthkit` entitlement — no extra capability) but requires NOOP to *supply* beats from its own BLE sensor. Apple Watch PPG beats cannot be triggered on demand from an iOS app — there is no PPG-to-beats API. WHOOP/Oura beats are available (`rrInterval` is unbounded, ~30k/night; `Reads.rrIntervals`), but Health heartbeat series at that volume (~26 shards/night at `maximumCount` ~16k), iCloud replication, and the privacy invariant *“No sample of your heartbeat ever leaves the device”* (`docs/superpowers/specs/2026-06-19-v5-rhythm-screening-design.md`) mean any write must be opt-in, default OFF, behind a new `HealthWriteFeature` toggle. If revisited, start at [`docs/HEALTHKIT_HEARTBEAT_SERIES.md`](HEALTHKIT_HEARTBEAT_SERIES.md) — it captures the full feasibility note, correct builder/cursor/delete shape, and the recommended incremental order (read-only Watch series first, then conditional sleep-only write).

---

# Port checklist — done in the v9.x headless pass

- [x] `StrandiOS` app target depends on the five existing packages (no package changes).
- [x] Headless shell: `StrandiOSApp` + `RootTabView` (Sync / Devices / Settings) replace the old full
      `RootTabView`/screen stack; `ContentView`/`RootView`/`TabRoute`/`MoreSectionPrefs` excluded.
- [x] Full pairing flow retained via `Strand/Screens/AddDeviceWizard.swift` (re-included standalone).
- [x] All analysis runs headlessly; `AppModel.healthWriteBack → HealthKitBridge.writeBackAfterNewData()`.
- [x] `UIBackgroundModes: [bluetooth-central]` + `CBCentralManagerOptionRestoreIdentifierKey` (in `BLEManager`).
- [x] **Stripped:** `NOOPiOSWidgets` (widgets + Live Activity), `NOOPWatch`/`NOOPWatchComplications`,
      widget/watch embeds, App Group, `StrandiOSShared`, `MarkdownUI`, Home-Screen quick actions, Siri
      App Intents, Shortcut (Documents) import/export views, `AppModel+iOS.swift`.
- [x] Relocated the small types the retained code still used (`PageCacheModels`, `FusedRecord`,
      `SignalBars`, `StressNudgeCenter`, …) out of the stripped screens.
- [ ] **Still TODO (needs hardware):** verify BLE + HealthKit on a **physical iPhone** with a real
      strap — CoreBluetooth has no Simulator, and HealthKit behavior needs a device. This is the one
      thing CI/compile can't cover.

---

# Lessons from the fold-in (v1.94) and the headless pass

How PR #42's port was brought onto `main` and then trimmed — useful the next time a screen has to span platforms.

- **Don't merge a stale port; reconcile it.** PR #42 was ~9 releases behind (139 commits, conflicting).
  A direct merge would have fought conflicts in shared files the macOS app *also* uses. Instead we stood
  up a **fresh `StrandiOS` target** on current `main` and **harvested** the field-proven iOS-only files
  (app shell, HealthKit), then applied small guards to the shared screens. The shared **packages already
  built for iOS** (every `Package.swift` declares `.iOS(.v16)`), so ~90% of the code needed nothing.
- **Follow-ups were later stripped, not reverted.** The fold-in also brought widgets, a Live Activity,
  a watch companion, Siri App Intents and Documents-based Shortcut import/export. The headless pass
  **removed the surfaces** (targets, embeds, App Group, views) while keeping the underlying data / BLE /
  collect / analytics / HealthKit code compiled in the app so the sync agent still works.
- **Keep shared code compiling for both platforms.** Shared files (`Strand/…`) must keep building for
  both `Strand` (macOS) and `NOOPiOS`; macOS-only APIs are `#if`-guarded or excluded per-target in
  `project.yml`, and iOS-only files live under `StrandiOS/` with their macOS-incompatible members
  excluded from the iOS sources list.
- **CI is stricter than a bleeding-edge local Xcode — on purpose.** The first `app-build` run was red:
  `AppleHealthView` interpolated a `String?` into a `LocalizedStringKey` subtitle. A current local Xcode
  tolerates it as a deprecation; the runner's older Xcode rejects it. The maintainer can't device-test
  iOS, so the **CI compile gate** is the safety net — treat its failures as real and fix the source.
- **Anonymity when harvesting a community branch:** the fetched PR branch carried a real-name commit
  author. The pre-push hook scans `git log --all`, so **delete the fetched PR ref (and any worktree
  branches) before pushing**, and re-author harvested files as `NoopApp`.

---

*NOOP keeps everything on-device. The iOS plan changes the front door (full UI → headless sync agent,
AppKit → UIKit, file import → HealthKit) but not the principle: your strap, your data, no cloud.*