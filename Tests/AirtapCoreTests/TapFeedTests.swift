import XCTest
@testable import AirtapCore

final class TapFeedTests: XCTestCase {
    func testThePeakIsTheLoudestSinceItWasLastTaken() {
        let tap = TapFeed()
        tap.record(peak: 0.2)
        tap.record(peak: 0.7)
        tap.record(peak: 0.4)
        XCTAssertEqual(tap.takePeak(), 0.7)
        XCTAssertEqual(tap.takePeak(), 0, "taking it starts over")
    }
}
