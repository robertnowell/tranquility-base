import XCTest
@testable import TranquilityCore

/// The rules that rulings 4 and 7 changed, stated as examples.
///
/// Until 30 Nov 2026 this file opened with a differential test: a copy of the
/// function `SessionVerdict` replaced on 01 Sep, driven against the arbiter
/// across 540 combinations, to prove that the extraction changed nothing. It
/// did its one job. Ruling 7 (a restart changes nothing, and no lamp reads
/// the process) changes the rules on purpose, so an oracle that pins the old
/// ones would now certify the behaviour that was ruled out. The invariants
/// below it are the half that still holds, and they stay.
final class VerdictWithoutAProcessTests: XCTestCase {

    private let stoppedWords = "stopped mid-turn"

    /// A finished turn with nothing in flight is green: the agent stands by
    /// for the next turn (ruling-three-lamps rule 2). It was the dim fourth
    /// lamp, which filed the row away.
    func testAQuietAgentIsGreen() {
        let quiet = SessionVerdict.resolve(process: .says(.idle), file: .says(.idle))
        XCTAssertEqual(quiet.state, .quiet)
        XCTAssertEqual(quiet.lamp, .ready)
    }

    /// No process and a finished turn: the same green as with a process.
    func testNoProcessDoesNotChangeAFinishedTurn() {
        let with = SessionVerdict.resolve(process: .says(.idle), file: .says(.idle))
        let without = SessionVerdict.resolve(process: .says(.absent), file: .says(.idle))
        XCTAssertEqual(without.lamp, with.lamp)
        XCTAssertEqual(without.state, .quiet)
        XCTAssertNil(without.because)
    }

    /// Ruling 4: a turn that stopped before its end is amber and says so.
    func testNoProcessAndAnOpenTurnIsAStoppedTurn() {
        for file in [SessionActivity.working, .stalled(reason: "silent for 3h")] {
            let verdict = SessionVerdict.resolve(process: .says(.absent), file: .says(file))
            XCTAssertEqual(verdict.state, .blocked, "\(file)")
            XCTAssertEqual(verdict.lamp, .fault)
            XCTAssertEqual(verdict.witness, .restart)
            XCTAssertEqual(verdict.because, stoppedWords)
        }
    }

    /// The start behind the scenes changes nothing: the row of a stopped turn
    /// reads the same before the app starts a new process and after it.
    func testAStartDoesNotChangeTheRowOfAStoppedTurn() {
        let before = SessionVerdict.resolve(process: .says(.absent), file: .says(.working))
        for process in [ProcessSays.idle, .alive] {
            let after = SessionVerdict.resolve(process: .says(process), file: .says(.working),
                                               resumed: true)
            XCTAssertEqual(after, before, "\(process)")
        }
    }

    /// And a start changes nothing for a finished turn either. From 19 Aug
    /// until ruling 7 a resumed process made this row amber, "restarted,
    /// waiting on you".
    func testAStartDoesNotChangeTheRowOfAFinishedTurn() {
        let after = SessionVerdict.resolve(process: .says(.idle), file: .says(.idle),
                                           resumed: true)
        XCTAssertEqual(after.lamp, .ready)
        XCTAssertNil(after.because)
    }

    /// A resumed process that is visibly busy is simply working.
    func testABusyProcessIsBlueEvenWhenItWasResumed() {
        let verdict = SessionVerdict.resolve(process: .says(.busy), file: .says(.working),
                                             resumed: true)
        XCTAssertEqual(verdict.state, .working)
    }

    /// An error the file states outright keeps its own words with no process.
    func testAnErrorKeepsItsWordsWithNoProcess() {
        let verdict = SessionVerdict.resolve(
            process: .says(.absent), file: .says(.blocked(reason: "hit your usage limit")))
        XCTAssertEqual(verdict.witness, .file)
        XCTAssertEqual(verdict.detail, "hit your usage limit")
    }

    /// "Could not look" is not "not there" (10 and 16 Sep). A registry that
    /// did not answer leaves the file's blue alone.
    func testAnUnreadableRegistryDoesNotStopATurn() {
        let verdict = SessionVerdict.resolve(process: .silent, file: .says(.working))
        XCTAssertEqual(verdict.state, .working)
    }

