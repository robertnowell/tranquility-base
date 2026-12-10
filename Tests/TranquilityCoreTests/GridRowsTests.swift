import XCTest
@testable import TranquilityCore

/// The four bands, which had no tests at all while they lived in the app layer
/// (#381). Every case below is a rule somebody paid for once: two app crashes,
/// a blue lamp that held for a day, a row that reshuffled between refreshes,
/// two sessions that both showed as "Projects", and one conversation appearing
/// twice.
final class GridRowsTests: XCTestCase {

    // MARK: - Fixtures

    private let A = "8f14e45f-ceea-467a-9eef-2b9c1b2dc9f0"
    private let B = "c4ca4238-a0b9-4382-8dcc-509a6f75849b"
    private let C = "45c48cce-2e2d-4fa8-8aec-0eb4779d1ba9"
    private let D = "d3d94468-02a4-4359-9d7c-3b9b6c3a5c1e"

    private func waiting(_ id: String, latestId: Int64 = 5, heardThrough: Int64? = nil,
                         path: String? = "/t.jsonl", callsign: String? = nil) -> WaitingSession {
        var w = WaitingSession(sessionId: id, latestId: latestId, createdAtMs: 0,
                               cwd: "/Users/x/Projects/thing", transcriptPath: path,
                               hookEvent: .stop)
        w.heardThrough = heardThrough
        w.callsign = callsign
        return w
    }

    private func live(_ id: String, pid: Int = 100, status: String? = nil,
                      harness: String = ClaudeCodeAdapter().id,
                      cwd: String? = "/Users/x/Projects/thing") -> LiveSession {
        var s = LiveSession(pid: pid, sessionId: id)
        s.cwd = cwd
        s.status = status
        s.harness = harness
        return s
    }

    private func found(_ id: String, liveness: SessionDiscovery.Liveness = .gone,
                       harness: String = ClaudeCodeAdapter().id,
                       title: String? = "a closed one",
                       activity: SessionActivity? = nil) -> SessionDiscovery.Session {
        SessionDiscovery.Session(
            sessionId: id, cwd: "/Users/x/Projects/thing", transcriptPath: "/t.jsonl",
            title: title, lastActivityAt: Date(timeIntervalSince1970: 1_757_000_000),
            answered: true, activity: activity, liveness: liveness, revivable: true,
            harness: harness)
    }

    private func inputs(
        waiting: [WaitingSession] = [], known: [WaitingSession] = [],
        discovered: [SessionDiscovery.Session] = [],
        live: [String: LiveSession] = [:],
        switchedOff: Set<String> = [], switchedOn: Set<String> = [],
        evidence: @escaping (String, SessionActivity.TurnBoundary?)
            -> SessionActivity.Evidence? = { _, _ in nil },
        isHeadless: @escaping (String?) -> Bool = { _ in false },
        family: @escaping (String) -> [String] = { [$0] },
        supersedes: @escaping (String, Int64) -> Bool = { _, _ in false },
        isInFlight: @escaping (String) -> Bool = { _ in false },
        callsigns: [String: String] = [:],
        recordedTurns: Set<String> = [],
        remote: GridAssembler.RowInputs.RemoteAgents = .init(),
        livenessKnown: Bool = true,
        lampSince: Date? = nil
    ) -> GridAssembler.RowInputs {
        GridAssembler.RowInputs(
            waiting: waiting, known: known, discovered: discovered, liveById: live,
            boundaries: [:], switchedOff: switchedOff, switchedOn: switchedOn,
            evidence: evidence, isHeadless: isHeadless, family: family,
            supersedesWaiting: supersedes, isInFlight: isInFlight,
            closedCallsigns: callsigns, recordedTurns: recordedTurns,
            remote: remote, livenessKnown: livenessKnown, lampSince: lampSince)
    }

    // MARK: - An empty machine is empty, not unknown

    /// The reboot case: every process is gone and the witness answered []
    /// honestly. The owed turn keeps its green lamp (ruling 7, 30 Nov 2026).
    ///
    /// This asserted the opposite from 16 Sep: the row went grey and offered
    /// a revive, because a green row with no process could not take a reply.
    /// It can now. The reply starts the process through the one start
    /// function, so the lamp tells the truth without the process.
    func testAnAnsweredEmptyProbeKeepsTheLampOfAnOwedTurn() {
        let w = WaitingSession(sessionId: "dead-1", latestId: 1, createdAtMs: 0, hookEvent: .stop)
        let rows = GridAssembler.rows(inputs(waiting: [w], live: [:], livenessKnown: true)).rows
        let row = rows.first { $0.id == "dead-1" }
        XCTAssertEqual(row?.lamp, .ready)
        XCTAssertEqual(row?.switchedOff, false)
        XCTAssertNil(row?.fault, "an owed turn with no process is not a fault")
        XCTAssertEqual(row.map { SessionRow.lampAction(for: $0) }, .turnOff)
    }

    /// The other answer: the registry could not be read at all. Nobody is
    /// retired and nobody is greyed on the strength of a witness that did not
    /// speak; the row keeps the lamp its turn earns.
    func testAnUnansweredProbeHoldsTheRow() {
        let w = WaitingSession(sessionId: "held-1", latestId: 1, createdAtMs: 0, hookEvent: .stop)
        let rows = GridAssembler.rows(inputs(waiting: [w], live: [:], livenessKnown: false)).rows
        let row = rows.first { $0.id == "held-1" }
        XCTAssertEqual(row?.lamp, .ready)
        XCTAssertEqual(row?.switchedOff, false)
    }

