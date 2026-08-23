import SwiftUI
import StrandDesign
import StrandAnalytics
import WhoopStore

struct SleepHistorySettingsView: View {
    @EnvironmentObject var repo: Repository
    @EnvironmentObject var intelligence: IntelligenceEngine
    @EnvironmentObject var model: AppModel
    @State private var sessions: [CachedSleepSession] = []
    @State private var editTarget: EditTarget?
    @State private var recomputing = false
    @State private var recomputeFeedback: String?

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

    /// The recompute card's blurb. Only iOS has an Apple Health surface to mention.
    private var recomputeBlurb: LocalizedStringKey {
        #if os(iOS)
        "Re-derives stages, HRV, resting HR, respiratory rate and skin temperature for any night you corrected, using the same engines as the nightly analysis. Results sync to HealthKit on the next Health sync."
        #else
        "Re-derives stages, HRV, resting HR, respiratory rate and skin temperature for any night you corrected, using the same engines as the nightly analysis."
        #endif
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
                        NoopCard(padding: NoopMetrics.cardPadding, tint: StrandPalette.accent) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Recompute metrics for edited nights")
                                    .font(StrandFont.subhead.weight(.semibold))
                                    .foregroundStyle(StrandPalette.textPrimary)
                                Text(recomputeBlurb)
                                    .font(StrandFont.caption)
                                    .foregroundStyle(StrandPalette.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button {
                                    recomputing = true
                                    recomputeFeedback = nil
                                    Task {
                                        let report = await intelligence.recomputeMetricsForEditedNights()
                                        #if os(iOS)
                                        let pushed = await model.healthForceWriteBack?() ?? false
                                        #endif
                                        recomputing = false
                                        if report.editedDays == 0 {
                                            recomputeFeedback = String(localized: "No edited nights to recompute.")
                                        } else if report.daysRecomputed == 0 {
                                            recomputeFeedback = String(localized: "Edited nights found, but no usable data under them to re-derive vitals from.")
                                        } else {
                                            #if os(iOS)
                                            recomputeFeedback = pushed
                                                ? String(localized: "Metrics recomputed for \(report.daysRecomputed) edited nights and pushed to Health.")
                                                : String(localized: "Metrics recomputed, but the Health write failed.")
                                            #else
                                            recomputeFeedback = String(localized: "Metrics recomputed for \(report.daysRecomputed) edited nights.")
                                            #endif
                                        }
                                        sessions = await repo.allSleepSessions()
                                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                                        recomputeFeedback = nil
                                    }
                                } label: {
                                    if recomputing {
                                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Recomputing…") }
                                    } else {
                                        Label("Recompute metrics", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                }
                                .buttonStyle(.noopPrimary)
                                .disabled(recomputing)
                                if let recomputeFeedback {
                                    Text(recomputeFeedback)
                                        .font(StrandFont.caption)
                                        .foregroundStyle(StrandPalette.statusPositive)
                                        .transition(.opacity)
                                }
                            }
                        }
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
                    Spacer()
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

    private func saveEdit(session: CachedSleepSession, newStart: Int, newEnd: Int) async {
        await repo.editSleepTimes(detectedStartTs: session.startTs, oldEndTs: session.endTs,
                                  storedStagesJSON: session.stagesJSON,
                                  newStartTs: newStart, newEndTs: newEnd)
        await intelligence.analyzeRecent()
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


