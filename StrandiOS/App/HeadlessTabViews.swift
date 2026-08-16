#if os(iOS)
import SwiftUI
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
                }

                Divider().overlay(StrandPalette.hairline)

                statusRow("Last synced", value: lastSyncLine)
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
                if let battery = live.batteryPct {
                    statusRow("Battery", value: "\(Int(battery.rounded()))%")
                }
                statusRow("Last strap sync", value: strapSyncLine)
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
        guard let t = live.lastSyncedAt else { return String(localized: "Never") }
        return Date(timeIntervalSince1970: t).formatted(.relative(presentation: .named))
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

    @State private var renameTarget: PairedDevice?
    @State private var renameDraft = ""
    @State private var removeTarget: PairedDevice?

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
                Text(device.model.isEmpty ? device.brand : device.model)
                    .font(StrandFont.caption)
                    .foregroundStyle(StrandPalette.textTertiary)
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
        Button("Remove", role: .destructive) { removeTarget = device }
    }
}

// MARK: - Settings

/// The Settings tab — deliberately thin: appearance plus an About block. Full app settings were part
/// of the stripped analytics UI (Screens/SettingsView), out of scope for the headless agent.
struct SettingsTab: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var behavior: BehaviorStore
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue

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

    /// Bridges the phone buzz alarm's minutes-since-midnight store value to a DatePicker's Date.
    private var buzzTimeBinding: Binding<Date> {
        Binding(
            get: {
                var c = DateComponents()
                c.hour = behavior.phoneBuzzAlarmMinutes / 60
                c.minute = behavior.phoneBuzzAlarmMinutes % 60
                return Calendar.current.date(from: c) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                behavior.phoneBuzzAlarmMinutes = (c.hour ?? 7) * 60 + (c.minute ?? 0)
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
                Section("About") {
                    LabeledContent("Version", value: appVersion)
                    LabeledContent("Sync agent", value: "Headless iOS build")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
        }
    }

    /// The phone buzz alarm (fork): NOOP itself sends the confirmed strap-buzz command at the set time,
    /// and on WHOOP 4.0 ALSO arms the strap's own firmware alarm (the confirmed SET_CLOCK + SET_ALARM_TIME
    /// path), so the strap fires band-side even when NOOP is suspended. The app is usually alive overnight
    /// as the sync agent, so the in-process timer still fires as the fallback; a repeating backup
    /// notification covers the rest. While the strap is connected the buzz repeats until the wearer
    /// double-taps the band.
    @ViewBuilder private var alarmSection: some View {
        Section {
            Toggle(isOn: $behavior.phoneBuzzAlarmEnabled) {
                Label("Buzz my strap from the phone", systemImage: "iphone.radiowaves.left.and.right")
            }
            if behavior.phoneBuzzAlarmEnabled {
                DatePicker("Buzz at", selection: buzzTimeBinding, displayedComponents: .hourAndMinute)
                HStack(spacing: 8) {
                    ForEach(Self.weekdayOrder, id: \.self) { dow in
                        let selected = Self.daySelected(dow, in: behavior.phoneBuzzAlarmWeekdays)
                        Text(String(Self.weekdayShorts[dow - 1].prefix(1)))
                            .font(.caption)
                            .foregroundStyle(selected ? StrandPalette.surfaceBase : StrandPalette.textSecondary)
                            .frame(width: 30, height: 30)
                            .background(selected ? StrandPalette.accent : StrandPalette.surfaceInset, in: Circle())
                            .contentShape(Circle())
                            .onTapGesture {
                                behavior.phoneBuzzAlarmWeekdays = Self.toggledDay(dow, in: behavior.phoneBuzzAlarmWeekdays)
                            }
                    }
                }
                Text(Self.weekdaySummary(behavior.phoneBuzzAlarmWeekdays))
                    .font(.caption)
                    .foregroundStyle(StrandPalette.textTertiary)
            }
        } header: {
            Text("Alarms")
        } footer: {
            Text(behavior.phoneBuzzAlarmEnabled
                 ? "On WHOOP 4.0 this arms the strap's own firmware alarm AND sends the confirmed buzz here, so it fires band-side even when NOOP is closed; on other straps it's the phone-driven buzz while the app runs, plus a backup notification for when it isn't. While the strap is connected the buzz repeats every few seconds until you double-tap the band. It needs a connection at that moment, or within half an hour after."
                 : "Have NOOP buzz your strap from the phone at a time you set — on WHOOP 4.0 it also arms the strap's own band-side alarm.")
        }
        .onChange(of: behavior.phoneBuzzAlarmEnabled) { _ in model.applyPhoneBuzzAlarm() }
        .onChange(of: behavior.phoneBuzzAlarmMinutes) { _ in model.applyPhoneBuzzAlarm() }
        .onChange(of: behavior.phoneBuzzAlarmWeekdays) { _ in model.applyPhoneBuzzAlarm() }
    }
}
#endif