    // MARK: - The liveness probe, and the crash it caused twice

    /// `claude --resume <id>` leaves the original process running and adds a
    /// second live entry carrying the SAME sessionId. Built with
    /// `uniqueKeysWithValues` that TRAPS, and it killed the app twice: 06 Aug
    /// 14:35 and 07 Aug 17:39, the second crash eighteen seconds after a resume
    /// started. EXC_BREAKPOINT in a refresh timer, so it fires as soon as the
    /// duplicate appears and there is no recovery path.
    func testADuplicateSessionIdDoesNotTrapAndFirstSeenWins() {
        var notes: [String] = []
        let out = GridAssembler.smoothedLive(
            found: [live(A, pid: 100), live(A, pid: 200)], remembered: [:],
            now: Date(), grace: 30, log: { notes.append($0) })
        XCTAssertEqual(out.live.count, 1)
        XCTAssertEqual(out.live[A]?.pid, 100, "first seen wins, matching every other path")
        XCTAssertTrue(notes.contains { $0.contains("duplicate sessionId") },
                      "the collision is logged rather than silently settled")
    }

    /// A session seen live within the grace window but absent from THIS read
    /// keeps its last-known entry rather than dropping straight to closed.
    func testATransientProbeMissIsSmoothedWithinTheGraceWindow() {
        let now = Date()
        let remembered = [A: (session: live(A), at: now.addingTimeInterval(-5))]
        let out = GridAssembler.smoothedLive(found: [], remembered: remembered,
                                             now: now, grace: 30)
        XCTAssertNotNil(out.live[A], "a blink must not close a session")
    }

    /// And a session actually gone reads gone the moment the window lapses,
    /// which is the half that makes the smoothing honest rather than sticky.
    func testASessionGoneLongerThanTheGraceWindowIsDropped() {
        let now = Date()
        let remembered = [A: (session: live(A), at: now.addingTimeInterval(-60))]
        let out = GridAssembler.smoothedLive(found: [], remembered: remembered,
                                             now: now, grace: 30)
        XCTAssertNil(out.live[A])
        XCTAssertNil(out.remembered[A], "and it is pruned, not kept for ever")
    }

    // MARK: - Band 1: sessions with an unanswered turn

    func testAWaitingSessionIsGreenAndUnreadUntilItIsHeard() {
        let rows = GridAssembler.rows(inputs(waiting: [waiting(A)], live: [A: live(A)])).rows
        XCTAssertEqual(rows.first?.lamp, .ready)
        XCTAssertEqual(rows.first?.read, .unread)

        let heard = GridAssembler.rows(
            inputs(waiting: [waiting(A, latestId: 5, heardThrough: 5)], live: [A: live(A)])).rows
        XCTAssertEqual(heard.first?.read, .opened, "heard, but still owed an answer")
        XCTAssertEqual(heard.first?.lamp, .ready)
    }

    /// Green says "you have not answered this". While a reply to this very turn
    /// is in flight that is the most misleading thing the grid can say: the
    /// cursor does not advance until the send confirms, so the row goes on
    /// asking for the user seconds after they spoke to it.
    func testAReplyInFlightTurnsAWaitingRowBlueRatherThanGreen() {
        let rows = GridAssembler.rows(
            inputs(waiting: [waiting(A)], live: [A: live(A)],
                   supersedes: { id, _ in id == self.A })).rows
        XCTAssertEqual(rows.first?.lamp, .working)
    }

    /// The process outranks the stored turn (19 Aug). A session locked at a
    /// dialog has not read your last reply and is not about to, so green would
    /// offer to read out something it said before it was killed while the only
    /// move that helps is in the terminal.
    func testABlockedProcessOutranksTheWaitingTurnAndSpendsTheColumnOnItsReason() {
        let rows = GridAssembler.rows(inputs(
            waiting: [waiting(A)],
            live: [A: live(A, status: "waiting")])).rows
        XCTAssertEqual(rows.first?.lamp, .fault)
        XCTAssertNotEqual(rows.first?.aux, SessionRow.shortId(A),
                          "an amber row spends its column on why, like every other one")
    }

    /// One wait is one failure record, whichever band draws the row (issue
    /// 828). An agent at a prompt moves from the waiting band to band 2 when
    /// its turn is heard. The fault must be equal in both, or `FaultWatch`
    /// reads the move as a new fault and files the wait again.
    func testABlockedRowCarriesOneFaultInTheWaitingBandAndInBandTwo() {
        let process = [A: live(A, status: "waiting")]
        let owed = GridAssembler.rows(inputs(waiting: [waiting(A)], live: process)).rows
        let heard = GridAssembler.rows(inputs(known: [waiting(A)], live: process)).rows
        XCTAssertEqual(owed.first?.fault?.kind, .agentWaiting,
                       "the waiting band names the wait, as every other band does")
        XCTAssertEqual(owed.first?.fault, heard.first?.fault,
                       "the same wait has the same words in both bands")

        var watch = FaultWatch()
        _ = watch.observe([])
        XCTAssertEqual(watch.observe(owed).count, 1, "the wait is filed when it begins")
        XCTAssertEqual(watch.observe(heard).count, 0, "a heard turn does not file it again")
        XCTAssertEqual(watch.observe(owed).count, 0, "and a new turn does not either")
    }

