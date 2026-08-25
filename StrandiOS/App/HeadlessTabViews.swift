#if os(iOS)
import SwiftUI
import UIKit
import StrandDesign
import WhoopStore

/// The headless iOS shell's tab contents. Three tabs only: Sync (Apple Health + band status + a
/// manual sync trigger), Devices (pair/manage the strap), and Settings (appearance + about). All
/// analytics/Liquid screens, the More list, quick actions and the navigation router are stripped
/// from this build; those views live in Strand/Screens and Strand/Liquid and are excluded in
/// project.yml.

// MARK: - Sync

/// The Sync tab: the headless agent's home. Shows the two things the shell exists to do — keep the
/// band's data flowing and publish it into Apple Health — plus the knobs to make each happen.
struct SyncTab: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveState
    @EnvironmentObject private var health: HealthKitBridge
    @EnvironmentObject private var repo: Repository

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    healthCard
                    bandCard
                }
                .padding(16)
            }
            .background(StrandPalette.surfaceBase.ignoresSafeArea())
            .navigationTitle("Sync")
        }
    }

    // MARK: Apple Health

    private var healthCard: some View {
        NoopCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(health.auth == .authorized ? StrandPalette.metricRose : StrandPalette.textSecondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Health")
                            .font(StrandFont.headline)
                            .foregroundStyle(StrandPalette.textPrimary)
                        Text(healthStatusLine)
                            .font(StrandFont.subhead)
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                    Spacer()
                    if health.syncing {
                        ProgressView().tint(StrandPalette.accent)
                    }
                }

                if health.auth != .authorized {
                    Button {
                        Task { await health.requestAuthorization() }
                    } label: {
                        Label("Enable Apple Health", systemImage: "link.badge.plus")
                            .font(StrandFont.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StrandPalette.accent)
                    .disabled(health.auth == .unavailable || health.auth == .entitlementMissing)
                } else if health.needsWritePermission {
                    // #1278: HealthKit only auto-presents the permission sheet for types a user has never
                    // answered, so a granting user (or a legacy user HealthKit won't re-prompt) can be
                    // authorized overall yet unable to write a newer type like Body Temperature. Offer a
                    // direct re-request (registers the type with HealthKit even when no sheet is shown —
                    // exercising a pending write type creates its toggle under Settings › Health › Data
                    // Access & Devices) and surface the manual path instead of silently dropping samples.
                    Label("Some write types are off. Request access, or enable them in Settings › Health › Data Access & Devices › NOOP.", systemImage: "exclamationmark.triangle")
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.statusWarning)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        Task { await health.requestAuthorization() }
                    } label: {
                        Label("Request access", systemImage: "link.badge.plus")
                            .font(StrandFont.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StrandPalette.statusWarning)
                }

                Divider().overlay(StrandPalette.hairline)

                statusRow("Last synced", value: lastSyncLine)
                if HealthWriteFeature.disabledCount > 0 {
                    Text("\(HealthWriteFeature.disabledCount) write type\(HealthWriteFeature.disabledCount == 1 ? "" : "s") switched off — Settings › Apple Health.")
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.textTertiary)
                }
                if let error = health.lastError {
                    Text(error)
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.statusCritical)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    runHealthSync()
                } label: {
                    Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                        .font(StrandFont.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(StrandPalette.accent)
                .disabled(health.syncing || health.auth != .authorized)
            }
        }
        // #1278: a Settings › Health round-trip flips a write toggle while the app is absent, so the
        // warning ("some write types are off") and its Request-access button would otherwise persist
        // after access was granted. Recompute the flag from the live share statuses on each visit.
        .onAppear { health.refreshNeedsWritePermission() }
    }

    private var healthStatusLine: String {
        switch health.auth {
        case .authorized:
            return String(localized: "On. New strap data is written back automatically.")
        case .denied:
            return String(localized: "Denied. Enable it in Settings › Health › Data Access & Devices.")
        case .unknown:
            return String(localized: "Not set up yet.")
        case .unavailable:
            return String(localized: "Apple Health is not available on this device.")
        case .entitlementMissing:
            return String(localized: "This build was re-signed without the HealthKit entitlement, so it can't reach Apple Health directly.")
        }
    }

    private var lastSyncLine: String {
        guard let last = health.lastSync else { return String(localized: "Never") }
        return last.formatted(.relative(presentation: .named))
    }

    private func runHealthSync() {
        Task {
            await HealthSyncRefreshCoordinator.run(
                sync: { await health.sync() },
                refresh: {
                    await model.refreshAfterAppleHealthSync(authorized: health.auth == .authorized)
                }
            )
        }
    }

    // MARK: Band

    private var bandCard: some View {
        NoopCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "applewatch")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(live.connected ? StrandPalette.accent : StrandPalette.textSecondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Band")
                            .font(StrandFont.headline)
                            .foregroundStyle(StrandPalette.textPrimary)
                        Text(connectionLine)
                            .font(StrandFont.subhead)
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                    Spacer()
                    if live.backfilling {
                        ProgressView().tint(StrandPalette.accent)
                    }
                }

                Divider().overlay(StrandPalette.hairline)

                if let bpm = model.bpm ?? live.heartRate, live.connected {
                    statusRow("Heart rate", value: "\(bpm) bpm")
                }
                statusRow("Data synced up to", value: strapSyncLine)
                sleepSyncRow
                if live.backfilling {
                    statusRow("Backfill", value: live.syncChunksThisSession > 0
                              ? String(localized: "Syncing… \(live.syncChunksThisSession) chunks")
                              : String(localized: "Syncing…"))
                }
                if let error = live.lastSyncError {
                    Text(error)
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.statusWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    model.ble.requestSync(.foreground)
                } label: {
                    Label("Sync strap now", systemImage: "arrow.triangle.2.circlepath")
                        .font(StrandFont.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(StrandPalette.accent)
                .disabled(!live.connected)
            }
        }
    }

    private var connectionLine: String {
        if live.connected {
            return live.pairingHint != nil
                ? String(localized: "Connected · not paired")
                : String(localized: "Connected")
        }
        return live.bonded ? String(localized: "Paired, not connected") : String(localized: "Not connected")
    }

    private var strapSyncLine: String {
        if let ts = live.lastSyncedDataTs {
            return Date(timeIntervalSince1970: TimeInterval(ts)).formatted(.relative(presentation: .named))
        }
        guard let t = live.lastSyncedAt else { return String(localized: "Never") }
        return Date(timeIntervalSince1970: t).formatted(.relative(presentation: .named))
    }

    /// True when the MOST RECENT sleep session's wake-up falls on today's local calendar day — i.e.
    /// last night's sleep has been recorded and synced to the store. `repo.sleeps` is oldest→newest.
    private var lastSleepEndedToday: Bool {
        guard let latest = repo.sleeps.last else { return false }
        let wakeDay = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(latest.endTs)))
        return wakeDay == Calendar.current.startOfDay(for: Date())
    }

    private var sleepSyncRow: some View {
        statusRow("Sleep", value: lastSleepEndedToday
            ? String(localized: "Recorded today ✓")
            : String(localized: "Not yet today"))
    }

    private func statusRow(_ title: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(StrandFont.subhead).foregroundStyle(StrandPalette.textTertiary)
            Spacer()
            Text(value).font(StrandFont.subhead).foregroundStyle(StrandPalette.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Devices

/// The Devices tab — a thin band manager over `DeviceRegistry`: list, make active, rename, remove,
/// and pair new straps via the shared `AddDeviceWizard`. This replaces the (Screens-excluded)
/// full `DevicesView` for the headless build.
struct DevicesTab: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveState

    @State private var showPairSheet = false

    var body: some View {
        NavigationStack {
            Group {
                if let registry = model.deviceRegistry {
                    DevicesList(registry: registry)
                } else {
                    // The registry is built once the on-device store opens (a beat after launch). Show a
                    // calm pending note rather than an empty screen in that brief window.
                    VStack(spacing: 12) {
                        ProgressView().tint(StrandPalette.accent)
                        Text("Getting your devices ready")
                            .font(StrandFont.headline)
                            .foregroundStyle(StrandPalette.textPrimary)
                        Text("NOOP is opening your on-device data.")
                            .font(StrandFont.subhead)
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                }
            }
            .background(StrandPalette.surfaceBase.ignoresSafeArea())
            .navigationTitle("Devices")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showPairSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Pair a new device")
                }
            }
            .sheet(isPresented: $showPairSheet) {
                NavigationStack {
                    AddDeviceWizard(live: live, onClose: { showPairSheet = false })
                        .environmentObject(model)
                        .environmentObject(live)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { showPairSheet = false }
                            }
                        }
                }
            }
        }
    }
}

