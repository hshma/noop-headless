# SLEEP STAGER V3 — BUILD PLAN & HANDOFF

Status: **IN PROGRESS** · Owner: this goal session · Last updated: 2026-08-24
Mission objective (user-set): *create a new sleep staging algorithm that outperforms the
current one and is on par with consumer wearables (Whoop/Garmin ≈ κ 0.35–0.50 band).*

---

## 1. Where things stand — the one-paragraph state

A candidate V3 ("V2 + within-epoch HR-dispersion axis") is **implemented, compiled, and
harness-wired**, but its first cross-corpus measurement shows the new axis is
**cohort-dependent**: it helps nothing on sleep-accel (κ 0.347 vs shipped 0.377) while its
DREAMT result (where its weights were measured) is **not yet produced** — the runner was
patched to include V3 and rebuilt successfully, but the 100-night run had not been executed
at handoff. The next model's first action is §5 step 1.

## 2. Measured ground truth (do not re-derive)

All numbers are epoch-level Cohen's kappa vs human-scored PSG unless noted.
Instrument: `Tools/SleepPSG` (sleep-accel, 31 subj / 26,773 epochs, NO beats in dataset).
Second instrument: `/tmp/dreamt-cmp` runner (DREAMT data_64Hz, 100 nights / 80,190 epochs,
WITH real IBI beats).

| engine | sleep-accel (no beats) | DREAMT (with beats) |
|---|---|---|
| V2 shipped @ HEAD (prior 0.15, gate 0.20, wake ramp) | **0.377** | **0.207** |
| V2 @ 10.5.0 release | 0.365 | — |
| Edge cardioStager (MIT comparator port) | 0.184 | 0.130 (= their own published 0.128–0.132 ✓) |
| **V3-hrSd candidate** | **0.347 ❌ (−0.029)** | **NOT YET MEASURED ← do this first** |

Sleep-accel detail for V3: deep bias +0.09→+3.19 pp, REM bias +4.21→+6.22 pp, wake sens
31.45→29.77. The hrSd axis over-calls deep+REM on this young-healthy cohort.

## 3. Phase-1 lab findings (the evidence base)

