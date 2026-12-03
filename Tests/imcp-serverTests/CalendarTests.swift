import EventKit
import Foundation
import XCTest

final class CalendarTests: XCTestCase {
    // MARK: - Colors

    func testColors() throws {
        XCTAssertEqual(try CalendarColor.parse("Blue").hex, "#007AFF")
        XCTAssertEqual(try CalendarColor.parse("#ff8d28").hex, "#FF8D28")
        XCTAssertEqual(try CalendarColor.parse("grey"), try CalendarColor.parse("gray"))
        XCTAssertThrowsError(try CalendarColor.parse("chartreuse")) {
            XCTAssertTrue($0 is CalendarColor.InvalidColor)
        }
        XCTAssertThrowsError(try CalendarColor.parse("#12345"))
        XCTAssertThrowsError(try CalendarColor.parse("#GGGGGG"))
    }

    // MARK: - Recurrence

    func testARecurringEventChangesHowItRepeatsOnlyFromAnOccurrenceOn() {
        XCTAssertThrowsError(try CalendarService.checkRecurrenceChange(eventIsRecurring: true, span: .thisEvent)) {
            XCTAssertTrue($0 is Recurrence.InputError, "\($0)")
        }
        XCTAssertNoThrow(try CalendarService.checkRecurrenceChange(eventIsRecurring: true, span: .futureEvents))
        XCTAssertNoThrow(try CalendarService.checkRecurrenceChange(eventIsRecurring: false, span: .thisEvent))
    }

    func testEventValuesCarryTheRecurrenceRule() throws {
        let event = EKEvent(eventStore: EKEventStore())
        event.title = "Standup"
        event.startDate = Date(timeIntervalSince1970: 1_800_000_000)
        event.endDate = event.startDate.addingTimeInterval(900)
        guard case .set(let rule) = try Recurrence.change(from: "weekly mon,wed") else {
            return XCTFail("the spec cleared the rule")
        }
        event.recurrenceRules = [rule]

        let root = try XCTUnwrap(CalendarService.value(for: event).objectValue)
        XCTAssertEqual(root["name"], "Standup")
        XCTAssertEqual(root["@context"], "https://schema.org")
        XCTAssertEqual(root["recurrence"], Recurrence.value(for: rule))

        let item = try XCTUnwrap(CalendarService.value(for: event, isListItem: true).objectValue)
        XCTAssertNil(item["@context"])
        XCTAssertEqual(item["recurrence"], Recurrence.value(for: rule))

        event.recurrenceRules = nil
        XCTAssertNil(try CalendarService.value(for: event).objectValue?["recurrence"])
    }
}
