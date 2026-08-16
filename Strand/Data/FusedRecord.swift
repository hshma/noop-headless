import Foundation
import StrandAnalytics
import WhoopStore

/// Value types for the "Your Data, Fused" read-only record. Kept here (rather than in `Screens/`) so
/// the headless iOS build can exclude the screen UI while `AppModel.buildTodayFusedRecord` still has
/// its snapshot types. Pure data; see FusedRecordView for how the screen renders them.

/// One resolved metric row for the fused record — the engine's `FusedMetricPoint` plus the display
/// label + unit the screen needs to render it. The Wave 3 Repository adapter builds these from the
/// rows it already loads (it owns the metric→label/unit mapping there, or reuses this one).
public struct FusedRow: Identifiable, Equatable {
    public let point: FusedMetricPoint
    /// Human label for the metric ("Resting HR", "Steps", "Sleep").
    public let label: String
    /// Optional accent colour world for the row's value (per-metric tint), defaulted to primary text.
    public let accentHex: String?

    public var id: String { point.metric }

    public init(point: FusedMetricPoint, label: String, accentHex: String? = nil) {
        self.point = point
        self.label = label
        self.accentHex = accentHex
    }
}

/// The whole fused day-record the screen renders. Built by the Wave 3 Repository adapter; passed in
/// via init so the view stays pure and previewable.
public struct FusedRecord: Equatable {
    /// The resolved rows, in display order (importance-first, per the hub rule).
    public let rows: [FusedRow]
    /// The device that OWNS the day's scores (from `DayOwnerResolver`) — shown as the day badge so the
    /// scores' single-owner invariant stays honest. Nil when no scored owner exists yet.
    public let dayOwner: FusionSource?
    /// How many distinct sources contributed across the whole record. Drives the single-source
    /// degradation: when ≤ 1 the screen shows a plain record with no provenance noise.
    public let contributingSourceCount: Int

    public init(rows: [FusedRow], dayOwner: FusionSource?, contributingSourceCount: Int) {
        self.rows = rows
        self.dayOwner = dayOwner
        self.contributingSourceCount = contributingSourceCount
    }
}