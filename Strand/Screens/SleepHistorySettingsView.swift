import SwiftUI
import StrandDesign
import StrandAnalytics
import WhoopStore

struct SleepHistorySettingsView: View {
    @EnvironmentObject var repo: Repository
    @EnvironmentObject var intelligence: IntelligenceEngine
    @EnvironmentObject var model: AppModel
    @AppStorage(StagerV3Prefs.wakeSensitivityKey) private var wakeSensitivity = StagerV3Prefs.defaultWakeSensitivity
    @State private var sessions: [CachedSleepSession] = []
    @State private var editTarget: EditTarget?
    /// The `startTs` of the night currently being recomputed, for per-row spinner state.
    @State private var recomputingStartTs: Int?
    /// Per-row feedback text keyed by the same `startTs`, cleared after a few seconds.
    @State private var recomputeFeedback: [Int: String] = [:]

    struct EditTarget: Identifiable {
        let id = UUID()
        let session: CachedSleepSession
    }

    /// Newest WAKE day first — rows are dated by the morning the sleep ENDED (#wake-day), matching
    /// dailyMetric bucketing and every other sleep surface in the app.
    private var sortedSessions: [CachedSleepSession] {
        sessions.sorted { $0.endTs > $1.endTs }
    }

    /// Stable per-row identity: two distinct fragments can share a `startTs` (different ends survive
    /// `allSleepSessions`' dedup), so the ForEach key must span both bounds.
    private var rows: [SleepHistoryRow] {
        sortedSessions.map { SleepHistoryRow(id: "\($0.startTs)-\($0.endTs)", session: $0) }
    }

    private struct SleepHistoryRow: Identifiable {
        let id: String
        let session: CachedSleepSession
    }

