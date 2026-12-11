import Foundation
@testable import MacToolCore
import XCTest

final class DailyRefreshScheduleTests: XCTestCase {
    func testUsesAllThreeLocalTimesAndRollsOverToTomorrow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let formatter = ISO8601DateFormatter()
        let times = [
            "2026-12-10T22:59:59Z",
            "2026-12-10T23:00:00Z",
            "2026-12-11T04:30:00Z",
            "2026-12-11T10:00:00Z",
            "2026-12-11T23:00:00Z",
        ]
        let dates = try times.map { try XCTUnwrap(formatter.date(from: $0)) }
        for (start, expected) in zip(dates, dates.dropFirst()) {
            XCTAssertEqual(DailyRefreshSchedule.nextDate(after: start, calendar: calendar), expected)
        }
    }

    func testUsesTheCurrentLocalTimeAfterADaylightSavingChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let formatter = ISO8601DateFormatter()
        let saturdayEvening = try XCTUnwrap(formatter.date(from: "2026-03-08T02:00:00Z"))
        let sundayMorning = try XCTUnwrap(formatter.date(from: "2026-03-08T14:00:00Z"))
        XCTAssertEqual(DailyRefreshSchedule.nextDate(after: saturdayEvening, calendar: calendar), sundayMorning)
    }
}
