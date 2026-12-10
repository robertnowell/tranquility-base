import XCTest
@testable import TranquilityCore

/// Issue 833: one wait that lasted a night queued 8,519 beats, and their
/// release froze the app for 97 seconds.
final class IntakeBeatTests: XCTestCase {

    /// Holds work open until the test lets it go.
    private actor Hold {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var open = false
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    // MARK: - The gate

    func testASecondTickDoesNothingWhileABeatRuns() {
        let gate = BeatGate()
        XCTAssertTrue(gate.begin())
        XCTAssertFalse(gate.begin())
        XCTAssertFalse(gate.begin())
        XCTAssertEqual(gate.ticksTurnedAway, 2)
    }

    func testManyTicksDuringABeatAskForOneMoreBeatNotMany() {
        let gate = BeatGate()
        XCTAssertTrue(gate.begin())
        for _ in 0..<8_519 { XCTAssertFalse(gate.begin()) }
        XCTAssertTrue(gate.end(), "a tick arrived, so one more beat runs")
        XCTAssertTrue(gate.begin())
        XCTAssertFalse(gate.end(), "nothing arrived during the second beat")
    }

    func testABeatWithNoTickBehindItEndsQuietly() {
        let gate = BeatGate()
        XCTAssertTrue(gate.begin())
        XCTAssertFalse(gate.end())
        XCTAssertTrue(gate.begin(), "the gate opens again after the beat ends")
    }

    func testAStallIsNamedOnceWithItsStage() {
        let gate = BeatGate()
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(gate.begin(now: start))
        gate.enter("agents probe")
        XCTAssertNil(gate.stalled(longerThan: 120, now: start.addingTimeInterval(119)))
        let stall = gate.stalled(longerThan: 120, now: start.addingTimeInterval(300))
        XCTAssertEqual(stall?.stage, "agents probe")
        XCTAssertEqual(stall?.seconds, 300)
        XCTAssertNil(gate.stalled(longerThan: 120, now: start.addingTimeInterval(900)),
                     "one report for each stalled beat")
        _ = gate.end()
        XCTAssertNil(gate.stalled(longerThan: 120, now: start.addingTimeInterval(900)),
                     "no beat runs, so nothing is stalled")
    }

    // MARK: - The bounded wait

    func testWorkThatEndsInTimeIsFinished() async {
        let work = BoundedWork()
        let outcome = await work.run(atMost: .seconds(5)) {}
        XCTAssertEqual(outcome, .finished)
    }

    func testTheCallerGoesOnWhenTheWorkOutlivesTheLimit() async {
        let work = BoundedWork()
        let hold = Hold()
        let began = Date()
        let outcome = await work.run(atMost: .milliseconds(100)) { await hold.wait() }
        guard case .stillRunning(_, news: true) = outcome else {
            return XCTFail("the caller that waited the limit hears the news, got \(outcome)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 3)
        await hold.release()
    }

    func testLaterCallersStartNothingAndWaitForNothing() async {
        let work = BoundedWork()
        let hold = Hold()
        let started = Counter()
        _ = await work.run(atMost: .milliseconds(50)) { started.add(); await hold.wait() }

        let began = Date()
        for _ in 0..<500 {
            let outcome = await work.run(atMost: .seconds(30)) { started.add(); await hold.wait() }
            guard case .stillRunning(_, news: false) = outcome else {
                return XCTFail("a later caller is told it is old news, got \(outcome)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 5, "500 callers waited for nothing")
        XCTAssertEqual(started.count, 1, "one copy of the work, not 501")
        let starts = await work.timesStarted
        XCTAssertEqual(starts, 1)
        await hold.release()
    }

    func testWorkStartsAgainAfterTheStalledOneEnds() async throws {
        let work = BoundedWork()
        let hold = Hold()
        _ = await work.run(atMost: .milliseconds(50)) { await hold.wait() }
        await hold.release()
        // The stalled work gives its place back on its own task.
        var outcome = BoundedWork.Outcome.stillRunning(seconds: 0, news: false)
        for _ in 0..<100 where outcome != .finished {
            try await Task.sleep(for: .milliseconds(20))
            outcome = await work.run(atMost: .seconds(5)) {}
        }
        XCTAssertEqual(outcome, .finished)
    }

    // MARK: - The night of 10 Dec, in small

    /// The old beat: every tick is a task, and every task waits on the same
    /// held work before it runs its pass. This is the fault, kept as a test so
    /// the number it produces is on record beside the new one.
    func testTheOldBeatRunsOnePassForEveryTickAfterTheRelease() async {
        let hold = Hold()
        let passes = Counter()
        let ticks = 400
        let beats = (0..<ticks).map { _ in
            Task { await hold.wait(); passes.add() }
        }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(passes.count, 0, "nothing paints while the work is held")
        await hold.release()
        for beat in beats { await beat.value }
        XCTAssertEqual(passes.count, ticks, "every queued tick runs a pass at once")
    }

    /// The same night through the gate and the bounded wait.
    func testTheNewBeatPaintsWhileHeldAndRunsOnePassAfterTheRelease() async throws {
        let gate = BeatGate()
        let work = BoundedWork()
        let hold = Hold()
        let passes = Counter()
        let prepared = Counter()

        @Sendable func beat() async {
            guard gate.begin() else { return }
            var again = false
            repeat {
                _ = await work.run(atMost: .milliseconds(100)) { prepared.add(); await hold.wait() }
                passes.add()
                again = gate.end()
                if again { _ = gate.begin() }
            } while again
        }

        let ticks = 400
        var beats: [Task<Void, Never>] = []
        for _ in 0..<ticks {
            beats.append(Task { await beat() })
            try await Task.sleep(for: .milliseconds(2))
        }
        for task in beats { await task.value }
        let whileHeld = passes.count
        XCTAssertGreaterThanOrEqual(whileHeld, 1, "the grid still paints while the work is held")
        XCTAssertEqual(prepared.count, 1, "the held work was started once")

        await hold.release()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(passes.count, whileHeld, "the release starts no pass by itself")
        XCTAssertLessThanOrEqual(whileHeld, ticks, "at most one pass for each tick, as they arrive")
    }
}
