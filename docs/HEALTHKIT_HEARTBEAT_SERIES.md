# HealthKit heartbeat series — beat-to-beat feasibility

> **Status: not implemented — future idea, documented 2026-08-27.**
> Writing raw beat-to-beat would make WHOOP/Oura beats visible in Apple Health like Apple Watch does. This note records why it is technically possible, why NOOP deliberately does not do it today, and what a correct implementation would look like if revisited. It is the durable artifact of the 2026-08-27 exploration; the next session should start here.

## What Apple Watch does

Apple Watch writes two things NOOP already mirrors at aggregate granularity:

* a **1-minute `heartRate` quantity** stream (`HKQuantityTypeIdentifier.heartRate`) — NOOP already does this at `StrandiOS/Health/HealthKitBridge.swift:1192` `writeHeartRate` (60 s `hrBuckets`, 5000-sample chunks, forward-only cursor + 48 h rewrite window, source-scoped delete);
* a **nightly `heartRateVariabilitySDNN` quantity** (`HKQuantityTypeIdentifier.heartRateVariabilitySDNN`) — NOOP already does this at `HealthKitBridge.swift:1085` `writeVitals` (`row.avgSdnn ?? row.avgHrv`).

Behind the SDNN quantity Watch also writes a **heartbeat series** (`HKSeriesType.heartbeat()` / `HKHeartbeatSeriesSample`): ~60–70 `timeSinceSeriesStart` stamps over ~1 min while it computes SDNN. `HKHeartbeatSeriesQuery` reads them; `HKElectrocardiogram` is read-only and unrelated.

## Can a third-party app write heartbeat series?

**Yes — the API is public and explicitly for accessories.** No extra `heartbeat` entitlement exists.

* Builder: `HKHeartbeatSeriesBuilder(healthStore:device:start:)` → `addHeartbeatWithTimeInterval(sinceSeriesStartDate:precededByGap:completion:)` → `finishSeries(completion:)` — `developer.apple.com/documentation/healthkit/hkheartbeatseriesbuilder`, available iOS 13+/watchOS 6+; instance property `maximumCount` caps one series.
* Sample type: `HKSeriesType.heartbeat()` (`HKDataTypeIdentifierHeartbeatSeries`) — a series sample, not a quantity. Queries use `HKHeartbeatSeriesQuery` / `HKHeartbeatSeriesQueryDescriptor`, not `HKStatisticsCollectionQuery`.
* Entitlement: only `com.apple.developer.healthkit: true` + `com.apple.developer.healthkit.background-delivery: true` (`StrandiOS/Resources/NOOP.entitlements:5`) — the same entitlement NOOP already carries. `com.apple.developer.healthkit.access` is for clinical records only and is not required (and `project.yml:324` deliberately leaves it `[]`). `HealthKitBridge.swift:1832` `hasHealthKitEntitlement` parsing `embedded.mobileprovision` remains the correct gate; sideloaded free-Apple-ID builds with no entitlement correctly surface `AuthState.entitlementMissing` and never appear in Settings → Health.
* Auth: the heartbeat series type must be added to both the **read** and **share** sets passed to `requestAuthorization(toShare:read:)` (`HealthKitBridge.swift:110` `readTypes`, `122` `writeTypes`). Apple docs + WWDC19 Session 218 advise requesting `HKSeriesType.heartbeat()` **together with** `HKQuantityTypeIdentifier.heartRateVariabilitySDNN` — HRV is directly derived from the series.
* **You must supply beats from your own sensor.** The builder is the producer for external BLE HRM that already expose R-R (e.g. Polar H10 via standard HR service `0x2A37` with RR-interval field). Apple Watch PPG beats are not exposable: DTS closes "no API for 3rd party to trigger on-demand heartbeat series on Apple Watch" (`developer.apple.com/forums/thread/777751`). An iOS app without a Watch companion cannot conjure Watch beats; it can only *read* the sparse series Watch chose to emit.

Sources verified 2026-08-27: `HKHeartbeatSeriesSample` / `HKHeartbeatSeriesBuilder` / `Reading and Writing HealthKit Series Data` Apple docs, WWDC19 218, StackOverflow `59833094`/`64767171`, Apple Developer Forums `666206`/`777751`/`756354`.

## What NOOP has on the strap side

WHOOP (and Oura) already give continuous beat-to-beat without HealthKit:

