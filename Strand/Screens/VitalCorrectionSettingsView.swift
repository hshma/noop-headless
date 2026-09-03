import SwiftUI
import StrandDesign
import StrandAnalytics
import WhoopStore

/// macOS twin of the iOS `VitalCorrectionView`: per-day per-metric purge for nightly vitals.
///
/// Durable like a sleep edit — `Repository.purgeVitalCell` deletes the stored point NOW and
/// persists a `day|key` token so the next `analyzeRecent` does not regenerate it. macOS has no
/// HealthKit bridge; the Health half is removed on the next iOS `writeBack` (which skips
/// suppressed cells) or immediately from the iOS Settings action
/// (`HealthKitBridge.deleteVitalCellFromHealth`).
struct VitalCorrectionSettingsView: View {
    @EnvironmentObject var repo: Repository
    @State private var rows: [Repository.VitalDayRow] = []
    @State private var suppressed: Set<String> = []
    @State private var busyKey: String?
    @State private var removed: [RemovedVital] = []

    struct RemovedVital: Identifiable {
        let day: String
        let key: VitalCellKey
        var id: String { "\(day)|\(key.rawValue)" }
    }

    var body: some View {
        ScreenScaffold(title: "Remove incorrect data",
                       subtitle: "Remove a bad nightly reading from NOOP. It stays removed through the next sync, like an edited sleep.") {
            VStack(spacing: NoopMetrics.gap) {
                if !removed.isEmpty {
                    NoopCard(padding: NoopMetrics.cardPadding, tint: StrandPalette.textTertiary) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Removed readings")
                                .font(StrandFont.subhead.weight(.semibold))
                                .foregroundStyle(StrandPalette.textPrimary)
                            ForEach(removed) { item in
                                HStack {
                                    Text("\(item.day) · \(item.key.label)")
                                        .font(StrandFont.footnote)
                                        .foregroundStyle(StrandPalette.textSecondary)
                                    Spacer()
                                    Button("Restore") { restore(day: item.day, key: item.key) }
                                        .buttonStyle(LiquidPressStyle())
                                        .disabled(busyKey != nil)
                                }
                            }
                            Text("Restore lifts the suppression so the next analysis pass re-derives the reading from raw.")
                                .font(StrandFont.caption)
                                .foregroundStyle(StrandPalette.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if rows.isEmpty {
                    NoopCard(padding: 20, tint: StrandPalette.restColor) {
                        Text("No scored days yet. Wear the strap overnight.")
                            .font(StrandFont.footnote)
                            .foregroundStyle(StrandPalette.textTertiary)
                    }
                } else {
                    ForEach(rows, id: \.daily.day) { row in
                        dayCard(row)
                    }
                }
            }
        }
        .task(id: repo.refreshSeq) { await reload() }
        .task { await reload() }
    }

    private func dayCard(_ row: Repository.VitalDayRow) -> some View {
        let day = row.daily.day
        return NoopCard(padding: NoopMetrics.cardPadding, tint: StrandPalette.restColor) {
            VStack(alignment: .leading, spacing: 8) {
                Text(day)
                    .font(StrandFont.subhead.weight(.semibold))
                    .foregroundStyle(StrandPalette.textPrimary)
                vitalRow(day: day, key: .hrv, value: hrvText(row.daily))
                vitalRow(day: day, key: .restingHr, value: row.daily.restingHr.map { "\($0) bpm" })
                vitalRow(day: day, key: .respRate, value: row.daily.respRateBpm.map { String(format: "%.1f /min", $0) })
                vitalRow(day: day, key: .spo2, value: row.daily.spo2Pct.map { String(format: "%.0f%%", $0) })
                vitalRow(day: day, key: .skinTemp, value: skinText(row))
                vitalRow(day: day, key: .sleepPerf, value: row.sleepPerf.map { String(format: "%.0f", $0) })
            }
        }
    }

    private func hrvText(_ d: DailyMetric) -> String? {
        if let sdnn = d.avgSdnn { return String(format: "%.1f ms", sdnn) }
        if let hrv = d.avgHrv { return String(format: "%.1f ms", hrv) }
        return nil
    }

    private func skinText(_ row: Repository.VitalDayRow) -> String? {
        if let m = row.skinMean { return String(format: "%.1f °C", m) }
        if let dev = row.daily.skinTempDevC { return String(format: "%+.2f °C vs baseline", dev) }
        return nil
    }

    @ViewBuilder
    private func vitalRow(day: String, key: VitalCellKey, value: String?) -> some View {
        let token = DismissedVitals.token(day: day, key: key)
        let isRemoved = suppressed.contains(token)
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(key.label).font(StrandFont.footnote).foregroundStyle(StrandPalette.textPrimary)
                Text(isRemoved ? "Removed" : (value ?? "—"))
                    .font(StrandFont.caption)
                    .foregroundStyle(StrandPalette.textTertiary)
            }
            Spacer()
            if busyKey == token {
                ProgressView().controlSize(.mini)
            } else if isRemoved {
                Button("Restore") { restore(day: day, key: key) }
                    .buttonStyle(LiquidPressStyle())
                    .disabled(busyKey != nil)
            } else {
                Button("Remove") { purge(day: day, key: key) }
                    .buttonStyle(LiquidPressStyle())
                    .disabled(busyKey != nil || value == nil)
            }
        }
    }

    private func purge(day: String, key: VitalCellKey) {
        busyKey = DismissedVitals.token(day: day, key: key)
        Task {
            await repo.purgeVitalCell(day: day, key: key)
            await reload()
            busyKey = nil
        }
    }

    private func restore(day: String, key: VitalCellKey) {
        busyKey = DismissedVitals.token(day: day, key: key)
        Task {
            await repo.allowVitalReDetection(day: day, key: key)
            await reload()
            busyKey = nil
        }
    }

    private func reload() async {
        rows = await repo.vitalDayRows(daysBack: 30)
        suppressed = Set(UserDefaults.standard.stringArray(forKey: Repository.dismissedVitalsDefaultsKey) ?? [])
        removed = DismissedVitals.cells(from: Array(suppressed)).map { RemovedVital(day: $0.day, key: $0.key) }
    }
}
