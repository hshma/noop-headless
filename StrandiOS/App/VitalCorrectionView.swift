#if os(iOS)
import SwiftUI
import StrandDesign
import WhoopStore

/// Settings › "Remove incorrect data": per-day per-metric purge for nightly vitals.
///
/// Durable like a sleep edit: `Repository.purgeVitalCell` deletes the stored point NOW from every
/// computed namespace AND persists a `day|key` token (`vitals.dismissedCells`), so the next
/// `analyzeRecent` recompute does not regenerate it and the next HealthKit `writeBack` does not
/// rewrite it. The same action deletes OUR Apple Health sample for that day+metric immediately
/// (`HealthKitBridge.deleteVitalCellFromHealth`, source-scoped to our own samples).
///
/// Covered cells: Resting HR, HRV/SDNN, Respiratory rate, Blood oxygen, Skin temperature
/// (mean + deviation), Sleep performance. Sleep totals are never touched — the row is kept, only
/// the reading is cleared, so Restore re-derives exactly that field on the next pass.
struct VitalCorrectionView: View {
    @EnvironmentObject var repo: Repository
    @EnvironmentObject var health: HealthKitBridge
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
        List {
            Section {
                Text("Remove a bad nightly reading — a hot-room skin-temp spike, a dropout HRV — from NOOP and Apple Health. It stays removed through the next sync, like an edited sleep.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !removed.isEmpty {
                Section {
                    ForEach(removed) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.day).font(.subheadline.weight(.semibold))
                                Text(item.key.label).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Restore") { restore(day: item.day, key: item.key) }
                                .buttonStyle(.bordered)
                                .disabled(busyKey != nil)
                        }
                    }
                } header: {
                    Text("Removed readings")
                } footer: {
                    Text("Restore lifts the suppression so the next analysis pass re-derives the reading from raw (computed nights) and the next Health sync rewrites it.")
                }
            }
            if rows.isEmpty {
                Section("Recent nights") {
                    Text("No scored days yet. Wear the strap overnight.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(rows, id: \.daily.day) { row in
                    daySection(row)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Remove incorrect data")
        .task(id: repo.refreshSeq) { await reload() }
        .task { await reload() }
    }

    private func daySection(_ row: Repository.VitalDayRow) -> some View {
        let day = row.daily.day
        return Section {
            vitalRow(day: day, key: .hrv, value: hrvText(row.daily))
            vitalRow(day: day, key: .restingHr, value: row.daily.restingHr.map { "\($0) bpm" })
            vitalRow(day: day, key: .respRate, value: row.daily.respRateBpm.map { String(format: "%.1f /min", $0) })
            vitalRow(day: day, key: .spo2, value: row.daily.spo2Pct.map { String(format: "%.0f%%", $0) })
            vitalRow(day: day, key: .skinTemp, value: skinText(row))
            vitalRow(day: day, key: .sleepPerf, value: row.sleepPerf.map { String(format: "%.0f", $0) })
        } header: {
            Text(day)
        }
    }

    private func hrvText(_ d: DailyMetric) -> String? {
        if let sdnn = d.avgSdnn { return String(format: "%.1f ms", sdnn) }
        if let hrv = d.avgHrv { return String(format: "%.1f ms", hrv) }
        return nil
    }

    private func skinText(_ row: Repository.VitalDayRow) -> String? {
        // Prefer the absolute mean (what Health receives); fall back to the deviation.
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
                Text(key.label).font(.subheadline)
                Text(isRemoved ? "Removed" : (value ?? "—"))
                    .font(.caption)
                    .foregroundStyle(isRemoved ? .secondary : .primary)
            }
            Spacer()
            if busyKey == token {
                ProgressView().controlSize(.mini)
            } else if isRemoved {
                Button("Restore") { restore(day: day, key: key) }
                    .buttonStyle(.bordered)
                    .disabled(busyKey != nil)
            } else {
                Button("Remove", role: .destructive) { purge(day: day, key: key) }
                    .buttonStyle(.bordered)
                    .disabled(busyKey != nil || value == nil)
            }
        }
    }

    private func purge(day: String, key: VitalCellKey) {
        let token = DismissedVitals.token(day: day, key: key)
        busyKey = token
        Task {
            await repo.purgeVitalCell(day: day, key: key)
            await health.deleteVitalCellFromHealth(day: day, key: key)
            await reload()
            busyKey = nil
        }
    }

    private func restore(day: String, key: VitalCellKey) {
        let token = DismissedVitals.token(day: day, key: key)
        busyKey = token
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
#endif