* Wire type: `Packages/WhoopProtocol/Sources/WhoopProtocol/Streams.swift:44` `RRInterval(ts,rrMs,srcChannel,ord)` plus `RRSourceChannel` durable codes; `Streams.rr` bundle `Streams.swift:532`.
* Ingest: standard HR `0x2A37` `StandardHeartRate.swift:12` → `Collector.ingestStandardHR` `Collector.swift:75` (live, 30-row coalesce) and historical `HISTORICAL_DATA` type 47 `HistoricalStreams.swift:245` → `Backfiller.finishChunk` `Backfiller.swift:35` via `extractHistoricalStreams`. Both paths `StreamStore.insert` before `enqueueRawBatch` so `ackTrim` is durable.
* Storage: `Packages/WhoopStore/Sources/WhoopStore/Database.swift:22` `rrInterval(deviceId,ts,rrMs,PK(deviceId,ts,rrMs,seq))` plus `v24-rr-seq:459`, `v30-rr-ord:610`, `v32-rr-src-channel:725`, `v35-rr-future-quarantine:789`. **Unbounded retention** — never pruned (`Collector.swift:73`, `PrunePolicy.swift:8` only governs `rawBatch`). Oura duplicates both channels on disk; read path `Reads.rrIntervals:206` filters `spo2Ibi` at read and orders `ts,ord,rrMs,seq`.
* Consumption: `HRVAnalyzer.swift:26` `rmssdRaw`/`sdnnRaw` with `ectopicThreshold 0.20`/`minBeats 20`/`defaultSpotMaxRejectedFraction 0.35`; `rollingRmssd:305`; `IntelligenceEngine.swift:1224` nightly HRV `analyze(rawRR:)` with `classifyCoverage`/`beatAccurateFraction` gating `avgSdnn` (`Database.swift:845 v37`). Continuous R-R history is therefore available (subject to BLE-connected time + backfill completeness and the 200-HR gate `IntelligenceEngine.swift:1006`), at ~30 k WHOOP beats/night (~60 k duplicated Oura).

The codebase today **intentionally does not use** `HKHeartbeatSeriesSample` — grep is empty. HealthKit write is deliberately limited to quantities + sleep/workouts + energy gap-fills (see `FORK.md` §3.12–3.17).

## Why not shipped

* **Privacy invariant** — `docs/superpowers/specs/2026-06-19-v5-rhythm-screening-design.md:36` *"No sample of your heartbeat ever leaves the device."* + `Strand/Screens/RhythmView.swift:538` note. Writing beats to Health makes them visible in the Health app and, if the user has iCloud Health sync enabled, replicated off-device. Any series write must be **opt-in, default OFF**, behind a dedicated `HealthWriteFeature` toggle (see `StrandiOS/Health/HealthWritePrefs.swift:20` pattern) with `NSHealthShareUsageDescription`/`NSHealthUpdateUsageDescription` copy that justifies it for App Store review (Guideline 5.1.3).
* **Volume** — a Watch writes ~1 min sparingly; a WHOOP night is ~30 k beats. At one `HKHeartbeatSeriesSample` per night the save would exceed `builder.maximumCount` (~16 k, verify on device) and require sharding into multiple series. First 14-day `writeBack` window backfills ~420 k beats (~26 shards) — Health's heartbeat scatter becomes a dense block, and storage/battery cost is measurably higher than the 1-min HR path.
* **Interaction with the existing SDNN quantity** — Health auto-derives SDNN from a series in some contexts; writing both a series and a quantity for the same window can double-plot. Policy would need to be explicit (keep SDNN quantity as today and document, or suppress quantity for windows covered by a series).
* **Background delivery** — `liveQuantityIds:332` + `enableBackgroundDelivery(.hourly)` + `HKObserverQuery` + `HKAnchoredObjectQuery` with per-type `hkAnchor.v1.*` anchors are hourly/daily-aggregate mechanisms. Beat-to-beat is not a background-delivery type; the correct trigger is the existing `healthWriteBack` after a completed backfill (`StrandiOS/App/StrandiOSApp.swift:59`, `Strand/App/AppModel.swift:646` `refreshAfterCompletedBackfill`), not a background observer.
* **Sideload path** — free-Apple-ID builds correctly report `.entitlementMissing` (`HealthKitBridge.swift:99`) and must keep the honest Settings routing (`Strand/Screens/AppleHealthView.swift:203`); a series write must reuse the same gate and never attempt `requestAuthorization` without the entitlement (which either throws or no-ops).

