import XCTest
@testable import Strand

/// Pins the sleep READ window's end bound.
///
/// This one bound has now produced the same user-visible bug twice. #500 fixed it for PAST days but left
/// TODAY capped at `dayStart + 18h`, so a day-sleeper (asleep ~12:00, awake ~20:00) — still inside today
/// when they wake — had every wake reported as a flat **18:00** until local midnight, at which point the
/// day became past, the other branch took over, and the same night silently re-scored to the real time.
///
/// It is invisible in a build and invisible in a strap log: the trace shows a perfectly well-formed sleep
/// run that simply ends at 18:00:00. It cost three wrong diagnoses (offload lag, the `minSleepMin` gate,
/// clock drift) before the reproduction — "it fixes itself at 00:01" — identified the branch. Hence tests
/// on the bound itself rather than on the pipeline around it.
final class SleepReadWindowTests: XCTestCase {

    /// 2026-08-14 00:00 and 2026-08-15 00:00 in Athens (UTC+3) — the night from the reported capture.
    /// Passed EXPLICITLY now that the bound is DST-aware: a fixed offset keeps every expectation here
    /// machine-independent, and `tz` defaults to `.current` for production callers.
    private let tz = TimeZone(secondsFromGMT: 10_800)
    // Fri 14 Aug 2026 00:00 +03 == 2026-08-13T21:00Z. The previous constant (1_786_690_800) was
    // 10:00 +03 that day, so `dayStart` was not the local midnight the function contract assumes:
    // nextMidnight floored to 14 h after "today" and every today-window assertion failed. Pure
    // fixture repair; the function under test is unchanged.
    private let today = 1_786_654_800          // Fri 14 Aug 00:00 +03
    private var tomorrow: Int { today + 86_400 }

    private func end(dayStart: Int, nowLocalMidnight: Int, now: Int) -> Int {
        IntelligenceEngine.sleepReadWindowEnd(dayStart: dayStart, nowLocalMidnight: nowLocalMidnight,
                                              now: now, tz: tz!)
    }

    // MARK: - Today

    /// The regression. The wearer woke at 20:41; the read must reach it.
    func testTodayReadsPastSixPMWhenTheWearerIsStillAwakeLater() {
        let wake = today + 20 * 3_600 + 41 * 60      // 20:41
        let now = wake + 20 * 60                     // they check the app at 21:01
        let end = end(dayStart: today, nowLocalMidnight: today, now: now)
        XCTAssertGreaterThanOrEqual(end, wake,
                                    "read window ends before the wake — it would report a flat 18:00")
        XCTAssertNotEqual(end, today + 18 * 3_600, "the 18:00 cap is back")
    }

    /// Today must never read into the future — the only property the old bound actually secured.
    func testTodayNeverReadsPastNow() {
        let now = today + 9 * 3_600                  // 09:00
        let end = end(dayStart: today, nowLocalMidnight: today, now: now)
        XCTAssertEqual(end, now)
    }

    /// …and never past the day's own end, even if `now` has somehow run on.
    func testTodayIsStillBoundedByTheNextLocalMidnight() {
        let now = today + 30 * 3_600                 // absurd, but the bound must hold
        let end = end(dayStart: today, nowLocalMidnight: today, now: now)
        XCTAssertEqual(end, tomorrow)
    }

    /// Early in the morning the window is still short — nothing here widens it beyond the present.
    func testTodayEarlyMorningIsCappedAtNowNotAtSixPM() {
        let now = today + 2 * 3_600                  // 02:00
        let end = end(dayStart: today, nowLocalMidnight: today, now: now)
        XCTAssertEqual(end, now)
        XCTAssertLessThan(end, today + 18 * 3_600)
    }

    // MARK: - Past days

    /// A past day reads the whole day — this is the half #500 already fixed, pinned so it stays fixed.
    func testAPastDayReadsThroughToTheNextLocalMidnight() {
        let yesterday = today - 86_400
        let now = today + 21 * 3_600
        let end = end(dayStart: yesterday, nowLocalMidnight: today, now: now)
        XCTAssertEqual(end, today, "a past day must read to its own next midnight")
    }