    // MARK: - Band 2 and 3: live sessions

    /// Ruled 12 Aug: headless is headless whether it is running or not.
    /// Liveness used to hide these by accident, but a LONG cron job is live and
    /// got a row, then vanished on exit instead of joining the closed band.
    func testAHeadlessSessionGetsNoRowInEitherLiveBand() {
        let stored = GridAssembler.rows(inputs(
            known: [waiting(A)], live: [A: live(A)], isHeadless: { _ in true })).rows
        XCTAssertTrue(stored.isEmpty)

        let fresh = GridAssembler.rows(inputs(
            live: [A: live(A)], isHeadless: { _ in true })).rows
        XCTAssertTrue(fresh.isEmpty)
    }

    /// Walked via `known`, which is already latestId DESC, so the band is
    /// recency-ordered like the waiting band above it. Reading
    /// `Dictionary.values` instead reshuffled rows between refreshes.
    func testTheLiveBandKeepsTheStoresRecencyOrderRatherThanHashOrder() {
        let live = [A: live(A), B: live(B), C: live(C)]
        let known = [waiting(C, latestId: 30), waiting(B, latestId: 20),
                     waiting(A, latestId: 10)]
        let rows = GridAssembler.rows(inputs(known: known, live: live)).rows
        XCTAssertEqual(rows.map(\.id), [C, B, A])
    }

    // MARK: - A row is dated by its conversation, never by its file (15 Sep)

    /// The screenshot that ruled it: "Calendar approved state UX", last turn
    /// 22:01 the night before, second on the panel at 14:09 because Remote
    /// Control had appended a `bridge-session` line to its transcript five
    /// minutes earlier. The file's clock and the conversation's clock
    /// disagree here by sixteen hours, in the direction that lies, and the
    /// row must take the conversation's.
    func testARowIsDatedByItsLastTurnNotByTheFileMovingUnderneathIt() {
        let now = Date()
        let evidence: (String, SessionActivity.TurnBoundary?) -> SessionActivity.Evidence? = { path, _ in
            switch path {
            case "/stale.jsonl":
                // Turn last night; file touched just now by bookkeeping.
                return .init(activity: .idle, observedAt: now.addingTimeInterval(-16 * 3600),
                             modifiedAt: now.addingTimeInterval(-5 * 60))
            case "/fresh.jsonl":
                // Turn an hour ago; file untouched since.
                return .init(activity: .idle, observedAt: now.addingTimeInterval(-3600),
                             modifiedAt: now.addingTimeInterval(-3600))
            default: return nil
            }
        }
        let rows = GridAssembler.rows(inputs(
            waiting: [waiting(A, latestId: 20, path: "/stale.jsonl"),
                      waiting(B, latestId: 10, path: "/fresh.jsonl")],
            live: [A: live(A), B: live(B)], evidence: evidence)).rows
        XCTAssertEqual(rows.map(\.id), [B, A],
                       "the file moved under A; A's conversation did not, so A is older")
        XCTAssertEqual(rows.first { $0.id == A }?.lastActivity,
                       now.addingTimeInterval(-16 * 3600))
    }

    /// A live session with no stored events has no recorded transcript path, so
    /// that band derives one, and it must still get a row rather than being
    /// skipped for having nothing to rank it by.
    func testALiveSessionWithNoStoredEventsStillGetsARow() {
        let rows = GridAssembler.rows(inputs(live: [A: live(A)])).rows
        XCTAssertEqual(rows.map(\.id), [A])
    }

    // MARK: - Answered is not unspoken (21 Sep 2026)

    /// The row Robert tapped: a session he had replied to. The delivered reply
    /// took it out of the waiting list, so it is drawn by the quiet band with
    /// `read == .none`, working on the reply (blue), and its turn is still in
    /// the store. The tap must open the card; the door is for a session that
    /// has never finished a turn, which the quiet band also draws, with the
    /// same read state. So the read state cannot be the routing fact, and the
    /// row carries the store's answer instead, in every band.
    func testAnAnsweredBlueRowInTheQuietBandOpensItsCard() {
        let answered = A, unspoken = B
        let rows = GridAssembler.rows(
            inputs(known: [waiting(answered)],
                   live: [answered: live(answered, status: "busy"),
                          unspoken: live(unspoken, status: "busy")],
                   isInFlight: { _ in true },
                   recordedTurns: [answered])).rows
        let a = rows.first { $0.id == answered }, u = rows.first { $0.id == unspoken }
        XCTAssertEqual(a?.lamp, .working)
        XCTAssertEqual(a?.read, ReadState.none, "answered: no longer waiting on you")
        XCTAssertEqual(a?.hasRecordedTurn, true)
        XCTAssertEqual(a.map { SessionRow.action(for: $0) }, .announce, "the card, with its Go to Agent")
        XCTAssertEqual(u?.lamp, .working)
        XCTAssertEqual(u?.read, ReadState.none, "same read state, different fact")
        XCTAssertEqual(u?.hasRecordedTurn, false)
        XCTAssertEqual(u.map { SessionRow.action(for: $0) }, .goToAgent, "nothing to read yet: the door")
    }

