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
}
