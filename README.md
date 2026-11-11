<p align="center"><h1 align="center">NOOP — headless fork (Apple-only)</h1></p>

<p align="center"><b>Your strap. Your data. Your machine. Offline, on-device, no cloud.</b></p>

<p align="center">
  <img alt="Platforms" src="https://img.shields.io/badge/platforms-iOS%20%C2%B7%20macOS-E8B84B?style=flat-square">
  <img alt="Local first" src="https://img.shields.io/badge/local-first-E8B84B?style=flat-square">
  <img alt="Account free" src="https://img.shields.io/badge/account-free-C8902F?style=flat-square">
  <img alt="WHOOP 4 and 5" src="https://img.shields.io/badge/works%20with-WHOOP%204.0%20%26%205.0-6B737B?style=flat-square">
  <a href="LICENSE"><img alt="License: PolyForm Noncommercial 1.0.0" src="https://img.shields.io/badge/license-PolyForm%20Noncommercial%201.0.0-6B737B?style=flat-square"></a>
</p>

---

## What NOOP is

NOOP is an independent, unofficial companion app for WHOOP straps (4.0 and 5.0/MG, plus
experimental Oura ring import). It talks to a device **you own** directly over Bluetooth — no
WHOOP app, no subscription, no account, no cloud, no telemetry. Live heart rate, history
offload, and NOOP's own Charge / Effort / Rest scores, sleep staging, HRV, respiration, SpO₂ and
wrist-temperature analytics are computed **entirely on-device** and stored only in your own local
database. It is not a medical device and is not affiliated with or endorsed by WHOOP, Inc. — see
[DISCLAIMER.md](DISCLAIMER.md).

## What this fork is

This is the **headless Apple-only fork** of [upstream NOOP](https://github.com/ryanbr/noop): an
iOS-first build that can be **built from source and sideloaded** (free Apple ID / AltStore /
SideStore — there is no App Store path), while keeping everything that matters:

- the BLE pairing + history-offload engine (WHOOP 4.0 / 5.0; experimental Oura import);
- the on-device analysis engine (recovery, strain, sleep, HRV, respiration, steps, calories);
- the **Apple Health read-import + write-back** bridge;
- Siri Shortcuts / App Intents.

Stripped: the iOS widgets, Live Activity, watch app and their scaffolding — machinery with no
value in a build-from-source setup. The Android client has been removed entirely; the repo is
Apple-only (macOS reference implementation + the iOS `NOOPiOS` target sharing the same Swift
packages). Every deliberate divergence is itemized in [FORK.md](FORK.md).

## Headline changes vs upstream

- **Self-calibrating sleep stager (V3), shipped default ON.** V2's cardiorespiratory recipe plus
  60 s-centred HR variability, direct respiration-channel regularity, an absolute night-relative
  HR level, an isolated-epoch flip fix, forward–backward per-segment confidence, and an
  **empirical-Bayes awake prior** (median of the wearer's recent staged-WASO fractions, clamped
  to 5–15 %, trusted from ≥3 nights). No sensitivity slider — the prior self-calibrates.
- **Every stager change is measured against PSG truth, not vibes.** `Tools/SleepPSG` scores the
  shipped stager epoch-for-epoch against human-scored polysomnograms (PhysioNet `sleep-accel`),
  and `Tools/SleepBench` replays it against a wearer's references. Stager retuning upstream
  requires re-running the harness before shipping.
- **The strap's own firmware alarm is the only alarm.** The phone-driven alarm was removed; the
  experimental light-sleep "Smart Wake" window was added, measured, and removed. Arming uses
  WHOOP 4.0's native `smartAlarm` controller, which fires even with NOOP closed.
- **Per-type Apple Health write toggles** (8 types, default ON) plus Apple-Watch-style resting-HR
  writes, genuine SDNN HRV labeling (not mislabeled RMSSD), nightly wrist-temperature mean as
  `.bodyTemperature`, and step-derivative / BMR energy-gap fills — all delete-then-write deduped
  by a deterministic per-sample external UUID.
- **"Remove incorrect data"** in Settings: a durable, per-day per-metric purge of any nightly
  reading (resting HR, HRV/SDNN, respiration, SpO₂, skin temperature, sleep performance) from
  NOOP **and** Apple Health, with no re-sync on later passes — the vitals twin of editing a sleep.
- **Field-hardening from real sideloaded installs:** drain-chain relaunch persistence (background
  sync resumes after iOS kills the app), sessions banked before dailies (a killed analysis pass
  can no longer orphan a night), early-banking of the newest night mid-scan, alarm readback
  decode for the two-flag-byte layout on fw 41.17.6.0, DST-correct sleep read windows, and a
  backgrounded rescore window with a zero-progress offload cut.

### Quantified, PSG-measured changes

Four-class Cohen's κ and friends against human-scored hypnograms (31-subject PhysioNet
`sleep-accel`; held-out DREAMT nights; reproducible with `Tools/SleepPSG`):