    /// Every band states the fact from the one set, so the answer does not
    /// depend on which band happened to draw the row.
    func testEveryBandCarriesTheRecordedTurnFact() {
        let rows = GridAssembler.rows(
            inputs(waiting: [waiting(A)], known: [waiting(B)],
                   discovered: [found(C)],
                   live: [A: live(A), B: live(B), D: live(D)],
                   recordedTurns: [A, B, C, D])).rows
        for id in [A, B, C, D] {
            XCTAssertEqual(rows.first { $0.id == id }?.hasRecordedTurn, true, id)
        }
    }

    /// One row per session, whichever band saw it first.
    func testASessionPlacedByAnEarlierBandIsNotPlacedAgain() {
        let rows = GridAssembler.rows(inputs(
            waiting: [waiting(A)], known: [waiting(A)],
            discovered: [found(A)], live: [A: live(A)])).rows
        XCTAssertEqual(rows.filter { $0.id == A }.count, 1)
    }

    // MARK: - Band 4: the transcripts no other band drew

    /// A machine with no process at all still draws its agents, with their
    /// lamps: the transcript outlives the process, and so does the row.
    func testATranscriptWithNoProcessKeepsItsLamp() {
        let rows = GridAssembler.rows(inputs(discovered: [found(A)])).rows
        XCTAssertEqual(rows.map(\.id), [A])
        XCTAssertEqual(rows.first?.lamp, .ready, "a finished turn is green")
        XCTAssertFalse(rows.first?.switchedOff == true)
    }

    /// Ruling 4: a transcript that ends in the middle of a turn, with no
    /// process, is a stopped turn. Amber, in its own words, and reported.
    func testATranscriptThatEndsMidTurnIsAStoppedTurn() {
        let rows = GridAssembler.rows(inputs(discovered: [found(A, activity: .working)])).rows
        XCTAssertEqual(rows.first?.lamp, .fault)
        XCTAssertEqual(rows.first?.aux, "stopped mid-turn")
        XCTAssertEqual(rows.first?.fault?.kind, .agentRestarted)
    }

    /// Codex has no liveness registry, so nobody can say its process is not
    /// there, and the file's own word stands.
    func testACodexTranscriptMidTurnIsNotCalledStopped() {
        let rows = GridAssembler.rows(inputs(
            discovered: [found(A, harness: CodexAdapter().id, activity: .working)])).rows
        XCTAssertEqual(rows.first?.lamp, .working)
    }

    /// Disk enumerates only the dead. A live session reaching this band would
    /// be the same row by a second route, and two routes to one answer is how
    /// they start disagreeing.
    func testALiveTranscriptOnDiskIsNotAddedBySpiritualDuplication() {
        let rows = GridAssembler.rows(inputs(discovered: [found(A, liveness: .live)])).rows
        XCTAssertTrue(rows.isEmpty)
    }

    /// One conversation, one row (ruled 10 Sep). A session Claude Code
    /// continued under a new id (the left arrow does this) is the same agent.
    func testAContinuedConversationDoesNotGetASecondRow() {
        let rows = GridAssembler.rows(inputs(
            waiting: [waiting(A)],
            discovered: [found(B)],
            family: { _ in [self.A, self.B] })).rows
        XCTAssertEqual(rows.map(\.id), [A], "B is A's other half, not a second agent")
    }

    /// A minted callsign outlives the process that earned it, so a dead row
    /// keeps the name you have been calling it.
    func testAClosedRowKeepsItsMintedCallsignWhenTheTranscriptHasNoTitle() {
        let rows = GridAssembler.rows(inputs(
            discovered: [found(A, title: nil)], callsigns: [A: "promotions copy"])).rows
        XCTAssertEqual(rows.first?.name, "promotions copy")
    }

    /// The harness names itself in the hover when it is not the default one.
    /// Codex used to get a whole second band for this line.
    func testAClosedCodexRowSaysSoInTheHoverRatherThanInItsOwnBand() {
        let rows = GridAssembler.rows(inputs(
            discovered: [found(A, harness: CodexAdapter().id)])).rows
        XCTAssertEqual(rows.first?.detail, "Codex session")
    }

    // MARK: - The switch, applied last and to every band at once

    func testASwitchedOffRowGoesQuietRatherThanDisappearing() {
        let rows = GridAssembler.rows(inputs(
            known: [waiting(A)], live: [A: live(A)], switchedOff: [A])).rows
        XCTAssertEqual(rows.first?.lamp, .running)
        XCTAssertTrue(rows.first?.switchedOff == true)
    }

    /// The switch is CLEARED, not merely overridden, when a turn arrives, or
    /// the row would quietly drop off the grid again as soon as the user read
    /// it. Returned rather than written, so this function has no side effects.
    func testATurnArrivingClearsTheFiledLampRatherThanOverridingIt() {
        let verdict = GridAssembler.rows(inputs(waiting: [waiting(A)], live: [A: live(A)],
                                                switchedOff: [A]))
        XCTAssertEqual(verdict.clearSwitches, [A])
        XCTAssertFalse(verdict.rows.first?.switchedOff == true,
                       "a waiting session is not filed")
    }

    /// A row with no process is filed like any other. It was exempt until 30
    /// Nov 2026, when no process meant no lamp to switch.
    func testARowWithNoProcessIsFiledLikeAnyOther() {
        let rows = GridAssembler.rows(inputs(
            discovered: [found(A)], switchedOff: [A])).rows
        XCTAssertTrue(rows.first?.switchedOff == true)
    }

