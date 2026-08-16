#if os(iOS)
import SwiftUI
import StrandDesign

/// iOS navigation shell — the headless sync-agent shell.
///
/// macOS uses a `NavigationSplitView` sidebar (`RootView`); the OLD iOS app used a four-tab `TabView`
/// of analytics screens. The headless build keeps just three tabs: **Sync** (Apple Health + band status
/// + manual sync), **Devices** (pair/manage the strap via the shared `AddDeviceWizard`), and
/// **Settings** (appearance + about). Everything else that lived in this file — the More index, the
/// centre-FAB quick actions, the `NavRouter` sheet routing, the Home-Screen quick-action handling, the
/// per-tab `NavigationPath` reselect machinery — was part of the stripped analytics UI and is gone.
struct RootTabView: View {
    /// Refresh-on-launch (the shared Repository). Detached + utility priority is handled inside the
    /// screens; a plain launch refresh warms the caches once so Devices/Sync read fresh data.
    @EnvironmentObject private var repo: Repository

    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            SyncTab()
                .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                .tag(0)
            DevicesTab()
                .tabItem { Label("Devices", systemImage: "applewatch") }
                .tag(1)
            SettingsTab()
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag(2)
        }
        .tint(StrandPalette.accent)
        .task {
            await repo.refresh()
        }
    }
}
#endif