    /// A reply in flight does not paint over a stopped turn. It speaks only
    /// for a row with nothing of its own to say, like every other row.
    func testAReplyInFlightDoesNotHideAStoppedTurn() {
        let verdict = SessionVerdict.resolve(process: .says(.absent), file: .says(.working),
                                             isInFlight: true)
        XCTAssertEqual(verdict.state, .blocked)
    }

    /// Only a registry that answered can say a session is not there, and only
    /// for a harness that registers with it.
    func testAbsentNeedsARegistryThatAnswered() {
        let claude = ClaudeCodeAdapter().id
        XCTAssertEqual(SessionVerdict.testimony(of: nil, harness: claude, known: true),
                       .says(.absent))
        XCTAssertEqual(SessionVerdict.testimony(of: nil, harness: claude, known: false),
                       .silent)
        XCTAssertEqual(SessionVerdict.testimony(of: nil, harness: CodexAdapter().id, known: true),
                       .outOfScope)
        XCTAssertEqual(SessionVerdict.testimony(of: nil, known: true), .silent)
    }
}

/// What the rules must be true of, regardless of what they currently are.
///
/// These need no oracle, which is why they are the half that can catch a NEW
/// bug rather than only a regression. Each one is a property the 30 Aug to
/// 01 Sep bugs violated.
final class VerdictInvariantTests: XCTestCase {

    private let everyProcessTestimony: [Testimony<ProcessSays>] = [
        .outOfScope, .silent,
        .says(.alive), .says(.busy), .says(.idle), .says(.absent),
        .says(.waiting(short: "asking you", full: "It is asking you something.")),
    ]

    private let everyFileTestimony: [Testimony<SessionActivity>] = [
        .outOfScope, .silent,
        .says(.working), .says(.idle),
        .says(.stalled(reason: "silent for 3h")),
        .says(.blocked(reason: "stream disconnected")),
    ]

    /// TOTALITY. Every combination resolves to a defined verdict. Nothing falls
    /// through, crashes, or reaches a default. This is the invariant that a
    /// fifth witness or a sixth activity case would break loudly instead of
    /// quietly.
    func testEveryCombinationResolves() {
        var seen = Set<SessionState>()
        var count = 0
        for process in everyProcessTestimony {
            for file in everyFileTestimony {
                for resumed in [false, true] {
                    for isInFlight in [false, true] {
                        let verdict = SessionVerdict.resolve(
                            process: process, file: file, resumed: resumed,
                            isInFlight: isInFlight)
                        seen.insert(verdict.state)
                        count += 1
                    }
                }
            }
        }
        XCTAssertEqual(count, 7 * 6 * 2 * 2)
        XCTAssertEqual(seen, [.working, .blocked, .quiet],
                       "every state must be reachable, or a rule is dead")
    }

    /// THE BUG, AS A PROPERTY. A witness that did not speak must never change a
    /// verdict. `outOfScope` and `silent` must be indistinguishable in effect
    /// from each other, and neither may act like an observation.
    ///
    /// Every one of the five bugs violated this: a silent process spelled
    /// "idle" turned a working session grey; a missing Stop spelled "busy" held
    /// a dead one blue.
    func testASilentWitnessNeverChangesTheVerdict() {
        for file in everyFileTestimony {
            for resumed in [false, true] {
                for isInFlight in [false, true] {
                    let outOfScope = SessionVerdict.resolve(
                        process: .outOfScope, file: file, resumed: resumed,
                        isInFlight: isInFlight)
                    let silent = SessionVerdict.resolve(
                        process: .silent, file: file, resumed: resumed,
                        isInFlight: isInFlight)
                    XCTAssertEqual(outOfScope, silent,
                                   "a blind witness and a quiet one must weigh the same")
                }
            }
        }
    }

