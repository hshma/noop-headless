#if os(iOS)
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
        List {
            if sessions.isEmpty {
                Section {
                    Text("No sleep sessions yet. Wear the strap overnight.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(rows) { row in
                        sleepRow(row.session)
                    }
                } header: {
                    Text("Adjust bed and wake times. Edits are re-staged from raw and survive the next sync. Edited nights can be recomputed individually.")
                } footer: {
                    Text("Recompute re-derives stages, HRV, resting HR, respiratory rate and skin temperature for that night using the same engines as nightly analysis, then pushes to Health.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Sleep history")
        .task(id: repo.refreshSeq) {
            sessions = await repo.allSleepSessions()
        }
        .sheet(item: $editTarget) { target in
            SleepHistoryEditorSheet(session: target.session) { newStart, newEnd in
                await saveEdit(session: target.session, newStart: newStart, newEnd: newEnd)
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
        let mins = max(0, (session.endTs - session.effectiveStartTs) / 60)
        let length = mins >= 60 ? "\(mins/60)h \(mins%60)m" : "\(mins)m"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(wakeDay.formatted(date: .abbreviated, time: .omitted))
                            .font(.subheadline.weight(.semibold))
                        Text(isEdited ? "Edited" : "Detected")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(isEdited ? StrandPalette.accent : StrandPalette.textTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(isEdited ? AnyShapeStyle(StrandPalette.accent.opacity(0.15)) : AnyShapeStyle(StrandPalette.surfaceInset),
                                        in: Capsule())
                    }
                    Text("\(bed.formatted(date: .omitted, time: .shortened)) – \(wake.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(length).font(.caption2).foregroundStyle(.tertiary)
                }
                Spacer()
            }
            if isEdited {
                HStack(spacing: 10) {
                    if let feedback = recomputeFeedback[session.startTs] {
                        Text(feedback)
                            .font(.caption)
                            .foregroundStyle(feedback.hasPrefix("Recomputed") ? Color.green : Color.red)
                            .transition(.opacity)
                    }
                    Spacer()
                    Button {
                        recomputeNight(session)
                    } label: {
                        if recomputingStartTs == session.startTs {
                            HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("…") }
                                .font(.footnote)
                        } else {
                            Label("Recompute", systemImage: "arrow.triangle.2.circlepath")
                                .font(.footnote.weight(.semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(recomputingStartTs != nil)
                    .accessibilityLabel("Recompute metrics for this night")
                    Button("Edit") { editTarget = EditTarget(session: session) }
                        .buttonStyle(.bordered)
                        .disabled(recomputingStartTs != nil)
                        .accessibilityLabel(isEdited ? "Edit sleep times (edited)" : "Edit sleep times")
                }
            } else {
                HStack {
                    Spacer()
                    Button("Edit") { editTarget = EditTarget(session: session) }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Edit sleep times")
                }
            }
        }
    }

    /// Recompute vitals for ONE edited night. Determines the wake-day from the session's `endTs`
    /// and delegates to the engine's targeted pipeline; on success triggers the HealthKit
    /// force-write-back so the corrected values reach Health immediately.
    private func recomputeNight(_ session: CachedSleepSession) {
        recomputingStartTs = session.startTs
        recomputeFeedback[session.startTs] = nil
        Task {
            let day = AnalyticsEngine.dayString(session.endTs, offsetSec: TimeZone.current.secondsFromGMT())
            let ok = await intelligence.recomputeMetrics(forWakeDay: day)
            var healthNote = ""
            if ok {
                let pushed = await model.healthForceWriteBack?() ?? false
                healthNote = pushed ? "" : " (Health write failed)"
            }
            recomputingStartTs = nil
            recomputeFeedback[session.startTs] = ok
                ? String(localized: "Recomputed.\(healthNote)")
                : String(localized: "No usable data under this night to re-derive vitals from.")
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
        NavigationStack {
            Form {
                Section("Correct when you went to bed and woke. Stages are re-derived; the edit is kept through the next sync.") {
                    DatePicker("Asleep", selection: $bed, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
                    DatePicker("Woke", selection: $wake, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
                }
                if let w = validatedWindow {
                    let mins = max(0, (w.end - w.start) / 60)
                    Section { Text("Length \(mins/60)h \(mins%60)m").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Edit sleep times")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        guard let w = validatedWindow else { return }
                        if let c = coverage, SleepEditGuard.isDisjoint(newStart: w.start, newEnd: w.end, coverageStart: c.lowerBound, coverageEnd: c.upperBound) {
                            confirmingDisjoint = true
                        } else {
                            commit(start: w.start, end: w.end)
                        }
                    }.disabled(saving || validatedWindow == nil)
                }
            }
            .onChange(of: bed) { _, newBed in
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
}
#endif
