import XCTest
@testable import TranquilityCore

final class ContinueTapsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_796_247_889)

    /// The live test of 2 Dec 2026: five taps in seven seconds, and the
    /// first word had not arrived yet.
    func testFiveTapsBeforeTheWordArrivesSendOneWord() {
        let taps = ContinueTaps()
        let sent = [0.0, 4.3, 5.2, 6.0, 7.1].filter {
            taps.begin("b78c1c10", now: t0.addingTimeInterval($0))
        }
        XCTAssertEqual(sent, [0.0])
    }

    /// The row stayed amber for 4 s after the word arrived.
    func testATapJustAfterTheWordArrivedSendsNothing() {
        let taps = ContinueTaps()
        XCTAssertTrue(taps.begin("a", now: t0))
        taps.finished("a", arrived: true, now: t0.addingTimeInterval(7))
        XCTAssertFalse(taps.begin("a", now: t0.addingTimeInterval(9)))
        XCTAssertFalse(taps.begin("a", now: t0.addingTimeInterval(7 + ContinueTaps.hold - 1)))
    }

    /// A row that never changed can be sent the word again.
    func testAfterTheHoldTheWordCanBeSentAgain() {
        let taps = ContinueTaps()
        XCTAssertTrue(taps.begin("a", now: t0))
        taps.finished("a", arrived: true, now: t0)
        XCTAssertTrue(taps.begin("a", now: t0.addingTimeInterval(ContinueTaps.hold)))
    }

    /// A word that did not arrive does not hold the row.
    func testAWordThatDidNotArriveLeavesTheRowFree() {
        let taps = ContinueTaps()
        XCTAssertTrue(taps.begin("a", now: t0))
        taps.finished("a", arrived: false, now: t0.addingTimeInterval(3))
        XCTAssertTrue(taps.begin("a", now: t0.addingTimeInterval(3.1)))
    }

    func testOneAgentDoesNotHoldAnother() {
        let taps = ContinueTaps()
        XCTAssertTrue(taps.begin("a", now: t0))
        XCTAssertTrue(taps.begin("b", now: t0))
    }
}