    var body: some View {
        ScreenScaffold(title: "Sleep history",
                       subtitle: "Adjust bed and wake times for any recorded night. Edits are re-staged from raw and survive the next sync.") {
            Group {
                if sessions.isEmpty {
                    NoopCard(padding: 20, tint: StrandPalette.restColor) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No sleep sessions yet")
                                .font(StrandFont.subhead)
                                .foregroundStyle(StrandPalette.textPrimary)
                            Text("Wear the strap overnight. Once a night is synced you can correct its times here.")
                                .font(StrandFont.footnote)
                                .foregroundStyle(StrandPalette.textTertiary)
                        }
                    }
                } else {
                    VStack(spacing: NoopMetrics.gap) {
                        stagingSection
                        ForEach(rows) { row in
                            sleepRow(row.session)
                        }
                    }
                }
            }
            .task(id: repo.refreshSeq) {
                sessions = await repo.allSleepSessions()
            }
            .sheet(item: $editTarget) { target in
                SleepHistoryEditorSheet(session: target.session) { newStart, newEnd in
                    await saveEdit(session: target.session, newStart: newStart, newEnd: newEnd)
                }
            }
        }
    }

    /// Wake-sensitivity slider (StagerV3). Persists the operating point and re-stages so the
    /// listed nights reflect it once the engine pass runs.
    private var stagingSection: some View {
        NoopCard(padding: NoopMetrics.cardPadding, tint: StrandPalette.restColor) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Wake sensitivity")
                        .font(StrandFont.subhead.weight(.semibold))
                        .foregroundStyle(StrandPalette.textPrimary)
                    Spacer()
                    Text("Wake prior \(StagerV3Prefs.labelPercent(wakeSensitivity))%")
                        .font(StrandFont.captionNumber)
                        .foregroundStyle(StrandPalette.textSecondary)
                }
                Slider(value: $wakeSensitivity, in: 0...1, step: 0.05)
                    .tint(StrandPalette.restColor)
                    .accessibilityLabel("Wake sensitivity")
                Text("Lower keeps wake for clear movement only; higher reads lighter sleeps as wake. Nights re-stage after the next analysis pass.")
                    .font(StrandFont.caption)
                    .foregroundStyle(StrandPalette.textTertiary)
            }
        }
        .onChangeCompat(of: wakeSensitivity) { _ in
            Task {
                await intelligence.analyzeRecent()
                sessions = await repo.allSleepSessions()
            }
        }
    }

    private func sleepRow(_ session: CachedSleepSession) -> some View {
        let isEdited = session.userEdited
        // Rows are dated by the WAKE day (the morning the sleep ended) — the same wake-day bucketing
        // dailyMetric uses — so an overnight spanning midnight lists under the day it ended on.
        let wakeDay = Date(timeIntervalSince1970: TimeInterval(session.endTs))
        let bed = Date(timeIntervalSince1970: TimeInterval(session.effectiveStartTs))
        let wake = Date(timeIntervalSince1970: TimeInterval(session.endTs))
        let durationMin = max(0, (session.endTs - session.effectiveStartTs) / 60)
        let h = durationMin / 60
        let m = durationMin % 60
        let lengthText = h > 0 ? "\(h)h \(m)m" : "\(m)m"
        return NoopCard(padding: NoopMetrics.cardPadding, tint: StrandPalette.restColor) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(wakeDay.formatted(date: .abbreviated, time: .omitted))
                                .font(StrandFont.subhead.weight(.semibold))
                                .foregroundStyle(StrandPalette.textPrimary)
                            Text(isEdited ? "Edited" : "Detected")
                                .font(StrandFont.overline)
                                .foregroundStyle(isEdited ? StrandPalette.accent : StrandPalette.textTertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(isEdited ? AnyShapeStyle(StrandPalette.accent.opacity(0.15)) : AnyShapeStyle(StrandPalette.surfaceInset),
                                            in: Capsule())
                        }
                        Text("\(bed.formatted(date: .omitted, time: .shortened)) – \(wake.formatted(date: .omitted, time: .shortened))")
                            .font(StrandFont.footnote)
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                    Spacer()
                    Text(lengthText)
                        .font(StrandFont.captionNumber)
                        .foregroundStyle(StrandPalette.textTertiary)
                }
                HStack(spacing: 10) {
                    if let feedback = recomputeFeedback[session.startTs] {
                        Text(feedback)
                            .font(StrandFont.caption)
                            .foregroundStyle(recomputeFeedback[session.startTs]?.hasPrefix("Recomputed") == true
                                             ? StrandPalette.statusPositive : StrandPalette.statusCritical)
                            .transition(.opacity)
                    }
                    Spacer()
                    if isEdited {
                        Button {
                            recomputeNight(session)
                        } label: {
                            if recomputingStartTs == session.startTs {
                                HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("…") }
                                    .font(StrandFont.footnote)
                            } else {
                                Label("Recompute", systemImage: "arrow.triangle.2.circlepath")
                                    .font(StrandFont.footnote.weight(.semibold))
                            }
                        }
                        .buttonStyle(LiquidPressStyle())
                        .disabled(recomputingStartTs != nil)
                        .accessibilityLabel("Recompute metrics for this night")
                    }
                    Button {
                        editTarget = EditTarget(session: session)
                    } label: {
                        Label("Edit", systemImage: "pencil")
                            .font(StrandFont.footnote.weight(.semibold))
                    }
                    .buttonStyle(LiquidPressStyle())
                    .accessibilityLabel(isEdited ? "Edit sleep times (edited)" : "Edit sleep times")
                }
            }
        }
    }

    /// Recompute vitals for ONE edited night. Determines the wake-day from the session's `endTs`
    /// and delegates to the engine's targeted pipeline; on success triggers the iOS HealthKit
    /// force-write-back so the corrected values reach Health immediately.
    private func recomputeNight(_ session: CachedSleepSession) {
        recomputingStartTs = session.startTs
        recomputeFeedback[session.startTs] = nil
        Task {
            let day = AnalyticsEngine.dayString(session.endTs, offsetSec: TimeZone.current.secondsFromGMT())
            let ok = await intelligence.recomputeMetrics(forWakeDay: day)
            #if os(iOS)
            var healthNote = ""
            if ok {
                let pushed = await model.healthForceWriteBack?() ?? false
                healthNote = pushed ? "" : " (Health write failed)"
            }
            #endif
            recomputingStartTs = nil
            #if os(iOS)
            recomputeFeedback[session.startTs] = ok
                ? String(localized: "Recomputed.\(healthNote)")
                : String(localized: "No usable data under this night to re-derive vitals from.")
            #else
            recomputeFeedback[session.startTs] = ok
                ? String(localized: "Recomputed.")
                : String(localized: "No usable data under this night to re-derive vitals from.")
            #endif
            sessions = await repo.allSleepSessions()
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            recomputeFeedback[session.startTs] = nil
        }
    }

    private func saveEdit(session: CachedSleepSession, newStart: Int, newEnd: Int) async {
        await repo.editSleepTimes(detectedStartTs: session.startTs, oldEndTs: session.endTs,
                                  storedStagesJSON: session.stagesJSON,
                                  newStartTs: newStart, newEndTs: newEnd)
        await intelligence.analyzeRecent()
        // Auto-recompute the edited night's vitals (RHR / HRV / resp / skin) for the CORRECTED
        // window — without this they stay from the original detection until Recompute is tapped.
        let day = AnalyticsEngine.dayString(newEnd, offsetSec: TimeZone.current.secondsFromGMT())
        _ = await intelligence.recomputeMetrics(forWakeDay: day)
        await repo.refresh()
        sessions = await repo.allSleepSessions()
    }
}