    /// A quiet agent is green now, and green must not un-file it. Only a turn
    /// that asks for the user does (`LampSwitch.isOff`).
    func testAQuietGreenRowStaysFiled() {
        let verdict = GridAssembler.rows(inputs(
            known: [waiting(A)], live: [A: live(A, status: "idle")], switchedOff: [A]))
        XCTAssertTrue(verdict.rows.first?.switchedOff == true)
        XCTAssertEqual(verdict.clearSwitches, [])
    }

    // MARK: - The first day: which lamps are on with no age rule (ruling 7)

    private let spoke = Date(timeIntervalSince1970: 1_757_000_000)

    /// An agent in neither switch file is off when it last spoke before the
    /// first day. Without this every transcript on disk would turn green on
    /// the day age stopped turning lamps off.
    func testAnAgentThatLastSpokeBeforeTheFirstDayStartsOff() {
        let rows = GridAssembler.rows(inputs(
            discovered: [found(A)], lampSince: spoke.addingTimeInterval(60))).rows
        XCTAssertTrue(rows.first?.switchedOff == true)
    }

    func testAnAgentThatSpokeSinceTheFirstDayIsOn() {
        let rows = GridAssembler.rows(inputs(
            discovered: [found(A)], lampSince: spoke.addingTimeInterval(-60))).rows
        XCTAssertFalse(rows.first?.switchedOff == true)
        XCTAssertEqual(rows.first?.lamp, .ready)
    }

    /// The user's own switch outranks the date, in both directions.
    func testTheSwitchOutranksTheFirstDay() {
        let on = GridAssembler.rows(inputs(
            discovered: [found(A)], switchedOn: [A],
            lampSince: spoke.addingTimeInterval(60))).rows
        XCTAssertFalse(on.first?.switchedOff == true)
        let off = GridAssembler.rows(inputs(
            discovered: [found(A)], switchedOff: [A],
            lampSince: spoke.addingTimeInterval(-60))).rows
        XCTAssertTrue(off.first?.switchedOff == true)
    }

    /// An owed turn from before the first day starts off like any other old
    /// agent. On 14 Sep 201 rows held one with no process, and the first day
    /// must not turn them all green.
    func testAnOwedTurnFromBeforeTheFirstDayStartsOff() {
        let verdict = GridAssembler.rows(inputs(
            waiting: [waiting(A)], lampSince: Date()))
        XCTAssertTrue(verdict.rows.first?.switchedOff == true)
        XCTAssertEqual(verdict.clearSwitches, [], "nothing was filed, so nothing is cleared")
    }

    /// A turn that arrives after the first day turns the lamp on by itself.
    func testAnOwedTurnSinceTheFirstDayIsOn() {
        var owed = waiting(A)
        owed.createdAtMs = 1_757_000_000_000
        let verdict = GridAssembler.rows(inputs(
            waiting: [owed], lampSince: Date(timeIntervalSince1970: 1_756_000_000)))
        XCTAssertFalse(verdict.rows.first?.switchedOff == true)
        XCTAssertEqual(verdict.rows.first?.lamp, .ready)
    }

    /// No first day recorded: only the switch files turn a lamp off.
    func testWithNoFirstDayOnlyTheSwitchTurnsALampOff() {
        let rows = GridAssembler.rows(inputs(discovered: [found(A)])).rows
        XCTAssertFalse(rows.first?.switchedOff == true)
    }

    // MARK: - Band 2 without a process (ruling 7)

    private let claudePath = "/Users/x/.claude/projects/thing/t.jsonl"

    private func finished(at date: Date = Date(timeIntervalSince1970: 1_757_000_000))
        -> SessionActivity.Evidence {
        SessionActivity.Evidence(activity: .idle, observedAt: date, modifiedAt: date)
    }

    /// The whole of "a restart changes nothing", for one row: the same agent
    /// with a process and without one is the same row, field for field.
    func testAnAgentIsTheSameRowWithAProcessAndWithout() {
        let stored = waiting(A, path: claudePath)
        let with = GridAssembler.rows(inputs(
            known: [stored], live: [A: live(A, status: "idle")], switchedOn: [A],
            evidence: { _, _ in self.finished() })).rows
        let without = GridAssembler.rows(inputs(
            known: [stored], live: [:], switchedOn: [A],
            evidence: { _, _ in self.finished() })).rows
        XCTAssertEqual(with.count, 1)
        XCTAssertEqual(without, with)
        XCTAssertEqual(without.first?.lamp, .ready)
    }

    /// The store knows hundreds of agents. Without a process, only the ones
    /// whose lamp is on are drawn from it.
    func testAStoredAgentWithNoProcessAndNoLampIsNotDrawnFromTheStore() {
        let rows = GridAssembler.rows(inputs(
            known: [waiting(A, path: claudePath)],
            evidence: { _, _ in self.finished() })).rows
        XCTAssertTrue(rows.isEmpty)
    }

    func testAStoredAgentThatSpokeSinceTheFirstDayIsDrawnWithNoProcess() {
        var stored = waiting(A, path: claudePath)
        stored.createdAtMs = 1_757_000_000_000
        let rows = GridAssembler.rows(inputs(
            known: [stored], evidence: { _, _ in self.finished() },
            lampSince: Date(timeIntervalSince1970: 1_756_000_000))).rows
        XCTAssertEqual(rows.map(\.id), [A])
        XCTAssertFalse(rows.first?.switchedOff == true)
    }

