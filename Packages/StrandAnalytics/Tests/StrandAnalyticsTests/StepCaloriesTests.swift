import XCTest
@testable import StrandAnalytics

/// Tests `Calories.estimateDayActiveKcalFromSteps` — the STEP-derived active-energy rule of thumb
/// that GAP-FILLS Apple Health days reporting no active energy of their own. Expected values are
/// hand-computed from the linear law (`kcal = steps × 0.0005 × bodyMassKg`); the Kotlin twin
/// `StepCaloriesTest` asserts the SAME literals, which is the cross-platform parity contract.
final class StepCaloriesTests: XCTestCase {

    func testLinearInStepsAndMass() {
        // 10,000 steps @ 70 kg = 10,000 × 0.0005 × 70 = 350 — the canonical figure behind the law.
        XCTAssertEqual(Calories.estimateDayActiveKcalFromSteps(10_000, bodyMassKg: 70.0), 350.0, accuracy: 1e-9)
        // 8,412 steps @ 74.5 kg = 8,412 × 0.0005 × 74.5 = 313.347.
        XCTAssertEqual(Calories.estimateDayActiveKcalFromSteps(8_412, bodyMassKg: 74.5), 313.347, accuracy: 1e-9)
    }

    func testZeroStepsIsZero() {
        XCTAssertEqual(Calories.estimateDayActiveKcalFromSteps(0, bodyMassKg: 80.0), 0.0)
        XCTAssertEqual(Calories.estimateDayActiveKcalFromSteps(-5, bodyMassKg: 80.0), 0.0)
    }

    func testFallsBackTo70KgWhenMassMissingOrDegenerate() {
        // 5,000 steps with no mass = 5,000 × 0.0005 × 70 = 175.
        XCTAssertEqual(Calories.estimateDayActiveKcalFromSteps(5_000, bodyMassKg: nil), 175.0, accuracy: 1e-9)
        XCTAssertEqual(Calories.estimateDayActiveKcalFromSteps(5_000, bodyMassKg: 0.0), 175.0, accuracy: 1e-9)
        XCTAssertEqual(Calories.estimateDayActiveKcalFromSteps(5_000, bodyMassKg: -3.0), 175.0, accuracy: 1e-9)
    }

    func testHeavierUserScalesUp() {
        // A heavy very-active day stays sane: 20,000 steps @ 100 kg = 1,000 kcal.
        XCTAssertEqual(Calories.estimateDayActiveKcalFromSteps(20_000, bodyMassKg: 100.0), 1_000.0, accuracy: 1e-9)
    }
}