import EventKit
import Foundation
import XCTest

final class RecurrenceTests: XCTestCase {
    // MARK: - Spec strings

    private func rule(_ text: String) throws -> Recurrence.Spec {
        guard case .rule(let spec) = try Recurrence.parseSpec(text) else {
            XCTFail("\(text) parsed as clear")
            throw Recurrence.InputError(message: "x")
        }
        return spec
    }

    func testSimpleFrequencies() throws {
        XCTAssertEqual(try rule("daily"), .init(frequency: .daily))
        XCTAssertEqual(try rule("Weekly"), .init(frequency: .weekly))
        XCTAssertEqual(try rule("monthly").interval, 1)
        XCTAssertEqual(try rule("yearly").frequency, .yearly)
    }

    func testIntervalsAndWeekdays() throws {
        XCTAssertEqual(try rule("daily x2").interval, 2)
        XCTAssertEqual(try rule("weekly x3 mon,wed,fri").weekdays.map(\.weekday), [2, 4, 6])
        XCTAssertEqual(try rule("weekly sunday,saturday").weekdays.map(\.weekday), [1, 7])
        XCTAssertEqual(try rule("weekly mon,wed,fri").weekdays.map(\.ordinal), [0, 0, 0])
    }

    func testMonthDaysAndOrdinalWeekdays() throws {
        XCTAssertEqual(try rule("monthly 1,15").monthDays, [1, 15])
        XCTAssertEqual(try rule("monthly -1").monthDays, [-1])
        XCTAssertEqual(try rule("monthly 4th-fri").weekdays, [.init(weekday: 6, ordinal: 4)])
        XCTAssertEqual(try rule("monthly last-fri").weekdays, [.init(weekday: 6, ordinal: -1)])
        XCTAssertEqual(try rule("monthly -2-mon").weekdays, [.init(weekday: 2, ordinal: -2)])
        let both = try rule("monthly x2 1st-mon,3rd-mon")
        XCTAssertEqual(both.interval, 2)
        XCTAssertEqual(both.weekdays.map(\.ordinal), [1, 3])
    }

    func testClearWords() throws {
        for word in ["clear", "none", "never", "NEVER"] {
            XCTAssertEqual(try Recurrence.parseSpec(word), .clear)
        }
    }

    func testBadSpecsAreRejected() {
        let bad = [
            "", "sometimes", "weekly funday", "monthly 4st-fri", "monthly 1,4th-fri",
            "monthly 0", "monthly 32", "daily x0", "daily x1000", "daily mon", "weekly 4th-fri",
            "monthly -6-fri", "daily x2 x3", "weekly mon tue",
        ]
        for text in bad {
            XCTAssertThrowsError(try Recurrence.parseSpec(text), text) { error in
                XCTAssertTrue(error is Recurrence.InputError, "\(text): \(error)")
            }
        }
    }

    // MARK: - Arguments

    private func setRule(_ value: Value) throws -> EKRecurrenceRule {
        guard case .set(let rule) = try Recurrence.change(from: value) else {
            XCTFail("\(value) cleared the rule")
            throw Recurrence.InputError(message: "x")
        }
        return rule
    }

    func testNullAndClearWordsClear() throws {
        guard case .clear = try Recurrence.change(from: .null) else { return XCTFail("null did not clear") }
        guard case .clear = try Recurrence.change(from: "never") else { return XCTFail("never did not clear") }
    }

    func testSpecStringBuildsTheRule() throws {
        let rule = try setRule("monthly x2 last-fri")
        XCTAssertEqual(rule.frequency, .monthly)
        XCTAssertEqual(rule.interval, 2)
        XCTAssertEqual(rule.daysOfTheWeek, [EKRecurrenceDayOfWeek(.friday, weekNumber: -1)])
    }

    func testObjectRoundTripsThroughValue() throws {
        let object: Value = [
            "frequency": "yearly",
            "interval": 2,
            "daysOfTheWeek": ["second tuesday"],
            "monthsOfTheYear": ["march", "november"],
            "setPositions": [-1],
            "end": ["count": 5],
        ]
        let rule = try setRule(object)
        XCTAssertEqual(Recurrence.value(for: rule), object)
        XCTAssertEqual(Recurrence.value(for: try setRule(Recurrence.value(for: rule))), object)
    }

    func testDateOnlyEndIncludesThatDay() throws {
        let rule = try setRule(["frequency": "daily", "end": ["date": "2030-01-31"]])
        let endDate = try XCTUnwrap(rule.recurrenceEnd?.endDate)
        let components = Calendar.current.dateComponents([.day, .hour, .minute, .second], from: endDate)
        XCTAssertEqual(components.day, 31)
        XCTAssertEqual(components.hour, 23)
        XCTAssertEqual(components.minute, 59)
        XCTAssertEqual(components.second, 59)
    }

    func testMalformedObjectsAreRejected() {
        let bad: [Value] = [
            .int(1),
            ["interval": 2],
            ["frequency": "hourly"],
            ["frequency": "daily", "interva": 2],
            ["frequency": "daily", "interval": 0],
            ["frequency": "daily", "interval": 1.5],
            ["frequency": "weekly", "daysOfTheWeek": ["sixth monday"]],
            ["frequency": "monthly", "daysOfTheMonth": [0]],
            ["frequency": "monthly", "daysOfTheMonth": 1],
            ["frequency": "yearly", "monthsOfTheYear": ["smarch"]],
            ["frequency": "daily", "end": ["date": "2030-01-01", "count": 2]],
            ["frequency": "daily", "end": [:]],
            ["frequency": "daily", "end": ["count": 0]],
            ["frequency": "daily", "end": ["until": "2030-01-01"]],
        ]
        for value in bad {
            XCTAssertThrowsError(try Recurrence.change(from: value), "\(value)") { error in
                XCTAssertTrue(error is Recurrence.InputError, "\(value): \(error)")
            }
        }
    }
}
