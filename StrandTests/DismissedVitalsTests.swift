import XCTest
import WhoopStore
@testable import Strand

/// Pins the durable vitals-suppression token model ("remove this reading", like a sleep edit).
final class DismissedVitalsTests: XCTestCase {
    func testTokenRoundTrip() {
        let t = DismissedVitals.token(day: "2026-09-02", key: .skinTemp)
        XCTAssertEqual(t, "2026-09-02|skinTemp")
        let cells = DismissedVitals.cells(from: [t])
        XCTAssertEqual(cells.count, 1)
        XCTAssertEqual(cells[0].day, "2026-09-02")
        XCTAssertEqual(cells[0].key, .skinTemp)
    }

    func testMalformedDropped() {
        let cells = DismissedVitals.cells(from: [
            "2026-09-02|skinTemp",
            "garbage",
            "2026-09-02|nope",
            "2026-9-2|hrv",
            "2026-09-02|",
        ])
        XCTAssertEqual(cells.count, 1)
        XCTAssertEqual(cells[0].key, .skinTemp)
    }

    func testAddRemoveIdempotent() {
        let added = DismissedVitals.adding(day: "2026-09-02", key: .hrv, to: [])
        XCTAssertEqual(added, ["2026-09-02|hrv"])
        let again = DismissedVitals.adding(day: "2026-09-02", key: .hrv, to: added)
        XCTAssertEqual(again, added)
        let removed = DismissedVitals.removing(day: "2026-09-02", key: .hrv, from: again)
        XCTAssertTrue(removed.isEmpty)
    }

    func testNulledKeepsSleep() {
        let row = DailyMetric(day: "2026-09-02", totalSleepMin: 425.0, efficiency: 0.9,
                              deepMin: 60, remMin: 90, lightMin: 200, disturbances: 5,
                              restingHr: 50, avgHrv: 84.0, recovery: 70, strain: 10, exerciseCount: 0,
                              spo2Pct: 97, skinTempDevC: 0.5, respRateBpm: 14,
                              steps: 5000, activeKcalEst: 400, avgSdnn: 87.0)
        let skinNulled = DismissedVitals.nulled(row, key: .skinTemp)
        XCTAssertNil(skinNulled.skinTempDevC)
        XCTAssertEqual(skinNulled.totalSleepMin, 425.0)
        XCTAssertEqual(skinNulled.avgHrv, 84.0)
        let hrvNulled = DismissedVitals.nulled(row, key: .hrv)
        XCTAssertNil(hrvNulled.avgHrv)
        XCTAssertNil(hrvNulled.avgSdnn)
        XCTAssertEqual(hrvNulled.restingHr, 50)
    }

    func testMetricPointSuppressionMapping() {
        let suppressed: Set<String> = ["2026-09-02|skinTemp"]
        XCTAssertTrue(DismissedVitals.suppressesMetricPoint(day: "2026-09-02", key: "skin_temp_mean", in: suppressed))
        XCTAssertFalse(DismissedVitals.suppressesMetricPoint(day: "2026-09-02", key: "sleep_performance", in: suppressed))
        XCTAssertFalse(DismissedVitals.suppressesMetricPoint(day: "2026-09-01", key: "skin_temp_mean", in: suppressed))
        let perf: Set<String> = ["2026-09-02|sleepPerf"]
        XCTAssertTrue(DismissedVitals.suppressesMetricPoint(day: "2026-09-02", key: "sleep_performance", in: perf))
    }

    func testApplyingSuppression() {
        let row = DailyMetric(day: "2026-09-02", totalSleepMin: 425.0, efficiency: nil,
                              deepMin: nil, remMin: nil, lightMin: nil, disturbances: nil,
                              restingHr: 50, avgHrv: 84.0, recovery: nil, strain: nil, exerciseCount: nil,
                              spo2Pct: 97, skinTempDevC: 0.5, respRateBpm: 14,
                              steps: nil, activeKcalEst: nil, avgSdnn: 87.0)
        let out = DismissedVitals.applyingSuppression(to: row, suppressed: ["2026-09-02|skinTemp", "2026-09-02|hrv"])
        XCTAssertNil(out.skinTempDevC)
        XCTAssertNil(out.avgHrv)
        XCTAssertNil(out.avgSdnn)
        XCTAssertEqual(out.restingHr, 50)
        XCTAssertEqual(out.totalSleepMin, 425.0)
    }
}