/// The resolved-device list body. Split out so it observes the registry's `@Published devices` /
/// `activeDeviceId` directly; the parent only observes the registry becoming non-nil.
private struct DevicesList: View {
    @ObservedObject var registry: DeviceRegistry
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveState

    @State private var renameTarget: PairedDevice?
    @State private var renameDraft = ""
    @State private var removeTarget: PairedDevice?
    @State private var firmwareTarget: PairedDevice?

    private var activeDevices: [PairedDevice] { registry.devices.filter { $0.status != .archived } }

    var body: some View {
        List {
            Section {
                ForEach(activeDevices) { device in
                    row(device)
                        .contextMenu { contextMenu(for: device) }
                }
                Button {
                    registry.reload()
                } label: {
                    Label("Refresh devices", systemImage: "arrow.clockwise")
                }
            } footer: {
                Text("WHOOP is NOOP's primary, fully-supported band. Other heart-rate straps stream live heart rate and HRV.")
            }
        }
        .listStyle(.insetGrouped)
        .alert("Rename device",
               isPresented: Binding(get: { renameTarget != nil },
                                    set: { if !$0 { renameTarget = nil } }),
               presenting: renameTarget) { device in
            TextField("Name", text: $renameDraft)
            Button("Cancel", role: .cancel) { renameTarget = nil }
            Button("Save") {
                registry.rename(device.id, to: renameDraft)
                renameTarget = nil
            }
        } message: { device in
            Text("Give \(device.brand) \(device.model) a name you'll recognise.")
        }
        .alert("Remove this device?",
               isPresented: Binding(get: { removeTarget != nil },
                                    set: { if !$0 { removeTarget = nil } }),
               presenting: removeTarget) { device in
            Button("Cancel", role: .cancel) { removeTarget = nil }
            Button("Remove", role: .destructive) {
                // #78: actually RELEASE the BLE link, not just archive the registry row — otherwise NOOP
                // keeps re-grabbing the strap, holding it connected so it can never enter pairing mode.
                model.ble.forgetDevice(device.peripheralId)
                registry.archive(device.id)
                removeTarget = nil
            }
        } message: { device in
            Text("Remove \(device.displayName)? NOOP will stop connecting to it. Its recorded data is kept and you can re-add it any time.")
        }
        .alert("Firmware",
               isPresented: Binding(get: { firmwareTarget != nil },
                                    set: { if !$0 { firmwareTarget = nil } }),
               presenting: firmwareTarget) { device in
            Button("OK", role: .cancel) { firmwareTarget = nil }
        } message: { device in
            Text(firmwareText(for: device))
        }
    }