    // MARK: - One conversation, one row, with no process (issue 826)

    /// Two stored halves of one conversation, both lit, neither with a
    /// process. Before ruling 7 a missing process hid the older half by
    /// accident. The later half carries the conversation, so it is the row,
    /// whichever half the store lists first.
    func testTwoLitHalvesOfOneConversationDrawOneRow() {
        let older = waiting(A, path: claudePath), later = waiting(B, path: claudePath)
        for known in [[older, later], [later, older]] {
            let rows = GridAssembler.rows(inputs(
                known: known, switchedOn: [A, B],
                evidence: { _, _ in self.finished() },
                family: { _ in [self.A, self.B] })).rows
            XCTAssertEqual(rows.map(\.id), [B], "A is B's earlier half, not a second agent")
        }
    }

    /// The half with a process is the row. The lit half with none gives way.
    func testALitHalfGivesWayToTheHalfWithAProcess() {
        let older = waiting(A, path: claudePath), later = waiting(B, path: claudePath)
        for known in [[older, later], [later, older]] {
            let rows = GridAssembler.rows(inputs(
                known: known, live: [A: live(A)], switchedOn: [A, B],
                evidence: { _, _ in self.finished() },
                family: { _ in [self.A, self.B] })).rows
            XCTAssertEqual(rows.map(\.id), [A])
        }
    }

    /// A later half that this band cannot draw does not take the row with it.
    func testALaterHalfWithNoTranscriptLeavesTheRowToTheEarlierHalf() {
        let older = waiting(A, path: claudePath), later = waiting(B, path: "/gone.jsonl")
        let rows = GridAssembler.rows(inputs(
            known: [older, later], switchedOn: [A, B],
            evidence: { path, _ in path == self.claudePath ? self.finished() : nil },
            family: { _ in [self.A, self.B] })).rows
        XCTAssertEqual(rows.map(\.id), [A])
    }

    /// A later half whose lamp is off does not hide the lit one.
    func testALaterHalfThatIsOffLeavesTheRowToTheLitHalf() {
        let older = waiting(A, path: claudePath), later = waiting(B, path: claudePath)
        let rows = GridAssembler.rows(inputs(
            known: [older, later], switchedOn: [A],
            evidence: { _, _ in self.finished() },
            family: { _ in [self.A, self.B] })).rows
        XCTAssertEqual(rows.map(\.id), [A])
    }

    /// No process and no readable transcript is not an agent.
    func testAStoredAgentWithNeitherProcessNorTranscriptIsNotDrawn() {
        let rows = GridAssembler.rows(inputs(
            known: [waiting(A, path: claudePath)], switchedOn: [A])).rows
        XCTAssertTrue(rows.isEmpty)
    }

    /// Ruling 4, from the store: the turn was open and the process is gone.
    func testAStoredAgentThatStoppedMidTurnIsAmber() {
        let open = SessionActivity.Evidence(activity: .working, observedAt: nil, modifiedAt: nil)
        let rows = GridAssembler.rows(inputs(
            known: [waiting(A, path: claudePath)], switchedOn: [A],
            evidence: { _, _ in open })).rows
        XCTAssertEqual(rows.first?.lamp, .fault)
        XCTAssertEqual(rows.first?.aux, "stopped mid-turn")
        XCTAssertEqual(rows.first?.fault?.kind, .agentRestarted)
    }

    /// And the registry that could not be read stops no turn.
    func testAnUnreadableRegistryDoesNotCallAStoredTurnStopped() {
        let open = SessionActivity.Evidence(activity: .working, observedAt: nil, modifiedAt: nil)
        let rows = GridAssembler.rows(inputs(
            known: [waiting(A, path: claudePath)], switchedOn: [A],
            evidence: { _, _ in open }, livenessKnown: false)).rows
        XCTAssertEqual(rows.first?.lamp, .working)
    }

    // MARK: - Ordering, after every band

    /// A row the user filed drops below every lit one, with a process or
    /// without, and the lit ones keep their recency order.
    func testAFiledRowSinksBelowTheLitOnes() {
        let verdict = GridAssembler.rows(inputs(
            waiting: [waiting(A)], known: [waiting(B)],
            discovered: [found(C)], live: [A: live(A), B: live(B)], switchedOff: [B]))
        XCTAssertEqual(verdict.rows.map { $0.id }, [C, A, B],
                       "the lit ones newest first, then the filed one")
    }

    // MARK: - An unanswered turn keeps its lamp when the process ends

    /// RE-RULED 30 Nov 2026 (ruling 7). On 14 Sep, 201 of 223 green rows had
    /// no live process and could not take a reply, so this band greyed them.
    /// The reply starts the process now, so the row is green and tells the
    /// truth.
    func testAWaitingSessionWhoseProcessIsGoneKeepsItsLamp() {
        let verdict = GridAssembler.rows(inputs(
            waiting: [waiting(A)], live: [B: live(B)]))
        let row = verdict.rows.first { $0.id == A }
        XCTAssertEqual(row?.lamp, .ready)
        XCTAssertEqual(row?.switchedOff, false)
    }