    /// A process that is merely ALIVE says nothing about working versus quiet,
    /// so it must weigh exactly as much as saying nothing at all. This is the
    /// `?? "idle"` bug expressed as a law.
    func testAliveWeighsTheSameAsSilence() {
        for file in everyFileTestimony {
            for resumed in [false, true] {
                let alive = SessionVerdict.resolve(process: .says(.alive), file: file,
                                                   resumed: resumed)
                let silent = SessionVerdict.resolve(process: .silent, file: file,
                                                    resumed: resumed)
                XCTAssertEqual(alive.state, silent.state,
                               "being alive is not a claim about being idle")
            }
        }
    }

    /// And the converse, so the invariant above cannot be satisfied by making
    /// the process witness powerless: a REAL idle claim still outranks a file
    /// that looks busy. That is the 18 Aug ruling and it stays.
    func testARealIdleClaimStillOutranksTheFile() {
        let quiet = SessionVerdict.resolve(process: .says(.idle), file: .says(.working))
        XCTAssertEqual(quiet.state, .quiet)
        XCTAssertEqual(quiet.witness, .process)

        let working = SessionVerdict.resolve(process: .says(.alive), file: .says(.working))
        XCTAssertEqual(working.state, .working, "and 'alive' must not do the same")
    }

    /// An error in the file is a fact, and no process status may contradict it.
    /// A session sitting on a usage limit is idle by every measure the API has.
    func testAFileErrorSurvivesEveryProcessStatus() {
        for process in everyProcessTestimony {
            let verdict = SessionVerdict.resolve(
                process: process, file: .says(.blocked(reason: "hit your usage limit")))
            // The one thing that legitimately outranks it is the process saying
            // it is holding for a human, which is also a needs-you state.
            XCTAssertEqual(verdict.state, .blocked,
                           "an error must never resolve to working or quiet")
        }
    }

    /// Facts about US never overwrite facts about the agent. A reply in flight
    /// speaks only for a row that had nothing of its own to say.
    func testUserFactsNeverOverwriteAgentFacts() {
        for process in everyProcessTestimony {
            for file in everyFileTestimony {
                let plain = SessionVerdict.resolve(process: process, file: file)
                let switched = SessionVerdict.resolve(process: process, file: file,
                                                      isInFlight: true)
                guard plain.state != .quiet else { continue }
                XCTAssertEqual(plain, switched,
                               "a row with something to say must ignore a reply in flight")
            }
        }
    }

    /// The verdict always names who decided, so a wrong lamp is a log line
    /// rather than a screenshot.
    func testEveryVerdictNamesItsWitness() {
        for process in everyProcessTestimony {
            for file in everyFileTestimony {
                let verdict = SessionVerdict.resolve(process: process, file: file)
                if verdict.witness == .none {
                    XCTAssertEqual(verdict.state, .quiet,
                                   "only a session nobody could see may name no witness")
                }
            }
        }
    }
}

/// The capability model, consulted rather than merely recorded.
final class TestimonyScopeTests: XCTestCase {

    /// A harness with no liveness registry is BLIND to a missing session, not
    /// silent about it. Before this, nothing in the state path read
    /// `registersWithLiveness` at all: it documented the difference between the
    /// harnesses without enforcing it anywhere.
    func testAHarnessWithNoRegistryIsOutOfScope() {
        XCTAssertEqual(SessionVerdict.testimony(of: nil, harness: CodexAdapter().id),
                       .outOfScope)
    }

    /// A harness that does register and did not find the session has genuinely
    /// looked.
    func testAHarnessWithARegistryIsMerelySilent() {
        XCTAssertEqual(SessionVerdict.testimony(of: nil, harness: ClaudeCodeAdapter().id),
                       .silent)
    }

    /// Without a harness we do not guess which of the two it is. Both weigh the
    /// same, so this costs nothing.
    func testAnUnknownHarnessIsSilentRatherThanGuessed() {
        XCTAssertEqual(SessionVerdict.testimony(of: nil), .silent)
    }

    /// A present process with no status is ALIVE, which is the case the old
    /// code spelled "idle".
    func testAProcessWithNoStatusIsAliveNotIdle() {
        let live = LiveSession(harness: CodexAdapter().id, pid: 1, sessionId: "s",
                               cwd: "/tmp", status: nil, name: nil, waitingFor: nil)
        XCTAssertEqual(SessionVerdict.testimony(of: live), .says(.alive))
    }
}