    /// The strap's firmware build. Prefer the live handshake value (WHOOP 4.0 `fw_harvard` parsed at
    /// connect); fall back to the last-known persisted value, which is WHOOP-only, so a non-WHOOP
    /// device (Oura) never inherits it. Mirrors the macOS Devices card's resolution.
    private func firmwareText(for device: PairedDevice) -> String {
        if device.status == .active, live.connected, let fw = live.strapFirmware { return fw }
        if SourceCoordinator.isWhoop(device),
           let fw = UserDefaults.standard.string(forKey: "noop.lastFirmware") { return fw }
        return "Unknown — connect once to read it."
    }

    private func row(_ device: PairedDevice) -> some View {
        HStack(spacing: 12) {
            Image(systemName: device.sourceKind == .oura ? "circle.circle" : "applewatch")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(device.status == .active ? StrandPalette.accent : StrandPalette.textSecondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName)
                    .font(StrandFont.body)
                    .foregroundStyle(StrandPalette.textPrimary)
//                Text(device.model.isEmpty ? device.brand : device.model)
//                    .font(StrandFont.caption)
//                    .foregroundStyle(StrandPalette.textTertiary)
                if device.status == .active, live.connected {
                    if let battery = live.batteryPct {
                        Text("Battery \(Int(battery.rounded()))%")
                            .font(StrandFont.caption)
                            .foregroundStyle(StrandPalette.textTertiary)
                    } else {
                        Text("Battery -")
                            .font(StrandFont.caption)
                            .foregroundStyle(StrandPalette.textTertiary)
                    }
                }
            }
            Spacer()
            if device.status == .active {
                StatePill("Active", tone: .positive, showsDot: true)
            } else if !device.isImportSource {
                StatePill("Paired", tone: .neutral, showsDot: false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // I-1: an import source is a data partition, not a live device — never offer activation.
            if device.status == .paired && !device.isImportSource {
                registry.setActive(device.id)
            }
        }
        .accessibilityLabel("\(device.displayName), \(device.status.rawValue)")
    }

    @ViewBuilder
    private func contextMenu(for device: PairedDevice) -> some View {
        if device.status == .paired && !device.isImportSource {
            Button("Make active") { registry.setActive(device.id) }
        }
        Button("Rename") {
            renameDraft = device.nickname ?? device.displayName
            renameTarget = device
        }
        Button("Show firmware") { firmwareTarget = device }
        Button("Remove", role: .destructive) { removeTarget = device }
    }
}

// MARK: - Settings

/// The Settings tab — deliberately thin: appearance plus an About block. Full app settings were part
/// of the stripped analytics UI (Screens/SettingsView), out of scope for the headless agent.
struct SettingsTab: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveState
    @EnvironmentObject private var behavior: BehaviorStore
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    // Wake-sensitivity slider (SleepStagerV3 operating point, StagerV3Prefs).
    @AppStorage(StagerV3Prefs.wakeSensitivityKey) private var wakeSensitivity = StagerV3Prefs.defaultWakeSensitivity
    // Per-type Apple Health write gates (#health-write-toggles) — the SAME keys the bridge reads
    // (HealthWritePrefs); all default ON so an untouched install writes exactly as before.
    @AppStorage(HealthWriteFeature.sleep.key) private var writeSleepEnabled = true
    @AppStorage(HealthWriteFeature.heartRate.key) private var writeHeartRateEnabled = true
    @AppStorage(HealthWriteFeature.restingHeartRate.key) private var writeRestingHeartRateEnabled = true
    @AppStorage(HealthWriteFeature.hrvSdnn.key) private var writeHrvSdnnEnabled = true
    @AppStorage(HealthWriteFeature.respiratoryRate.key) private var writeRespiratoryRateEnabled = true
    @AppStorage(HealthWriteFeature.wristTemp.key) private var writeWristTempEnabled = true
    @AppStorage(HealthWriteFeature.stepActiveKcal.key) private var writeStepActiveKcalEnabled = true
    @AppStorage(HealthWriteFeature.bmrRestingKcal.key) private var writeBmrRestingKcalEnabled = true
    @State private var diagnosticsBusy = false
    @State private var diagnosticsError: String?