private struct SleepHistoryEditorSheet: View {
    let session: CachedSleepSession
    let onSave: (Int, Int) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var bed: Date
    @State private var wake: Date
    @State private var previousBed: Date
    @State private var saving = false
    @State private var confirmingDisjoint = false

    private let coverage: ClosedRange<Int>?

    init(session: CachedSleepSession, onSave: @escaping (Int, Int) async -> Void) {
        self.session = session
        self.onSave = onSave
        let bedTs = session.effectiveStartTs
        let wakeTs = session.endTs
        let seedBed = min(bedTs, Int(Date().timeIntervalSince1970))
        let bedDate = Date(timeIntervalSince1970: TimeInterval(seedBed))
        self._bed = State(initialValue: bedDate)
        self._previousBed = State(initialValue: bedDate)
        self._wake = State(initialValue: Date(timeIntervalSince1970: TimeInterval(wakeTs)))
        let lo = min(session.startTs, bedTs)
        self.coverage = lo...max(wakeTs, lo + 1)
    }

    private var validatedWindow: (start: Int, end: Int)? {
        SleepEditGuard.clampedEditWindow(start: Int(bed.timeIntervalSince1970),
                                         end: Int(wake.timeIntervalSince1970),
                                         now: Int(Date().timeIntervalSince1970))
    }

    private func commit(start: Int, end: Int) {
        saving = true
        Task {
            await onSave(start, end)
            dismiss()
        }
    }

    var body: some View {
        let canSave = validatedWindow != nil
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            Text("Edit sleep times").font(StrandFont.title2).foregroundStyle(StrandPalette.textPrimary)
            Text("Correct when you went to bed and woke. Stages are re-derived from your data; the edit is kept through the next strap sync.")
                .font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            NoopCard(padding: NoopMetrics.cardPadding, tint: StrandPalette.restColor) {
                VStack(alignment: .leading, spacing: 10) {
                    DatePicker("Asleep", selection: $bed, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
                        .datePickerStyle(.compact).font(StrandFont.body).tint(StrandPalette.restColor)
                    Divider().overlay(StrandPalette.hairline)
                    DatePicker("Woke", selection: $wake, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
                        .datePickerStyle(.compact).font(StrandFont.body).tint(StrandPalette.restColor)
                }
            }
            if let w = validatedWindow {
                let mins = max(0, (w.end - w.start) / 60)
                Text("Length \(mins / 60)h \(mins % 60)m")
                    .font(StrandFont.captionNumber).foregroundStyle(StrandPalette.textTertiary)
            }
            HStack(spacing: NoopMetrics.gap) {
                Button("Cancel") { dismiss() }.buttonStyle(.noopGhost).disabled(saving)
                Spacer()
                Button(saving ? "Saving…" : "Save") {
                    guard let w = validatedWindow else { return }
                    if let c = coverage, SleepEditGuard.isDisjoint(newStart: w.start, newEnd: w.end, coverageStart: c.lowerBound, coverageEnd: c.upperBound) {
                        confirmingDisjoint = true
                    } else {
                        commit(start: w.start, end: w.end)
                    }
                }
                .buttonStyle(.noopPrimary).disabled(saving || !canSave).opacity(canSave ? 1 : 0.55)
            }
        }
        .padding(NoopMetrics.screenPadding)
        .frame(minWidth: 360)
        .background(NoopChromeSurface())
        .onChangeCompat(of: bed) { newBed in
            let corrected = SleepEditGuard.autoCorrectedBed(previousBed: previousBed, candidateBed: newBed,
                                                            originalWake: coverage.map { Date(timeIntervalSince1970: TimeInterval($0.upperBound)) },
                                                            now: Date())
            previousBed = corrected
            if corrected != newBed { bed = corrected }
        }
        .alert("Move this sleep?", isPresented: $confirmingDisjoint) {
            Button("Cancel", role: .cancel) {}
            Button("Move anyway") {
                guard let w = SleepEditGuard.clampedEditWindow(start: Int(bed.timeIntervalSince1970), end: Int(wake.timeIntervalSince1970), now: Int(Date().timeIntervalSince1970)) else { return }
                commit(start: w.start, end: w.end)
            }
        } message: {
            Text("This moves the night to a time with no recorded data. Stages can't be derived there, so it may show as empty until data covers it.")
        }
    }
}