    /// A past day's window must NOT be shortened by `now` — that would re-truncate old nights.
    func testAPastDayIsNotClampedByNow() {
        let longAgo = today - 10 * 86_400
        let end = end(dayStart: longAgo, nowLocalMidnight: today, now: today + 60)
        XCTAssertEqual(end, longAgo + 86_400)
    }

    // MARK: - The rollover itself

    /// The reported symptom, expressed directly: the SAME night must not read differently either side of
    /// local midnight. Before the fix the 00:01 reading reached 20:41 and the 23:59 one stopped at 18:00.
    func testTheSameNightReadsTheSameJustBeforeAndJustAfterMidnight() {
        let wake = today + 20 * 3_600 + 41 * 60

        // 23:59, still "today"
        let before = end(dayStart: today, nowLocalMidnight: today, now: today + 86_340)
        // 00:01, now a past day
        let after = end(dayStart: today, nowLocalMidnight: tomorrow, now: tomorrow + 60)

        XCTAssertGreaterThanOrEqual(before, wake, "pre-midnight read still truncates the wake")
        XCTAssertGreaterThanOrEqual(after, wake)
        XCTAssertEqual(after, tomorrow)
    }
}

// MARK: - DST days (#dst-bucketing follow-up)

/// The bound must land on the true LOCAL civil midnight even when the civil day is not 86 400 s long.
/// Instants are built through Calendar/DateComponents in America/New_York so the fixtures stay correct
/// regardless of epoch arithmetic mistakes.
final class SleepReadWindowDSTTests: XCTestCase {
    private let ny = TimeZone(identifier: "America/New_York")!

    private func midnight(_ year: Int, _ month: Int, _ day: Int) -> Int {
        var c = DateComponents()
        c.year = year; c.month = month; c.day = day; c.hour = 0
        c.timeZone = ny
        return Int(Calendar(identifier: .gregorian).date(from: c)!.timeIntervalSince1970)
    }

    /// Fall-back 2026-11-01 is a 25-h day in New York: the read window must reach the REAL next local
    /// midnight (Nov 2 00:00 EST), one hour LATER than the naive `dayStart + 86_400`, so the repeated
    /// 01:00-02:00 hour stays inside that night's stager input. Exercised through the PAST-DAY branch
    /// (`dayStart < nowLocalMidnight`) — the shape where the bound under test is returned verbatim;
    /// on the today branch `min(nextMidnight, now)` collapses to `now` whenever `now` sits before
    /// midnight, which for these fixtures it always does (a 25-h day ends 25 h after its start).
    func testFallBackDayReadsToTrueNextMidnight() {
        let dayStart = midnight(2026, 11, 1)
        XCTAssertEqual(dayStart + 86_400, midnight(2026, 11, 2) - 3_600,
                       "fixture sanity: naive step lands an hour short")
        let end = IntelligenceEngine.sleepReadWindowEnd(dayStart: dayStart,
                                                        nowLocalMidnight: midnight(2026, 11, 3),
                                                        now: midnight(2026, 11, 3), tz: ny)
        XCTAssertEqual(end, midnight(2026, 11, 2),
                       "a 25-h day's read window must end at the true local midnight")
    }

    /// Spring-forward 2026-03-08 is a 23-h day: the window must be pulled BACK onto the real midnight.
    /// Same past-day shape as the fall-back twin above.
    func testSpringForwardDayReadsToTrueNextMidnight() {
        let dayStart = midnight(2026, 3, 8)
        XCTAssertEqual(dayStart + 86_400, midnight(2026, 3, 9) + 3_600,
                       "fixture sanity: naive step overshoots by an hour")
        let end = IntelligenceEngine.sleepReadWindowEnd(dayStart: dayStart,
                                                        nowLocalMidnight: midnight(2026, 3, 10),
                                                        now: midnight(2026, 3, 10), tz: ny)
        XCTAssertEqual(end, midnight(2026, 3, 9),
                       "a 23-h day's read window must end at the true local midnight")
    }
}