## Correct implementation sketch (if revisited)

**Decision before code — pick one:**

* **A. Full nightly series (faithful to "like Apple Watch")** — one or more `HKHeartbeatSeriesSample` per sleep session, built from that window's `rrIntervals`. Best fidelity, largest bloat.
* **B. Read-only Watch series** — add `HKSeriesType.heartbeat()` to `readTypes` only so Health's Watch beats can be queried/imported. Zero privacy cost; useful on its own.
* **C. No series** — keep today's aggregates (current state).

Recommended incremental order is **B then conditional A** — prove the permission flow once (1 line in `readTypes` + `readTypeSignature:194` migration via `requestNewReadTypesIfNeeded:215`) before adding the heavy write.

If A is chosen, the minimal safe shape reuses the existing `writeHeartRate` discipline:

1. **New helper** `HeartbeatSeriesWriter.swift` (pure, unit-testable): `sortedByTsStable:65` sort, convert `rrMs/1000` to cumulative `timeSinceSeriesStart`, set `precededByGap = wallClockGap > 3 s` (matches Watch semantics and `HRVAnalyzer` gap-aware `152`), drop `tsSuspect`/implausible timestamps (reuse `Reads.rrIntervals` filtering), shard at `builder.maximumCount`.
2. **New `writeHeartbeatSeries(whoopStore:fromTs:toTs:)`** in `HealthKitBridge.swift` mirroring `writeHeartRate:1192`: union `repo.importedReadIds:159` (active strap + `my-whoop`), `rrIntervals` per `spansByDay:1050` derived from `sessions:978` (sleep spans — sleep-only scope is the cheapest and matches Watch's nocturnal provenance), per-day/per-session sharding, `HKHeartbeatSeriesBuilder` loop (`addHeartbeatWithTimeInterval` is callback-based), `finishSeries`, source-scoped delete predicate `HKQuery.predicateForObjects(from: HKSource.default()) + predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID)` with per-shard keys `noop:<deviceId>:heartbeat:<day>:<shard>` (like `writeVitals:1104` `noop:<id>:<type>:<day>`), cursor `UserDefaults "hkHeartbeatCursor.v1.<deviceId>"` forward-only + 48 h rewrite window, advance only after `save` succeeds, chunk `try await store.save` in 5000-equivalent shards where applicable, delete-then-write so re-runs are idempotent.
3. **Wiring:** add `HKSeriesType.heartbeat()` to a separate `writeSeriesTypes` set and include in `writeTypes`/`requestAuthorization:225`/`refreshAuthIfPreviouslyGranted:310`/`requestPendingShareTypesIfNeeded:253`/`refreshNeedsWritePermission:86`; call `attempt { try await writeHeartbeatSeries(...) }` inside `writeBack:942` after `writeHeartRate` within the same `days:14` (30 when `force`) window and the same `writeBackMinIntervalSeconds:876` throttle; gate entry with `HealthWriteFeature.isDisabled(.heartbeatSeries)` **before** the cursor read (same comment as `writeHeartRate:1195` — a disabled stretch must not consume the window).
4. **Crash/anchor notes:** `HKSeriesType.heartbeat()` is a `HKSeriesType`, not `HKQuantityType`; `HKStatisticsCollectionQuery` and `predicateForWorkouts` predicates do not apply (they crash with `not found in allowed data types classes`). Keep series queries to `HKSampleQuery` + `HKHeartbeatSeriesQuery` / `HKHeartbeatSeriesQueryDescriptor`.

Testing: `HeartbeatSeriesWriterTests` (gap flag, shard boundary, stable sort, future-ts drop); device verification of `maximumCount`, delete predicate, Health app rendering, and `storageStats:384` growth. Docs: `FORK.md` HealthKit section + `docs/IOS.md` HealthKit row + `CHANGELOG`.

## Verdict for now

Feasible, but the right default is **not to write heartbeat series** until a user explicitly opts in under a new Health write toggle. The aggregate HR + SDNN path already gives Health a correct daily HRV trend without exposing individual beat timestamps or paying the per-night series cost. Keep this document as the handoff; if the feature is ever reprioritized, start at the sketch above and verify `maximumCount` + sideload share on a physical iPhone before changing `writeTypes`.