    /// But it is never blue with no process: blue says the agent works now.
    /// The turn after the owed one was open, so it is a stopped turn, amber,
    /// in the same words as every other band (ruling 4).
    func testAWaitingSessionWithNoProcessIsNeverBlue() {
        let open = SessionActivity.Evidence(activity: .working, observedAt: nil, modifiedAt: nil)
        let verdict = GridAssembler.rows(inputs(
            waiting: [waiting(A, path: claudePath)], live: [:], evidence: { _, _ in open }))
        XCTAssertEqual(verdict.rows.first?.lamp, .fault)
        XCTAssertEqual(verdict.rows.first?.aux, "stopped mid-turn")
        XCTAssertEqual(verdict.rows.first?.fault?.kind, .agentRestarted)
    }

    /// With its process, the same row is blue.
    func testAWaitingSessionWhoseNextTurnIsOpenIsBlueWithAProcess() {
        let open = SessionActivity.Evidence(activity: .working, observedAt: nil, modifiedAt: nil)
        let verdict = GridAssembler.rows(inputs(
            waiting: [waiting(A, path: claudePath)], live: [A: live(A)],
            evidence: { _, _ in open }))
        XCTAssertEqual(verdict.rows.first?.lamp, .working)
        XCTAssertNil(verdict.rows.first?.fault)
    }

    /// The harness of an owed turn does not leave with the process. It was
    /// read off the process alone, so 13 of 21 real rows changed on 30 Nov.
    func testAnOwedTurnKeepsItsHarnessWithNoProcess() {
        let with = GridAssembler.rows(inputs(
            waiting: [waiting(A, path: claudePath)], live: [A: live(A)])).rows
        let without = GridAssembler.rows(inputs(
            waiting: [waiting(A, path: claudePath)], live: [:])).rows
        XCTAssertEqual(without.first?.harness, ClaudeCodeAdapter().id)
        XCTAssertEqual(without, with)
    }

    // MARK: - A turn that was over, in a shape the file cannot express

    /// The process says idle and the file says a turn is open: the row is
    /// green, and the band asks for the moment to be written down.
    func testAnIdleProcessOverAnOpenFileIsRecorded() {
        let open = SessionActivity.Evidence(
            activity: .working, observedAt: Date(timeIntervalSince1970: 1_000), modifiedAt: nil)
        let verdict = GridAssembler.rows(inputs(
            known: [waiting(A, path: claudePath)], live: [A: live(A, status: "idle")],
            evidence: { _, _ in open }))
        XCTAssertEqual(verdict.rows.first?.lamp, .ready)
        XCTAssertEqual(verdict.sawIdle, [A])
    }

    /// Written once: a moment later than the file's last word is enough.
    func testAMomentAlreadyRecordedIsNotRecordedAgain() {
        let open = SessionActivity.Evidence(
            activity: .working, observedAt: Date(timeIntervalSince1970: 1_000), modifiedAt: nil)
        var given = inputs(
            known: [waiting(A, path: claudePath)], live: [A: live(A, status: "idle")],
            evidence: { _, _ in open })
        given.seenIdle = [A: Date(timeIntervalSince1970: 2_000)]
        XCTAssertEqual(GridAssembler.rows(given).sawIdle, [])
    }

    /// With the process gone, the recorded moment keeps the row green. It is
    /// the same row as before, field for field.
    func testATurnSeenOverStaysGreenWithNoProcess() {
        let open = SessionActivity.Evidence(
            activity: .working, observedAt: Date(timeIntervalSince1970: 1_000), modifiedAt: nil)
        let with = GridAssembler.rows(inputs(
            known: [waiting(A, path: claudePath)], live: [A: live(A, status: "idle")],
            switchedOn: [A], evidence: { _, _ in open })).rows
        var gone = inputs(known: [waiting(A, path: claudePath)], live: [:],
                          switchedOn: [A], evidence: { _, _ in open })
        gone.seenIdle = [A: Date(timeIntervalSince1970: 2_000)]
        let without = GridAssembler.rows(gone).rows
        XCTAssertEqual(without.first?.lamp, .ready)
        XCTAssertEqual(without, with)
    }

    /// A file that moved on after the recorded moment is a new turn, and the
    /// old moment says nothing about it.
    func testAMomentOlderThanTheFilesLastWordDoesNotCount() {
        let open = SessionActivity.Evidence(
            activity: .working, observedAt: Date(timeIntervalSince1970: 3_000), modifiedAt: nil)
        var gone = inputs(known: [waiting(A, path: claudePath)], live: [:],
                          switchedOn: [A], evidence: { _, _ in open })
        gone.seenIdle = [A: Date(timeIntervalSince1970: 2_000)]
        XCTAssertEqual(GridAssembler.rows(gone).rows.first?.lamp, .fault)
    }

    // MARK: - A live session the store never saw is the row disk will draw

    /// Band 3 draws it while the process lives and band 4 after. The same
    /// transcript must be the same row in both.
    func testALiveSessionWithNoStoredTurnIsTheSameRowAfterItsProcessEnds() {
        let done = SessionActivity.Evidence(
            activity: .idle, observedAt: Date(timeIntervalSince1970: 1_757_000_000),
            modifiedAt: nil)
        let with = GridAssembler.rows(inputs(
            discovered: [found(A, liveness: .live)], live: [A: live(A, status: "idle")],
            evidence: { _, _ in done })).rows
        let without = GridAssembler.rows(inputs(
            discovered: [found(A, liveness: .gone)], live: [:],
            evidence: { _, _ in done })).rows
        XCTAssertEqual(with.count, 1)
        XCTAssertEqual(without, with)
    }

