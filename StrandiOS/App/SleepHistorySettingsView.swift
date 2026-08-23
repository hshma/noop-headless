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
                    Button {
                        recomputing = true
                        recomputeFeedback = nil
                        Task {
                            let report = await intelligence.recomputeMetricsForEditedNights()
                            let pushed = await model.healthForceWriteBack?() ?? false
                            recomputing = false
                            if report.editedDays == 0 {
                                recomputeFeedback = String(localized: "No edited nights to recompute.")
                            } else if report.daysRecomputed == 0 {
                                recomputeFeedback = String(localized: "Edited nights found, but no usable data under them to re-derive vitals from.")
                            } else if pushed {
                                recomputeFeedback = String(localized: "Metrics recomputed for \(report.daysRecomputed) edited nights and pushed to Health.")
                            } else {
                                recomputeFeedback = String(localized: "Metrics recomputed, but the Health write failed.")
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
                    .disabled(recomputing)
                    if let recomputeFeedback {
                        Text(recomputeFeedback).font(.caption).foregroundStyle(StrandPalette.statusPositive)
                    }
                    Text("Re-derives stages, HRV, resting HR, respiratory rate and skin temperature for any night you corrected, using the same engines as nightly analysis.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Section {
                    ForEach(rows) { row in
                        sleepRow(row.session)
                    }
                } header: {
                    Text("Adjust bed and wake times. Edits are re-staged from raw and survive the next sync.")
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
        return HStack {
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
            Button("Edit") { editTarget = EditTarget(session: session) }
                .buttonStyle(.bordered)
                .accessibilityLabel(isEdited ? "Edit sleep times (edited)" : "Edit sleep times")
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