    private var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return "\(v) (\(b))"
    }

    /// Calendar weekday numbers laid out Monday-first (Mon…Sun → 2,3,4,5,6,7,1), matching the alarm UI.
    private static let weekdayOrder = [2, 3, 4, 5, 6, 7, 1]
    private static let weekdayShorts = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    private static func daySelected(_ dow: Int, in days: Set<Int>) -> Bool { days.isEmpty || days.contains(dow) }

    /// Toggle one weekday, normalising "every day" at both ends so the empty set always means every day.
    private static func toggledDay(_ dow: Int, in days: Set<Int>) -> Set<Int> {
        var next: Set<Int>
        if days.isEmpty {
            next = Set(1...7)
            next.remove(dow)
        } else if days.contains(dow) {
            next = days
            next.remove(dow)
        } else {
            next = days
            next.insert(dow)
        }
        return next.count == 7 ? [] : next
    }

    private static func weekdaySummary(_ days: Set<Int>) -> String {
        if days.isEmpty || days.count == 7 { return "Every day" }
        if days == Set(2...6) { return "Weekdays" }
        if days == Set([1, 7]) { return "Weekends" }
        return weekdayOrder.filter { days.contains($0) }.map { weekdayShorts[$0 - 1] }.joined(separator: ", ")
    }

    /// Bridges the smart alarm's minutes-since-midnight store value to a DatePicker's Date.
    private var alarmTimeBinding: Binding<Date> {
        Binding(
            get: {
                var c = DateComponents()
                c.hour = behavior.smartAlarmMinutes / 60
                c.minute = behavior.smartAlarmMinutes % 60
                return Calendar.current.date(from: c) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                behavior.smartAlarmMinutes = (c.hour ?? 7) * 60 + (c.minute ?? 0)
            }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Appearance") {
                    Picker("Appearance", selection: $appearanceRaw) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Label(mode.label, systemImage: mode.symbol)
                                .tag(mode.rawValue)
                        }
                    }
                }
                alarmSection
                backgroundSyncSection
                healthWriteSection
                Section("Sleep history") {
                    NavigationLink(destination: SleepHistorySettingsView()
                        .environmentObject(model.repo)
                        .environmentObject(model.intelligence)) {
                        Label("Edit past nights", systemImage: "bed.double.fill")
                    }
                    Text("Adjust bed and wake times for any recorded night. Edits are re-staged from raw and kept through the next sync.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Staging") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Wake sensitivity")
                            Spacer()
                            Text("Wake prior \(StagerV3Prefs.labelPercent(wakeSensitivity))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $wakeSensitivity, in: 0...1, step: 0.05)
                        Text("How readily lighter sleep reads as wake. Nights re-stage after the next analysis pass.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .onChangeCompat(of: wakeSensitivity) { _ in
                        Task {
                            await model.intelligence.analyzeRecent()
                            await model.repo.refresh()
                        }
                    }
                }
                diagnosticsSection
                Section("About") {
                    LabeledContent("Version", value: appVersion)
                    LabeledContent("Sync agent", value: "Headless iOS build")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .alert("Export failed", isPresented: Binding(
                get: { diagnosticsError != nil },
                set: { if !$0 { diagnosticsError = nil } }
            )) {
                Button("OK", role: .cancel) { diagnosticsError = nil }
            } message: {
                Text(diagnosticsError ?? "")
            }
            // Self-heal the background catch-up schedule on every visit (background refresh is
            // single-shot and iOS can drop a pending request on a process restart).
            .onAppear { BackgroundSync.activateIfEnabled() }
        }
    }

    /// The strap wake-alarm (native band-side alarm on WHOOP 4.0, confirmed #535). This is the headless
    /// iOS twin of the macOS `SmartAlarmView.strapAlarmCard` (excluded from this target): NOOP arms the
    /// strap's own firmware alarm over BLE so it buzzes at the wake time even when the phone is asleep
    /// or NOOP is closed; a repeating backup notification covers the times the phone isn't there.
    @ViewBuilder private var alarmSection: some View {
        Section {
            Toggle(isOn: $behavior.smartAlarmEnabled) {
                Label("Wake me with a strap buzz", systemImage: "alarm.fill")
            }
            if behavior.smartAlarmEnabled {
                DatePicker("Wake at", selection: alarmTimeBinding, displayedComponents: .hourAndMinute)
                HStack(spacing: 8) {
                    ForEach(Self.weekdayOrder, id: \.self) { dow in
                        let selected = Self.daySelected(dow, in: behavior.smartAlarmWeekdays)
                        Text(String(Self.weekdayShorts[dow - 1].prefix(1)))
                            .font(.caption)
                            .foregroundStyle(selected ? StrandPalette.surfaceBase : StrandPalette.textSecondary)
                            .frame(width: 30, height: 30)
                            .background(selected ? StrandPalette.accent : StrandPalette.surfaceInset, in: Circle())
                            .contentShape(Circle())
                            .onTapGesture {
                                behavior.smartAlarmWeekdays = Self.toggledDay(dow, in: behavior.smartAlarmWeekdays)
                            }
                    }
                }
                Text(Self.weekdaySummary(behavior.smartAlarmWeekdays))
                    .font(.caption)
                    .foregroundStyle(StrandPalette.textTertiary)
            }
        } header: {
            Text("Alarms")
        } footer: {
            Text("Arm the strap to buzz at a wake time, powered by the strap's own firmware — it fires even with NOOP closed.")
        }
        .onChange(of: behavior.smartAlarmEnabled) { _ in model.applySmartAlarm() }
        .onChange(of: behavior.smartAlarmMinutes) { _ in model.applySmartAlarm() }
        .onChange(of: behavior.smartAlarmWeekdays) { _ in model.applySmartAlarm() }

        smartWakeSection
    }

    /// Smart wake (#3.26, EXPERIMENTAL): inside the chosen window before the wake time, watch live
    /// heart rate and buzz early when the wearer is not in a deep-like stretch. The firmware alarm at
    /// the target time ALWAYS stays armed as fallback — a wrong or missed smart wake degrades to today's
    /// normal alarm, never to oversleeping. HR-only heuristic (approximate); needs the strap connected
    /// through the night, so keep the phone nearby.
    @ViewBuilder private var smartWakeSection: some View {
        Section {
            Toggle(isOn: $behavior.smartWakeEnabled) {
                Label("Smart wake (light sleep)", systemImage: "sun.and.horizon.fill")
            }
            if behavior.smartWakeEnabled && behavior.smartAlarmEnabled {
                Picker("May fire up to", selection: $behavior.smartWakeWindowMinutes) {
                    Text("15 min before").tag(15)
                    Text("30 min before").tag(30)
                    Text("45 min before").tag(45)
                }
                .pickerStyle(.menu)
            }
        } header: {
            Text("Smart wake")
        } footer: {
            if !behavior.smartAlarmEnabled {
                Text("Requires “Wake me with a strap buzz” — it uses the same wake time, and that firmware buzz stays as the guaranteed fallback.")
            } else {
                Text("Experimental heart-rate heuristic, approximate by design. Needs the strap connected through the window (keep your phone nearby). The firmware buzz still fires at your wake time no matter what.")
            }
        }
    }

    /// Per-type Apple Health write gates (#health-write-toggles): each row switches ONE synced data
    /// type on/off; the bridge reads the same keys at the writeBack funnel. Skip-future-only — already
    /// synced samples stay in Apple Health, and re-enabling resumes on the next pass.
    private var healthWriteSection: some View {
        Section {
            writeToggle("Sleep stages", systemImage: "bed.double.fill", feature: .sleep, $writeSleepEnabled)
            writeToggle("Heart rate stream", systemImage: "waveform.path.ecg", feature: .heartRate, $writeHeartRateEnabled)
            writeToggle("Resting heart rate", systemImage: "heart.circle", feature: .restingHeartRate, $writeRestingHeartRateEnabled)
            writeToggle("HRV / SDNN", systemImage: "waveform", feature: .hrvSdnn, $writeHrvSdnnEnabled)
            writeToggle("Respiratory rate", systemImage: "wind", feature: .respiratoryRate, $writeRespiratoryRateEnabled)
            writeToggle("Wrist temperature", systemImage: "thermometer.medium", feature: .wristTemp, $writeWristTempEnabled)
            writeToggle("Step calories (gap-fill)", systemImage: "figure.walk", feature: .stepActiveKcal, $writeStepActiveKcalEnabled)
            writeToggle("BMR resting energy", systemImage: "flame.fill", feature: .bmrRestingKcal, $writeBmrRestingKcalEnabled)
        } header: {
            Text("Apple Health")
        } footer: {
            Text("What NOOP writes INTO Apple Health. Switching a type off stops future writes — anything already synced stays. Re-enabling resumes on the next sync.")
        }
    }

    private func writeToggle(_ title: LocalizedStringKey, systemImage: String,
                             feature: HealthWriteFeature, _ enabled: Binding<Bool>) -> some View {
        Toggle(isOn: enabled) {
            Label(title, systemImage: systemImage)
                .font(StrandFont.subhead)
        }
        .tint(StrandPalette.accent)
        .accessibilityLabel(Text("Write \(title) to Apple Health"))
    }

    /// Headless background catch-up (default ON): a BGAppRefresh window periodically attaches to the
    /// strap and pulls recent data, then pushes it into Apple Health — so a night synced while the app
    /// was closed reaches Health without a reopen. iOS decides when the window arrives, so the copy is
    /// honest about cadence and about the locked-phone limit (the data-protected store is unreadable
    /// while locked — `BackgroundSync` re-submits and the next window tries again).
    @ViewBuilder private var backgroundSyncSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { BackgroundSync.isEnabled },
                set: { BackgroundSync.isEnabled = $0 }
            )) {
                Label("Sync in the background", systemImage: "arrow.triangle.2.circlepath")
                    .font(StrandFont.subhead)
            }
            if let last = BackgroundSync.lastRunAt {
                LabeledContent("Last catch-up", value: last.formatted(.relative(presentation: .named)))
            }
            switch UIApplication.shared.backgroundRefreshStatus {
            case .available:
                LabeledContent("Background refresh", value: "On")
            case .denied:
                LabeledContent("Background refresh", value: "Off for NOOP")
                    .foregroundStyle(StrandPalette.statusWarning)
            case .restricted:
                LabeledContent("Background refresh", value: "Restricted")
                    .foregroundStyle(StrandPalette.statusWarning)
            @unknown default:
                LabeledContent("Background refresh", value: "Unknown")
            }
        } header: {
            Text("Background catch-up")
        } footer: {
            Text("NOOP periodically wakes when iOS allows to pull recent strap data into Apple Health — even when you don't open the app. Best while your phone is unlocked or charging.")
        }
    }

    /// Diagnostic export — the two report artifacts the stripped Settings/Test Centre normally host.
    /// Both reuse the exact shared flows the macOS Settings uses, so nothing leaves the device unless
    /// the user chooses where to send them. The strap log carries the per-night `resp` / `hrv diag`
    /// lines; the database is a whole `.noopbak` snapshot of the store.
    @ViewBuilder private var diagnosticsSection: some View {
        Section {
            Button {
                shareStrapLog()
            } label: {
                Label("Share strap log", systemImage: "doc.text.fill")
            }
            .disabled(diagnosticsBusy)

            Button {
                shareDatabase()
            } label: {
                Label("Share database", systemImage: "arrow.down.doc.fill")
            }
            .disabled(diagnosticsBusy)
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Strap log gets the live connection log, including the nightly respiration and HRV diagnostics. Database is a full .noopbak snapshot of everything NOOP has recorded.")
        }
    }

    /// Both exporters hop straight back onto the MainActor after their first await: `diagnosticsBusy`
    /// / `diagnosticsError` are view state (MainActor-isolated), `live.exportableLogText` reads
    /// LiveState's MainActor log buffer concurrently appended by BLE, and FileExport presents a
    /// UIKit share sheet. Without the annotation the unstructured Task resumed off-main after
    /// `await`ing a @MainActor callee — background-thread mutation + a real data race on the log.
    @MainActor private func shareStrapLog() {
        guard !diagnosticsBusy else { return }
        diagnosticsBusy = true
        Task { @MainActor in
            let extra = await DebugDataDiagnostics.dynamicLines(repo: model.repo)
            FileExport.exportText(live.exportableLogText(extraHeaderLines: extra),
                                  suggestedName: FileExport.timestampedName("noop-strap-log", ext: "txt"))
            diagnosticsBusy = false
        }
    }

    @MainActor private func shareDatabase() {
        guard !diagnosticsBusy else { return }
        diagnosticsBusy = true
        Task { @MainActor in
            let result = await DataBackup.runExport(checkpoint: { await model.repo.checkpointForBackup() })
            diagnosticsBusy = false
            if case .failure(let message) = result {
                diagnosticsError = message
            }
        }
    }
}
#endif
