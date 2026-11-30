import XCTest
@testable import TranquilityCore

/// The process said the turn was over, kept for when the process is gone
/// (rulings 4 and 7). The rule is two clocks, and the store is a small file.
final class TurnWitnessTests: XCTestCase {

    private var url: URL!

    override func setUp() {
        super.setUp()
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("turn-over-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    private let word = Date(timeIntervalSince1970: 1_000)

    func testATurnIsOverWhenIdleWasSeenAfterTheLastWord() {
        XCTAssertTrue(TurnWitness.turnWasOver(seenIdleAt: word.addingTimeInterval(5),
                                              lastWord: word))
    }

    func testIdleSeenBeforeTheLastWordSaysNothing() {
        XCTAssertFalse(TurnWitness.turnWasOver(seenIdleAt: word.addingTimeInterval(-5),
                                               lastWord: word))
        XCTAssertFalse(TurnWitness.turnWasOver(seenIdleAt: word, lastWord: word))
    }

    func testNothingSeenOrNoLastWordSaysNothing() {
        XCTAssertFalse(TurnWitness.turnWasOver(seenIdleAt: nil, lastWord: word))
        XCTAssertFalse(TurnWitness.turnWasOver(seenIdleAt: word, lastWord: nil))
    }

    func testAMomentIsWrittenAndReadBack() {
        XCTAssertEqual(TurnWitness.load(from: url), [:])
        TurnWitness.record(["a", "b"], at: word, to: url)
        TurnWitness.record(["b"], at: word.addingTimeInterval(60), to: url)
        XCTAssertEqual(TurnWitness.load(from: url),
                       ["a": word, "b": word.addingTimeInterval(60)])
    }

    func testRecordingNothingWritesNothing() {
        TurnWitness.record([], at: word, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testTheOldestMomentsLeavePastTheLimit() {
        for index in 0..<(TurnWitness.limit + 3) {
            TurnWitness.record(["s\(index)"], at: word.addingTimeInterval(Double(index)), to: url)
        }
        let kept = TurnWitness.load(from: url)
        XCTAssertEqual(kept.count, TurnWitness.limit)
        XCTAssertNil(kept["s0"])
        XCTAssertNotNil(kept["s\(TurnWitness.limit + 2)"])
    }

    /// The arbiter reads it only when no process can speak for itself.
    func testTheArbiterKeepsATurnSeenOverQuiet() {
        let over = SessionVerdict.resolve(process: .says(.absent), file: .says(.working),
                                          turnWasOver: true)
        XCTAssertEqual(over.state, .quiet)
        XCTAssertEqual(over.lamp, .ready)
        let live = SessionVerdict.resolve(process: .says(.busy), file: .says(.working),
                                          turnWasOver: true)
        XCTAssertEqual(live.state, .working, "a busy process outranks an old moment")
    }
}
