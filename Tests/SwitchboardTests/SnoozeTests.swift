import XCTest
@testable import Switchboard

@MainActor
final class SnoozeTests: XCTestCase {
    private func date(_ string: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: string)!
    }

    private func choices(at now: String) -> [String: Date] {
        Dictionary(uniqueKeysWithValues: EdgeToolbarController.snoozeChoices(now: date(now)).map { ($0.0, $0.1) })
    }

    func testWednesdayMorning() {
        let c = choices(at: "2026-10-07 10:00")  // a Wednesday
        XCTAssertEqual(c["In 1 hour"], date("2026-10-07 11:00"))
        XCTAssertEqual(c["In 3 hours"], date("2026-10-07 13:00"))
        XCTAssertEqual(c["This evening, 6 PM"], date("2026-10-07 18:00"))
        XCTAssertEqual(c["Tomorrow, 9 AM"], date("2026-10-08 09:00"))
        XCTAssertEqual(c["Monday, 9 AM"], date("2026-10-12 09:00"))
    }

    func testNoEveningWithinTheHour() {
        let c = choices(at: "2026-10-07 17:30")
        XCTAssertNil(c["This evening, 6 PM"])
        XCTAssertNotNil(c["Tomorrow, 9 AM"])
    }

    func testNoMondayWhenItsTomorrow() {
        let c = choices(at: "2026-10-11 10:00")  // a Sunday: Monday 9 AM is "tomorrow"
        XCTAssertNil(c["Monday, 9 AM"])
        XCTAssertEqual(c["Tomorrow, 9 AM"], date("2026-10-12 09:00"))
    }

    func testChoicesAreInOrder() {
        let dates = EdgeToolbarController.snoozeChoices(now: date("2026-10-07 10:00")).map(\.1)
        XCTAssertEqual(dates, dates.sorted())
    }
}
