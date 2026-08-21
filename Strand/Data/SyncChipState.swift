import Foundation

// MARK: - Sync status chip state
//
// #245: the sync-status state used by the Devices screen's larger sync card, resolved once from
// `LiveState`. THREE states mean the ABSENCE of active syncing reads as "caught up", not
// "missing indicator" (the real #245 confusion): actively offloading → `⟳ N`; idle with a known
// last-sync → `✓ Xm`; a 5/MG whose history sync is experimental (live-connected, no completed offload
// yet) → `✓ live`. `.hidden` only on a true cold start (the building-scores note owns that case). Twin
// of Android `SyncStatusChip`.
//
// Lives in `Data/` (not `Screens/`) so the headless iOS build can exclude the Today screen UI while
// `DevicesView` still shows the sync chips.

enum SyncChipState: Equatable {
    case syncing(chunks: Int)
    case synced(agoText: String)
    case experimentalLive
    case hidden

    @MainActor
    static func resolve(live: LiveState) -> SyncChipState {
        if live.backfilling { return .syncing(chunks: live.syncChunksThisSession) }
        if let ts = live.lastSyncedDataTs { return .synced(agoText: shortAgo(TimeInterval(ts))) }
        if let ts = live.lastSyncedAt { return .synced(agoText: shortAgo(ts)) }
        if live.historySyncExperimental { return .experimentalLive }
        return .hidden
    }

    /// Compact relative age for the status card ("now" / "Nm" / "Nh" / "Nd") — deliberately terse.
    /// "now" is the only word in here (the rest is digits + a unit letter), so it's the only piece that
    /// needs a catalog entry to translate; localized here rather than at each of the two call sites.
    private static func shortAgo(_ ts: TimeInterval) -> String {
        let secs = max(0, Int(Date().timeIntervalSince1970 - ts))
        if secs < 60 { return String(localized: "now") }
        let mins = secs / 60
        if mins < 60 { return "\(mins)m" }
        let hrs = mins / 60
        if hrs < 24 { return "\(hrs)h" }
        return "\(hrs / 24)d"
    }
}