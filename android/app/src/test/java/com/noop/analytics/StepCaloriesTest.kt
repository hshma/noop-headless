package com.noop.analytics

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Tests Calories.estimateDayActiveKcalFromSteps — the STEP-derived active-energy rule of
 * thumb that GAP-FILLS Health days reporting no active energy of their own. Expected values
 * are hand-computed from the linear law (kcal = steps × 0.0005 × bodyMassKg); the Swift twin
 * `StepCaloriesTests` asserts the SAME literals, which is the cross-platform parity contract.
 */
class StepCaloriesTest {

    @Test
    fun stepCalories_linearInStepsAndMass() {
        // 10,000 steps @ 70 kg = 10,000 × 0.0005 × 70 = 350 — the canonical figure behind the law.
        assertEquals(350.0, Calories.estimateDayActiveKcalFromSteps(10_000, 70.0), 1e-9)
        // 8,412 steps @ 74.5 kg = 8,412 × 0.0005 × 74.5 = 313.347.
        assertEquals(313.347, Calories.estimateDayActiveKcalFromSteps(8_412, 74.5), 1e-9)
    }

    @Test
    fun stepCalories_zeroStepsIsZero() {
        assertEquals(0.0, Calories.estimateDayActiveKcalFromSteps(0, 80.0), 1e-9)
        assertEquals(0.0, Calories.estimateDayActiveKcalFromSteps(-5, 80.0), 1e-9)
    }

    @Test
    fun stepCalories_fallsBackTo70KgWhenMassMissingOrDegenerate() {
        // 5,000 steps with no mass = 5,000 × 0.0005 × 70 = 175.
        assertEquals(175.0, Calories.estimateDayActiveKcalFromSteps(5_000, null), 1e-9)
        assertEquals(175.0, Calories.estimateDayActiveKcalFromSteps(5_000, 0.0), 1e-9)
        assertEquals(175.0, Calories.estimateDayActiveKcalFromSteps(5_000, -3.0), 1e-9)
    }

    @Test
    fun stepCalories_heavierUserScalesUp() {
        // A heavy very-active day stays sane: 20,000 steps @ 100 kg = 1,000 kcal.
        assertEquals(1_000.0, Calories.estimateDayActiveKcalFromSteps(20_000, 100.0), 1e-9)
    }
}