import Foundation
import XCTest
@testable import TokenBar

final class QuotaSampleLookupTests: XCTestCase {
    func testKnownResetBreaksADecreasingLineAndItsPointerHitArea() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(100)
        let values = [
            QuotaBalancePoint(at: start, remaining: 30, connect: false),
            QuotaBalancePoint(at: end, remaining: 20, connect: true)
        ]
        let reset = QuotaSampleLookup.splitAtResets(values, resets: [end])
        XCTAssertEqual(reset.map(\.remaining), [30, 20])
        XCTAssertFalse(reset[1].connect)
        XCTAssertNil(QuotaSampleLookup.hit(x: 50, width: 100, from: start, to: end, points: reset))
        XCTAssertEqual(QuotaSampleLookup.splitAtResets(values, resets: [start]), values)
    }

    func testPointerMatchesTimeAndLeavesUnobservedGapsEmpty() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(100)
        let points = [
            QuotaBalancePoint(at: start.addingTimeInterval(15), remaining: 65, connect: false),
            QuotaBalancePoint(at: start.addingTimeInterval(35), remaining: 60, connect: true),
            QuotaBalancePoint(at: start.addingTimeInterval(80), remaining: 95, connect: false)
        ]
        func hit(_ x: CGFloat, width: CGFloat = 200) -> Date? {
            QuotaSampleLookup.hit(x: x, width: width, from: start, to: end, points: points)
        }
        // Pointer time, rather than array position, selects one observed sample.
        XCTAssertEqual(hit(52), points[1].at)
        XCTAssertEqual(hit(50), points[0].at)
        XCTAssertEqual(hit(104, width: 400), points[1].at)
        XCTAssertNil(hit(0))
        XCTAssertNil(hit(100))
        XCTAssertNil(hit(200))
        XCTAssertEqual(hit(155), points[2].at)
        XCTAssertNil(hit(-1))
        XCTAssertNil(hit(0, width: 0))
        XCTAssertNil(QuotaSampleLookup.hit(x: 10, width: 100, from: start, to: start, points: points))
        XCTAssertNil(QuotaSampleLookup.hit(x: 10, width: 100, from: start, to: end, points: []))
    }
}