From `/tmp/v3lab` (per-subject within-night z, Cohen's d, DREAMT data_64Hz):

| axis | Deep-vs-Light (train/held-out) | REM-vs-Light | verdict |
|---|---|---|---|
| **hrSd** (epoch HR dispersion) | **−0.41 / −0.45** | **+0.32 / +0.27** | ✅ sign-stable; independently replicated by Edge analytics' published d (−0.43/+0.27) |
| mean HR | +0.51 / +0.58 | +0.24 / +0.29 | ⚠️ stable sign but cohort-confounded direction (deep HR runs HIGH here, classic literature says LOW) — rejected for shipping |
| hrVar5, hrFlat11 | signs FLIP between splits | ~0 | ❌ rejected |
| RMSSD / SDNN / Rk(±90s) | ~null → sign-flips | ~null | ❌ unreliable in this OSA-heavy cohort (age 56±17, BMI 34) |

Full d-tables: `/tmp/noop-inspect7/d-table.txt`. Per-night feature CSVs (reusable, no
13 GB re-parse): `/tmp/v3lab/features/S*.csv` (columns: id,ep,label,hr,hrSd,hrVar5,
hrFlat11,rmssd,sdnn,rk).

## 4. What exists in the repo right now

| file | state |
|---|---|
| `Packages/StrandAnalytics/Sources/StrandAnalytics/SleepStagerV3.swift` | NEW, compiles. Thin engine = calls `SleepStagerV2.features()` then its own `stageEpochs` adding `hrSdDeepW = −0.45` / `hrSdRemW = +0.35` robust-z terms. Public constants for tuning. |
| `Packages/.../SleepStagerV2.swift` | MODIFIED, behavior-neutral to V2: `Epoch` gained `hrSd: Double?` (population std of present per-second HRs; nil under 2 samples) + `Raw` passthrough. V2's own emissions never read it. **PortValidation stays green without RecipePort changes** (port has its own Epoch struct; output labels unchanged). |
| `Tools/SleepPSG/Sources/sleeppsg/main.swift` | `stageV3(_:)` added; variants loop special-cases name `"v3-hrsd"` (same mechanics as `edge-cardio`). NOTE: 4-arm multiline ternary broke the Swift parser → restructured to if/else; don't reintroduce. |
| `Tools/SleepPSG/Sources/sleeppsg/Variants.swift` | Rows `v3-hrsd` and `edge-cardio` appended to `all`. |
| `/tmp/dreamt-cmp/` (ephemeral!) | Runner scoring V2 + V3 + Edge on DREAMT with beats. **Rebuilt WITH V3 at handoff; just needs executing** (§5). If /tmp was wiped, recreate from git history of this session or ask user; loader logic mirrors `main.swift` in Tools/SleepPSG. |
| `/tmp/v3lab/` (ephemeral) | Feature lab (extract --analyze modes). |
| `~/datasets/motion-and-heart-rate-*` | sleep-accel (open access) — REQUIRED by harness baseline/variants sections. |
| `/Users/hashm/Desktop/noop-headless/data_64Hz/` | DREAMT subset, 100 CSVs, 13 GB, UNTRACKED (gitignore or move to ~/datasets — user's call). |

Ephemeral /tmp paths die on reboot — copy anything you need into the repo before relying
on it long-term.

## 5. Exact next steps for a zero-context model

```bash
# 1. THE MISSING MEASUREMENT (≈12 min):
cd /tmp/dreamt-cmp && ./.build/release/dreamt \
  /Users/hashm/Desktop/noop-headless/data_64Hz > /tmp/dreamt-v3.txt 2>/tmp/dreamt-v3.err
# tail prints "NOOP V2 shipped kappa=… NOOP V3 hrSd kappa=… Edge cardio kappa=…"

# 2. DECIDE by the pre-registered rule (repo: sign-stability + #437 fraction guard):
#    SHIP-candidate  iff V3 wins DREAMT by ≥ +0.02κ AND sleep-accel regression ≤ 0.005
#                    AND no stage-fraction bias worsens by > 1 pp on either corpus.
#      → if ship-candidate: sweep weaker weights {−0.25/0.20, −0.30/0.25} via
#        SleepStagerV3 public constants (harness picks them up; rerun BOTH corpora),
#        pick the config maximizing min-gain, then Phase 6 integration.
#      → if V3 loses DREAMT too, or wins there but regresses sleep-accel > 0.005 at
#        every weight: the hrSd axis is cohort-bound → set both weights to 0 (keep the
#        plumbing), mark the axis rejected in FORK.md §3.33, and pivot levers below.
```

**Pivot levers, in priority order (each measurable with existing instruments):**
1. **Transition-matrix retune** from DREAMT train-split transition counts (self-loops +
   class-pair frequencies → log transitions), validated held-out + sleep-accel transfer.
   Cheap: it's pure `RecipeConfig.transition` sweeps — no code changes beyond Variants rows.
2. **Wake-recall attack** (wake sensitivity 31% is the weakest link): raise
   `motionGateBoost`/awake-row mass on train split, verify against #437 fraction guard.
3. **Adaptive deepGateThresh**: gate percentile currently fixed 0.20; make it track each
   night's flatness-distribution spread (bounded 0.15–0.30), measure both corpora.

## 6. Phase 6 checklist once a winner exists (integration definition-of-done)

- [ ] Constants finalized in `SleepStagerV3.swift` w/ citations (this file + d-tables)
- [ ] Unit tests in `Packages/StrandAnalytics/Tests/StrandAnalyticsTests/`: constants
      pinned; nil-hrSd night stages byte-identical to V2; smoke tile-span test
- [ ] Harness: keep `v3-hrsd` row (rename to final); PortValidation untouched (V2 path)
- [ ] Full suites green: StrandAnalytics `swift test`, `Tools/SleepPSG swift test`
      (33 tests incl. port validation), NOOPiOS build (see CLAUDE.md verification bar;
      revert `StrandiOS/Resources/NOOP.entitlements` + `Strand/Resources/Localizable.xcstrings`
      after every build — Xcode rewrites them)
- [ ] Benchmarks table committed into FORK.md new §3.33 (+ CHANGELOG Unreleased)
- [ ] Flag decision: default ON only if it dominates BOTH corpora; otherwise behind
      `PuffinExperiment` toggle default-OFF with the numbers in the docs

## 7. Repo rules that bind this work (from CLAUDE.md/FORK.md — read before coding)

- Derived-biosignal rule: validate against the artifact (PSG harness), multiple subjects,
  varying inputs; single-night matches prove nothing.
- Sign-stability: an axis whose effect direction flips between cohorts/splits does not ship
  (this session already rejected mean-HR, hrVar5, hrFlat11, RMSSD, SDNN, Rk on these grounds).
- Stage-fraction guard: κ gains that blow out predicted stage shares get reverted (#437).
- One concern per commit; show verification per change; never edit generated
  `Strand.xcodeproj` (run `xcodegen generate`).

## 8. Session gotchas that cost time (learned the hard way)

- `String(format:)` with `%s` + Swift String → strlen-on-garbage SIGSEGV. Use %@/NSString.
- Reading multi-GB CSVs: wrap per-file work in `autoreleasepool {}` or jetsam kills ~night 84.
- `Range requires lowerBound <= upperBound`: clamp windows against BOTH window edges when
  epoch centers sit near array bounds (bit us in winStd).
- Stale `.build` caches can hide newly added package symbols (`cannot find X in scope`) —
  `rm -rf .build` fixes phantom errors.
- Two background `swift build`s on the same package deadlock — pkill swift-frontend first.
- Disk fills fast: datasets live OUTSIDE the repo (`~/datasets/`), prune `/tmp/*/.build`
  (~500 MB each) when space is tight.

## 9. Key prior art in-repo worth reading before designing further

- `SleepStagerV2.swift` header + constants (the epistemics: a-priori coefficients,
  two-pass REM-latency, motion-quiescent clamp, #930/#987 provenance)
- `Tools/SleepPSG/README.md` (instrument methodology, conventions: pooled-vs-per-subject
  percentages, why fractions are first-class)
- `FORK.md` §3.29–§3.32 (stager decision history incl. the Edge rejection and the
  PSG-measured deep/light rebalance)