    /// Neither a registry that could not answer nor one that answered
    /// "nobody" greys a row. The second did from 16 Sep until ruling 7.
    func testNeitherAFailedProbeNorAnEmptyOneGreysARow() {
        let failed = GridAssembler.rows(inputs(waiting: [waiting(A), waiting(B)], live: [:],
                                               livenessKnown: false))
        XCTAssertEqual(failed.rows.map(\.lamp), [.ready, .ready])
        let empty = GridAssembler.rows(inputs(waiting: [waiting(A), waiting(B)], live: [:],
                                              livenessKnown: true))
        XCTAssertEqual(empty.rows.map(\.lamp), [.ready, .ready])
    }

    // MARK: - Hearing a row does not move it (14 Sep, reversing #428)

    /// For one afternoon unread green sorted above read green, so that a
    /// remote agent enumerated last could win a slot. Robert reversed it the
    /// same day: a row he had just heard dropped out of its place and was
    /// hard to find again. Green orders by recency, whether or not it is
    /// read, so the local band (already recency-ordered) stays ahead of the
    /// fifth band, unread or not.
    func testHearingARowDoesNotMoveItBelowAnUnreadOne() {
        var agent = AgentSession.of("remote-1", provider: "crobot", state: .completed)
        agent.title = "the cloud one"
        agent.updatedAt = Date(timeIntervalSinceNow: -600)
        // The local row needs a REAL time since #454. `waiting(_:)` stamps
        // `createdAtMs: 0`, so under recency ordering this fixture's local row
        // sat in 1970 and the remote one led on merit — which would have been
        // this test reporting a fixture's clock rather than its own claim.
        // Its claim is that HEARING a row does not move it, and that holds at
        // any timestamp; it just needs the two rows to be comparable.
        var local = waiting(A, heardThrough: 9)
        local.createdAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        let verdict = GridAssembler.rows(inputs(
            waiting: [local], live: [A: live(A)],
            remote: .init(agents: [agent], unread: [agent.id])))
        XCTAssertEqual(verdict.rows.map(\.read), [.opened, .unread],
                       "the local row is heard and the remote one is not")
        XCTAssertEqual(verdict.rows.first?.id, A,
                       "and the heard row keeps its place: read-state does not order the grid")
        XCTAssertEqual(verdict.rows.count, 2, "and the remote row is still there")
    }

    /// Recorded so the card can ask the same question the rows answered and get
    /// the same answer.
    func testEveryLiveRowsHarnessIsReportedBack() {
        let verdict = GridAssembler.rows(inputs(
            live: [A: live(A), B: live(B, harness: CodexAdapter().id)]))
        XCTAssertEqual(verdict.harnessById[A], ClaudeCodeAdapter().id)
        XCTAssertEqual(verdict.harnessById[B], CodexAdapter().id)
    }
}

// MARK: - A provider owns its agents' rows (#459, 15 Sep 2026)

extension GridRowsTests {

    /// **Driving a remote agent must not make its row disappear.** Sending to
    /// it wrote a local `waiting` record under its addressable id; band 1 used
    /// to claim that id and draw a husk — no harness, a terminal door, an
    /// unlit lamp — while band 5 skipped the real remote row as already placed.
    /// Measured on Robert's panel: the crobot task drawn twice, the tap opening
    /// a tmux pane that exited on arrival.
    func testAProviderOwnsItsRowEvenWhenDrivingItWroteALocalRecord() {
        let id = AgentSession.id("ui-task", provider: "crobot")
        var agent = AgentSession.of("ui-task", provider: "crobot", state: .completed)
        agent.title = "the real one"
        agent.repository = "Coframe/crobot"
        agent.url = URL(string: "https://crobot.example/task/ui-task")

        // The husk the drive left behind: a waiting turn AND a known session,
        // both under the agent's addressable id.
        var husk = WaitingSession(sessionId: id, latestId: 1, createdAtMs: 0, hookEvent: .stop)
        husk.heardThrough = nil

        let rows = GridAssembler.rows(inputs(
            waiting: [husk], known: [husk], live: [id: live(id)],
            remote: .init(agents: [agent]))).rows

        let forID = rows.filter { $0.id == id }
        XCTAssertEqual(forID.count, 1, "the agent must have exactly one row, not a husk plus a real one")
        let row = forID.first
        XCTAssertEqual(row?.harness, "crobot", "the row is the provider's, so it names the provider")
        XCTAssertEqual(row?.name, "the real one", "with the provider's own title, not a short id")
        XCTAssertEqual(row?.door, .page(URL(string: "https://crobot.example/task/ui-task")!),
                       "and its door is the page, never a terminal onto a pane we do not own")
        XCTAssertEqual(row?.lamp, .ready, "a finished cloud turn is green, not a husk")
        XCTAssertEqual(row?.switchedOff, false)
    }

    /// The guard is narrow: a purely local session that a provider does NOT
    /// own is untouched, so this cannot swallow ordinary rows.
    func testALocalSessionAProviderDoesNotOwnIsUnaffected() {
        let verdict = GridAssembler.rows(inputs(
            waiting: [waiting(A)], live: [A: live(A)],
            remote: .init(agents: [AgentSession.of("elsewhere", provider: "crobot")])))
        XCTAssertTrue(verdict.rows.contains { $0.id == A }, "the local row is still drawn")
    }
}