| Measurement | Result |
|---|---|
| V2 baseline | κ 0.363, accuracy 59.8 %, deep F1 0.498 |
| Late-night wake-propensity ramp (kept) | κ 0.365, wake sensitivity +0.6 pp, deep/REM byte-identical |
| Deep-HR-z term (measured worse, **rejected**) | κ −0.036, deep bias +2.45 pp |
| Deep/light rebalance (prior + gate) | **κ 0.377**, accuracy 61.8 %, deep bias +5.17 → **+0.09 pp**, light F1 0.623 → 0.691 |
| Sleep-onset validation | bias −3.8 min, MAE 7.4 min |
| External comparator (Openstrap Edge, MIT) | κ 0.184 vs 0.377 (no beats); DREAMT with beats: Edge 0.130 vs ours 0.207 — claim rejected, kept as a permanent harness variant |
| **Shipped V3 stager** (default ON) | DREAMT-20 in-sample κ 0.333, holdout S022–S041 **κ 0.338 (no overfit gap)**, sleep-accel-31 κ 0.339 |
| Viterbi port validation | 12 377 / 12 377 epoch labels PASS |

Upstream-facing rule carried in FORK.md: **any retune of V2/V3 emissions must re-run the PSG
harness before shipping** — the variant table is the decision instrument, κ alone is not.

## Build

```bash
# 1. Generate the Xcode project (XcodeGen) — the project is never committed.
xcodegen generate

# 2. iOS (sideload target)
xcodebuild -project Strand.xcodeproj -scheme NOOPiOS \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# 3. macOS
xcodebuild -project Strand.xcodeproj -scheme Strand \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build

# 4. Swift packages (WhoopProtocol / WhoopStore / StrandAnalytics / …)
swift test
```

Your bundle-ID prefix and signing team are BYO via `Config/BundleIdSecrets.xcconfig`
(gitignored; template in `Config/BundleIdSecrets.example.xcconfig`). Full instructions:
[docs/BUILD.md](docs/BUILD.md), [docs/IOS.md](docs/IOS.md). Install via AltStore/SideStore with
`altstore-source.json`.

## Repository layout

```
Strand/            macOS app shell + shared data/BLE/collect/analytics sources
StrandiOS/         iOS headless app (NOOPiOS target) + Apple Health bridge
Packages/          Swift packages: WhoopProtocol, WhoopStore, StrandAnalytics, StrandDesign,
                   StrandImport, OuraProtocol, NoopLocalAccess
StrandTests/       App-hosted unit tests (~1 180 tests)
Tools/             Measurement & ops tools — SleepPSG (PSG harness), SleepBench, Backfill, …
docs/              Architecture, protocol reverse-engineering, data model, privacy
FORK.md            Every divergence from upstream, with the history chain
CHANGELOG.md       Release notes (top = this fork's changes)
```

## Data & privacy hygiene

Everything is on-device. The repo **never** contains real user data: personal exports, backup
archives (`.noopbak`), raw SQLite stores, and strap debug logs are gitignored
(`.gitignore` "Personal data — NEVER publish") and must stay outside any commit. The PSG
measurement tools take their datasets as a command-line argument and read them read-only from
outside the repository.

## Licensing & attribution

- **License:** PolyForm Noncommercial License 1.0.0 — see [LICENSE](LICENSE). Source-available
  and free for personal and other noncommercial use; commercial use is not granted.
  **Required Notice: Copyright 2026 NoopApp** — this notice line must be preserved in any copy.
- **This fork** distributes its changes under the same PolyForm Noncommercial terms; upstream
  commit history and authorship are preserved deliberately (that is the attribution).
- **Third-party components:** see [NOTICE](NOTICE) (GRDB.swift and ZIPFoundation — MIT — and
  their combined-work terms).
- **Protocol research & clean-room doctrine:** see [ATTRIBUTION.md](ATTRIBUTION.md) —
  `johnmiddleton12/my-whoop` (WHOOP 4.0 Swift packages), `b-nnett/goose` (WHOOP 5.0/MG),
  the Xiaomi / Gadgetbridge / Oura facts-only rule, and the Openstrap Edge comparator (MIT).
- **Research datasets (tools only, never committed):** `Tools/SleepPSG` validates against
  PhysioNet `sleep-accel` (Walch et al., *SLEEP* 42(12), zsz180, 2019; ODbL 1.0) and DREAMT
  `data_64Hz` (PhysioNet; cite the dataset page for its required citation). Details in
  `ATTRIBUTION.md` and `Tools/SleepPSG/README.md`.
- **WHOOP** is used nominatively only. NOOP contains no WHOOP proprietary code, binaries,
  firmware, logos, or assets, and performs no DRM circumvention.

## Support & contributing

- Questions and field reports: open an issue here; upstream community lives at
  [r/NoopBand](https://www.reddit.com/r/NoopBand/) and
  [Discord](https://discord.com/invite/wKgyqVdjrP).
- See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).
- For "how this fork differs and why": [FORK.md](FORK.md) is the canonical list; for what
  changed recently, the top of [CHANGELOG.md](CHANGELOG.md).
