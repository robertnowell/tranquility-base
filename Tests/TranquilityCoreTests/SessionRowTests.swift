import XCTest
@testable import TranquilityCore

/// The session grid's data model and pure logic, extracted from the app
/// layer (App-lane P6, 24 Aug) specifically so the real behavioral rules
/// it encodes — what a tap does, what a lamp click does, which rows the
/// grid draws — could finally be asserted without a window server. None
/// of this had any coverage before; `Sources/TranquilityApp` has none and
/// cannot easily have any (CLAUDE.md rule 7).
final class SessionRowTests: XCTestCase {

    /// A green fixture carries an unread turn, because that is what a green
    /// LOCAL row always has: band 1 stamps `.unread` or `.opened` and nothing
    /// else builds one. A green row with `read: .none` is a remote agent that
    /// has never spoken, and since 15 Sep it does not announce (there is
    /// nothing in the store to read out). The fixtures used to build green
    /// rows with no read state and assert they announced — describing a row
    /// production never makes, and hiding the one it does.
    private func row(id: String = "a1b2c3d4e5", lamp: Lamp = .ready,
                     switchedOff: Bool = false, aux: String = "aux", detail: String? = nil,
                     read: ReadState? = nil, spoke: Bool = true,
                     door: SessionRow.Door = .terminal, at: Date? = nil,
                     fault: SessionRow.Fault? = nil
    ) -> SessionRow {
        SessionRow(id: id, name: "name", aux: aux, lamp: lamp,
                   read: read ?? (lamp == .ready ? .unread : .none),
                   switchedOff: switchedOff, detail: detail, door: door,
                   hasRecordedTurn: spoke, lastActivity: at, fault: fault)
    }

    /// Every lamp there is. `.unlit` left on 30 Nov 2026 (ruling 6): a row
    /// never shows whether a process exists.
    private let everyLamp: [Lamp] = [.ready, .working, .running, .fault]

    /// One door of each kind, `Door.none` last.
    private let everyDoor: [SessionRow.Door] = [
        .terminal, .page(URL(string: "https://example.test/task/a")!),
        .shell("agent --session ses_1", directory: "/tmp"), .pane("tb-oc-ses_1"), .none,
    ]

    // MARK: - Lamp

    func testOnlyReadyWorkingFaultAreLit() {
        XCTAssertTrue(Lamp.ready.isLit)
        XCTAssertTrue(Lamp.working.isLit)
        XCTAssertTrue(Lamp.fault.isLit)
        XCTAssertFalse(Lamp.running.isLit, "alive with nothing in flight is off, not a fourth color")
    }

    func testOnlyReadyAndFaultAskForYou() {
        // working is MIL-STD-411's advisory channel — news, not a question.
        XCTAssertTrue(Lamp.ready.asksForYou)
        XCTAssertTrue(Lamp.fault.asksForYou)
        XCTAssertFalse(Lamp.working.asksForYou)
        XCTAssertFalse(Lamp.running.asksForYou)
    }

    /// Green is filled only while a turn is unheard. A quiet agent is green
    /// with no waiting turn (ruling 6), and its lamp is a ring from the start.
    func testAGreenLampIsFilledOnlyWhileATurnIsUnheard() {
        func row(_ lamp: Lamp, _ read: ReadState) -> SessionRow {
            SessionRow(id: "a", name: "a", aux: "", lamp: lamp, read: read)
        }
        XCTAssertFalse(row(.ready, .unread).hollowLamp)
        XCTAssertTrue(row(.ready, .opened).hollowLamp)
        XCTAssertTrue(row(.ready, .none).hollowLamp, "a quiet agent asks nothing")
        // Amber with no stored turn still asks: a stopped turn, a dialog.
        XCTAssertFalse(row(.fault, .none).hollowLamp)
        XCTAssertFalse(row(.fault, .unread).hollowLamp)
        XCTAssertTrue(row(.fault, .opened).hollowLamp)
        // Blue is news and carries no read state. Off is its own socket.
        XCTAssertFalse(row(.working, .opened).hollowLamp)
        XCTAssertFalse(row(.running, .none).hollowLamp)
    }

    // MARK: - RowAction: what a tap does

    func testTapOnFaultGoesToAgent() {
        XCTAssertEqual(SessionRow.action(for: row(lamp: .fault)), .goToAgent)
    }

    func testTapOnWorkingOpensTheCardWhenItHasOne() {
        // Ruled 15 Sep 2026, reversing 24 Aug: only amber goes straight to
        // the agent. A blue row with a recorded turn reads its card, which
        // carries GO TO AGENT; a blue row with nothing recorded still takes
        // the door, exactly as green does.
        XCTAssertEqual(SessionRow.action(for: row(lamp: .working, read: .opened)), .announce)
        XCTAssertEqual(SessionRow.action(for: row(lamp: .working, read: .unread)), .announce)
        XCTAssertEqual(SessionRow.action(for: row(lamp: .working, read: .none, spoke: false)), .announce)
    }

    /// 21 Sep: answered is not unspoken. A delivered reply takes the session
    /// out of the waiting set, so its row reads `.none`; the turn is still in
    /// the store and the card still opens. Robert tapped exactly this row and
    /// got the terminal. The read state is not the routing fact.
    func testTapOnAnAnsweredBlueRowOpensTheCard() {
        for lamp: Lamp in [.working, .running, .ready] {
            XCTAssertEqual(SessionRow.action(for: row(lamp: lamp, read: .none, spoke: true)), .announce,
                           "\(lamp), answered, must open the card")
            XCTAssertEqual(SessionRow.action(for: row(lamp: lamp, read: .none, spoke: false)), .announce,
                           "\(lamp), never spoke, opens a reply card")
        }
        // And the same through a remote door: the spool wrote its turns.
        let door = SessionRow.Door.pane("tb-oc-ses_1")
        let answered = SessionRow(id: "r", name: "r", aux: "", lamp: .working, read: .none,
                                  harness: "opencode", door: door, hasRecordedTurn: true)
        XCTAssertEqual(SessionRow.action(for: answered), .announce)
        let unspoken = SessionRow(id: "r", name: "r", aux: "", lamp: .working, read: .none,
                                  harness: "opencode", door: door)
        XCTAssertEqual(SessionRow.action(for: unspoken), .attachPane("tb-oc-ses_1"))
    }

    func testTapOnQuietOpensTheCardWhenItHasOne() {
        // Same ruling, same shape, for the quiet lamp.
        XCTAssertEqual(SessionRow.action(for: row(lamp: .running, read: .opened)), .announce)
        XCTAssertEqual(SessionRow.action(for: row(lamp: .running, read: .none, spoke: false)), .announce)
    }

    func testOnlyAmberGoesStraightToTheAgent() {
        // The whole 15 Sep rule in one assertion: with a turn to read, every
        // lamp but amber opens the card; amber points at the terminal
        // whatever it has recorded.
        for lamp: Lamp in [.ready, .working, .running] {
            XCTAssertEqual(SessionRow.action(for: row(lamp: lamp, read: .opened)), .announce,
                           "\(lamp) with a turn must open the card")
        }
        for read: ReadState in [.none, .unread, .opened] {
            for spoke in [true, false] {
                XCTAssertEqual(SessionRow.action(for: row(lamp: .fault, read: read, spoke: spoke)), .goToAgent,
                               "amber must go to the agent, read=\(read) spoke=\(spoke)")
            }
        }
    }

    // Ruling 6, 30 Nov 2026: `isLive` asked whether a process was behind the
    // row. A row never shows that now, so the question is whether it opens.
    func testAQuietRowCanBeOpened() {
        XCTAssertTrue(SessionRow.hasDoor(row(lamp: .running)))
    }

    // Ruling 6, 30 Nov 2026: the same question for a row that works.
    func testAWorkingRowCanBeOpened() {
        // Its verb changed; its door did not. GO TO AGENT and the row menu
        // both hang off hasDoor, and they must not have quietly gone away
        // with the announcement.
        XCTAssertTrue(SessionRow.hasDoor(row(lamp: .working)))
    }

    // Ruling 6, 30 Nov 2026: there is no dead row and no revive. The one
    // amber that does not go to the agent is a turn that a restart stopped
    // (ruling 4): its tap continues the turn. Every other amber keeps its door.
    func testTapOnAStoppedTurnContinuesItAndAnOrdinaryAmberGoesToTheAgent() {
        let stopped = SessionRow.Fault(kind: .agentRestarted, reason: "stopped mid-turn")
        for spoke in [true, false] {
            XCTAssertEqual(SessionRow.action(for: row(lamp: .fault, spoke: spoke, fault: stopped)),
                           .continueTurn, "a stopped turn continues, spoke=\(spoke)")
        }
        XCTAssertEqual(SessionRow.action(for: row(lamp: .fault)), .goToAgent,
                       "an amber with no fault on record is answered in its terminal")
        for kind in FailureKind.allCases where kind != .agentRestarted {
            let other = SessionRow.Fault(kind: kind, reason: "needs you")
            XCTAssertEqual(SessionRow.action(for: row(lamp: .fault, fault: other)), .goToAgent,
                           "\(kind) is not a stopped turn, so its tap is the door")
        }
        // The door is the row's own, as for every other amber.
        XCTAssertEqual(
            SessionRow.action(for: row(lamp: .fault, door: .pane("tb-oc-ses_1"),
                                       fault: SessionRow.Fault(kind: .agentFault, reason: "limit"))),
            .attachPane("tb-oc-ses_1"))
        // And the fault decides only on amber: no other lamp continues a turn.
        for lamp in everyLamp where lamp != .fault {
            XCTAssertNotEqual(SessionRow.action(for: row(lamp: lamp, fault: stopped)), .continueTurn,
                              "\(lamp) must not continue a turn")
        }
    }

    // Ruling 6, 30 Nov 2026: a tap did nothing on a row whose process could
    // not be proven gone. No row says that now. A tap on a local row always
    // does something, lamp on or off, and the act starts the process.
    func testATapOnALocalRowAlwaysDoesSomething() {
        for lamp in everyLamp {
            for spoke in [true, false] {
                for off in [true, false] {
                    XCTAssertNotEqual(
                        SessionRow.action(for: row(lamp: lamp, switchedOff: off, spoke: spoke)),
                        SessionRow.RowAction.none,
                        "\(lamp) spoke=\(spoke) off=\(off) must not be a dead control")
                }
            }
        }
    }

    // Ruling 6, 30 Nov 2026: `hasDoor` is false only for `Door.none`, whatever
    // the lamp says and whether it is on or off.
    func testHasDoorIsFalseOnlyForARowWithNoDoor() {
        for door in everyDoor {
            for lamp in everyLamp {
                for off in [true, false] {
                    XCTAssertEqual(
                        SessionRow.hasDoor(row(lamp: lamp, switchedOff: off, door: door)),
                        door != SessionRow.Door.none, "door=\(door) lamp=\(lamp) off=\(off)")
                }
            }
        }
    }

    // MARK: - LampAction: what a lamp click does

    // Ruling 6, 30 Nov 2026: there is one list, so the face is not asked. A
    // lamp that is on turns off, whatever colour it is.
    func testLampClickTurnsOffEveryRowWhoseLampIsOn() {
        for lamp in everyLamp {
            XCTAssertEqual(SessionRow.lampAction(for: row(lamp: lamp)), .turnOff)
        }
    }

    // Ruling 6, 30 Nov 2026: and a lamp that is off turns on.
    func testLampClickTurnsOnEveryRowWhoseLampIsOff() {
        for lamp in everyLamp {
            XCTAssertEqual(SessionRow.lampAction(for: row(lamp: lamp, switchedOff: true)), .turnOn)
            XCTAssertEqual(SessionRow.lampAction(for: row(lamp: lamp).switchedOffCopy()), .turnOn)
        }
    }

    // Ruling 6, 30 Nov 2026: the lamp click reads one fact, `switchedOff`.
    // It had a third verb, revive, for a row with no process. Nothing else
    // about a row changes what the click does.
    func testLampClickReadsOnlyTheSwitch() {
        let stopped = SessionRow.Fault(kind: .agentRestarted, reason: "stopped mid-turn")
        let faults: [SessionRow.Fault?] = [nil, stopped]
        let dates: [Date?] = [nil, Date(timeIntervalSince1970: 0)]
        let reads: [ReadState] = [.none, .unread, .opened]
        for off in [true, false] {
            let expected: SessionRow.LampAction = off ? .turnOn : .turnOff
            for lamp in everyLamp {
                for door in everyDoor {
                    for spoke in [true, false] {
                        for read in reads {
                            for fault in faults {
                                for at in dates {
                                    let r = row(lamp: lamp, switchedOff: off, read: read, spoke: spoke,
                                                door: door, at: at, fault: fault)
                                    XCTAssertEqual(SessionRow.lampAction(for: r), expected,
                                                   "off=\(off) lamp=\(lamp) door=\(door) spoke=\(spoke)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - quietRowsLast: the four bands

    // Ruling 6, 30 Nov 2026: four bands, asking, working, running, switched
    // off. The fifth, for rows whose process had ended, is gone.
    func testQuietRowsLastOrdersAskingThenWorkingThenRunningThenSwitchedOff() {
        let ready = row(id: "ready1", lamp: .ready)
        let amber = row(id: "amber1", lamp: .fault)
        let working = row(id: "working1", lamp: .working)
        let running = row(id: "running1", lamp: .running)
        let off = row(id: "off1", lamp: .ready, switchedOff: true)
        // Deliberately scrambled input — the function must do the sorting,
        // not merely preserve an already-correct order.
        let ordered = SessionRow.quietRowsLast([off, running, working, ready, amber])
        XCTAssertEqual(ordered.map(\.id), ["ready1", "amber1", "working1", "running1", "off1"],
                       "a switched-off row is the last band, below every lamp that is on")
    }

    // Ruling 6, 30 Nov 2026: a switched-off row had dead rows below it. It is
    // the bottom band now: below every row whose lamp is on, whatever lamp
    // the row held when it was filed and however recently it spoke, and the
    // filed rows keep the order they arrived in.
    func testSwitchedOffRowsSitBelowEveryRowWhoseLampIsOn() {
        let now = Date()
        let filedFirst = row(id: "filed1", lamp: .ready, switchedOff: true, at: now)
        let filedSecond = row(id: "filed2", lamp: .fault, switchedOff: true, at: now)
        let filedCopy = row(id: "filed3", lamp: .working, at: now).switchedOffCopy()
        let quiet = (1...3).map { row(id: "quiet\($0)", lamp: .running) }
        let ordered = SessionRow.quietRowsLast([filedFirst, filedSecond, filedCopy] + quiet)
        XCTAssertEqual(ordered.map(\.id), ["quiet1", "quiet2", "quiet3", "filed1", "filed2", "filed3"],
                       "the quiet rows keep their own order, and the filed rows theirs behind them")
    }

    func testQuietRowsLastIsAStablePartitionWithinABand() {
        // Two `.ready` rows: their relative order must survive untouched —
        // the caller has already established recency and a comparator
        // that reshuffled ties would silently spend that ordering.
        let first = row(id: "first", lamp: .ready)
        let second = row(id: "second", lamp: .ready)
        let ordered = SessionRow.quietRowsLast([first, second])
        XCTAssertEqual(ordered.map(\.id), ["first", "second"])
    }

    /// The 14 Sep reversal of #428, stated as the thing the user could see: he
    /// heard a row and it moved down the grid, under every unread one. The
    /// caller orders lit rows by recency; hearing one changes its weight on
    /// screen and nothing else.
    func testAHeardGreenRowKeepsItsPlaceAboveAnUnreadOne() {
        let heard = SessionRow(id: "heard", name: "heard", aux: "aux", lamp: .ready,
                               read: .opened)
        let unread = SessionRow(id: "unread", name: "unread", aux: "aux", lamp: .ready,
                                read: .unread)
        let amber = SessionRow(id: "amber", name: "amber", aux: "aux", lamp: .fault)
        let ordered = SessionRow.quietRowsLast([heard, unread, amber])
        XCTAssertEqual(ordered.map(\.id), ["heard", "unread", "amber"],
                       "lit rows keep the recency order they arrived in, read or not")
    }

    /// The panel's `quietRowsDrill`, mirrored. That drill shipped red twice on
    /// 14 Sep because the panel has no unit tests and nobody re-ran it; this
    /// is the same fixture, so the next drift fails here first.
    func testTheQuietRowsDrillFixtureHoldsInTheSuite() {
        func row(_ id: String, _ lamp: Lamp) -> SessionRow {
            SessionRow(id: id, name: id, aux: id, lamp: lamp)
        }
        // The drill's two closed rows left with `.unlit` (ruling 6, 30 Nov
        // 2026). Its filed row is seeded first, as there.
        let mixed = [row("w1", .working), row("i1", .running),
                     row("r1", .ready), row("i2", .running),
                     row("f1", .fault), row("w2", .working)]
        let sorted = SessionRow.quietRowsLast(mixed).map(\.id)
        XCTAssertEqual(sorted, ["r1", "f1", "w1", "w2", "i1", "i2"],
                       "asks-for-you, then blue, each in arrival order; then quiet")
        let withFiled = SessionRow.quietRowsLast(
            [SessionRow(id: "filed", name: "filed", aux: "filed",
                        lamp: .running, switchedOff: true),
             row("i1", .running), row("w1", .working)]).map(\.id)
        XCTAssertEqual(withFiled, ["w1", "i1", "filed"],
                       "a lamp turned off sinks below every other")
    }

    // MARK: - A green row with nothing to say still has its door (15 Sep 2026)

    /// #458 made a green row with `read: .none` answer `.none`, and `isLive`
    /// reads liveness off that verb: so the row lost Go to Agent and End
    /// Session, and the panel's `terminate` drill went red on every launch
    /// from 14:02 that day. Green means its agent finished a turn; it is alive
    /// by definition, and like every other live lamp that cannot announce it
    /// gets its door. The remote case with no pane and no page still answers
    /// `.none`, through the door, and RemoteRowsTests holds that.
    ///
    /// `isLive` left on 30 Nov 2026 (ruling 6). `hasDoor` holds what Go to
    /// Agent and End Session hang off now.
    func testAGreenRowWithNothingToAnnounceGetsAReplyCardAndKeepsItsDoor() {
        let silent = SessionRow(id: "s", name: "s", aux: "", lamp: .ready, read: .none)
        XCTAssertEqual(SessionRow.action(for: silent), .announce)
        XCTAssertTrue(SessionRow.hasDoor(silent))
        let heard = SessionRow(id: "h", name: "h", aux: "", lamp: .ready, read: .opened,
                               hasRecordedTurn: true)
        XCTAssertEqual(SessionRow.action(for: heard), .announce,
                       "a row with a turn in the store still announces it")
    }

    /// And a REMOTE green row is no different (15 Sep, second witness): its
    /// turn is in the local store by the spool, so with something unread it
    /// announces; its door is for when it has nothing to say, and for Go to
    /// Agent on the card. Robert clicked the row after OpenCode answered and
    /// got a Terminal instead of the answer.
    /// Amber goes to the agent, remote or local: a remote row's door is the
    /// pane its TUI has been attached in since it started, where the
    /// permission is on screen (15 Sep 9:11 PM; pane, not a fresh attach,
    /// 17 Sep: a TUI attached after the ask never shows it).
    func testAnAmberRemoteRowGoesToItsDoorWhereTheQuestionIs() {
        let door = SessionRow.Door.pane("tb-oc-ses_1")
        let asking = SessionRow(id: "r", name: "r", aux: "Read x.png?", lamp: .fault, read: .unread,
                                harness: "opencode", door: door)
        XCTAssertEqual(SessionRow.action(for: asking), .attachPane("tb-oc-ses_1"))
        let broken = SessionRow(id: "r", name: "r", aux: "cannot reach it", lamp: .fault, read: .none,
                                harness: "opencode", door: door)
        XCTAssertEqual(SessionRow.action(for: broken), .attachPane("tb-oc-ses_1"))
        // A row whose pane could not be made keeps the old door.
        let shell = SessionRow(id: "r", name: "r", aux: "Read x.png?", lamp: .fault, read: .unread,
                               harness: "opencode",
                               door: .shell("opencode attach http://127.0.0.1:1 --session ses_1", directory: "/tmp"))
        XCTAssertEqual(SessionRow.action(for: shell),
                       .openShell("opencode attach http://127.0.0.1:1 --session ses_1", directory: "/tmp"))
        let local = SessionRow(id: "l", name: "l", aux: "needs input", lamp: .fault, read: .unread)
        XCTAssertEqual(SessionRow.action(for: local), .goToAgent, "a local dialog is answered in its pane")
    }

    func testAGreenRemoteRowWithAnUnreadTurnAnnouncesBeforeItsDoor() {
        let door = SessionRow.Door.shell("opencode --session ses_1", directory: "/tmp")
        let unread = SessionRow(id: "r", name: "r", aux: "", lamp: .ready, read: .unread,
                                harness: "opencode", door: door, hasRecordedTurn: true)
        XCTAssertEqual(SessionRow.action(for: unread), .announce)
        let silent = SessionRow(id: "r", name: "r", aux: "", lamp: .ready, read: .none,
                                harness: "opencode", door: door)
        XCTAssertEqual(SessionRow.action(for: silent),
                       .openShell("opencode --session ses_1", directory: "/tmp"))
        XCTAssertTrue(SessionRow.hasDoor(silent))
    }

    // MARK: - Green above blue (ruled 15 Sep 2026)

    /// Robert, on the screenshot #458 produced: "the green lamps should
    /// always be above the blue lamps." A working session writes its
    /// transcript every few seconds, so on a pure recency sort it is always
    /// the newest row on the panel; the blue here is newer than every green
    /// by a wide margin and must still sit under all of them.
    func testBlueSitsBelowEveryGreenHoweverRecentItIs() {
        let sorted = SessionRow.quietRowsLast([
            lit("blue-now", 0, lamp: .working),
            lit("green-yesterday", 16 * 3600),
            lit("green-this-morning", 5 * 3600),
        ]).map(\.id)
        XCTAssertEqual(sorted, ["green-this-morning", "green-yesterday", "blue-now"])
    }

    /// Amber is the other channel that asks (`Lamp.asksForYou`), and it sits
    /// WITH green rather than above it: which of the two asked most recently
    /// is the order that matters. Blue orders among itself the same way.
    func testTheAskingTierAndTheBlueTierEachOrderByRecency() {
        let sorted = SessionRow.quietRowsLast([
            lit("blue-old", 300, lamp: .working),
            lit("amber", 60, lamp: .fault),
            lit("blue-new", 10, lamp: .working),
            lit("green", 30),
        ]).map(\.id)
        XCTAssertEqual(sorted, ["green", "amber", "blue-new", "blue-old"])
    }

    // MARK: - The one list: onRows, offRows, windowSlots (ruling 6, 30 Nov 2026)

    // Ruling 6, 30 Nov 2026: slots decided which rows the grid drew, and a
    // lit row won them. Every row whose lamp is on is in the list now,
    // however many there are, in the order given.
    func testEveryRowWhoseLampIsOnIsInOnRowsHoweverManyThereAre() {
        let rows = (0..<60).map { row(id: "on\($0)", lamp: everyLamp[$0 % everyLamp.count]) }
        XCTAssertEqual(SessionRow.onRows(rows).map(\.id), rows.map(\.id),
                       "sixty lamps on are sixty rows, quiet ones too, in the order given")
        XCTAssertEqual(SessionRow.onRows([]).count, 0)
    }

    func testOnRowsExcludesSwitchedOffEntirely() {
        let off = row(id: "off1", lamp: .ready, switchedOff: true)
        let ready = row(id: "ready1", lamp: .ready)
        XCTAssertEqual(SessionRow.onRows([off, ready]).map(\.id), ["ready1"],
                       "the switch's whole job is to make a session leave the lit rows by hand")
        // Ruling 6, 30 Nov 2026: and it stays in the one list, below them.
        XCTAssertEqual(SessionRow.offRows([off, ready]).map(\.id), ["off1"])
    }

    // Ruling 7, 30 Nov 2026: a row with no process took a slot only inside 7
    // days (`openFor`). No age turns a lamp off or drops a row: the rows whose
    // lamp is off order newest first, and one that cannot say when keeps its
    // place after the dated ones.
    func testOffRowsOrderNewestFirstAndKeepUndatedRowsLast() {
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        func off(_ id: String, daysAgo: Double?) -> SessionRow {
            row(id: id, lamp: .running, switchedOff: true,
                at: daysAgo.map { now.addingTimeInterval(-$0 * 86_400) })
        }
        let rows = [off("undated-first", daysAgo: nil), off("lastMonth", daysAgo: 30),
                    off("today", daysAgo: 0.1), off("undated-second", daysAgo: nil),
                    off("lastYear", daysAgo: 400), off("yesterday", daysAgo: 1)]
        XCTAssertEqual(SessionRow.offRows(rows).map(\.id),
                       ["today", "yesterday", "lastMonth", "lastYear", "undated-first", "undated-second"],
                       "newest first, nothing dropped for its age, and the undated in the order given")
    }

    // Ruling 6, 30 Nov 2026: a lamp that is on does not join the off rows by
    // being quiet, and equal dates keep the order given on every repaint.
    func testOffRowsHoldsOnlySwitchedOffRowsAndIsStable() {
        let at = Date(timeIntervalSince1970: 1_000)
        let rows = [row(id: "quiet", lamp: .running, at: at)]
            + (1...6).map { row(id: "off\($0)", lamp: .running, switchedOff: true, at: at) }
        let expected = (1...6).map { "off\($0)" }
        for _ in 0..<50 {
            XCTAssertEqual(SessionRow.offRows(rows).map(\.id), expected)
        }
    }

    // Ruling 6, 30 Nov 2026: there is one list. The rows whose lamp is on and
    // the rows whose lamp is off are all of it, and no row is in both.
    func testOnRowsAndOffRowsTogetherLoseNothing() {
        let now = Date()
        var rows: [SessionRow] = []
        for (n, lamp) in (everyLamp + everyLamp + everyLamp).enumerated() {
            rows.append(row(id: "r\(n)", lamp: lamp, switchedOff: n % 3 == 0,
                            at: n % 2 == 0 ? now.addingTimeInterval(Double(-n) * 86_400 * 30) : nil))
        }
        let on = SessionRow.onRows(rows), off = SessionRow.offRows(rows)
        XCTAssertEqual(on.count + off.count, rows.count)
        XCTAssertEqual(Set((on + off).map(\.id)), Set(rows.map(\.id)))
        XCTAssertTrue(Set(on.map(\.id)).isDisjoint(with: off.map(\.id)))
        XCTAssertTrue(on.allSatisfy { !$0.switchedOff })
        XCTAssertTrue(off.allSatisfy(\.switchedOff))
        XCTAssertEqual((on + off).sorted { $0.id < $1.id }, rows.sorted { $0.id < $1.id },
                       "and each row is the row that went in, unchanged")
    }

    // Ruling 6, 30 Nov 2026: `shownCount` counted lit lamps. The window holds
    // every row whose lamp is on, quiet ones too, up to what the screen holds.
    func testWindowSlotsShowsEveryLampThatIsOnUpToCapacity() {
        let on = (0..<15).map { row(id: "on\($0)", lamp: everyLamp[$0 % everyLamp.count]) }
        XCTAssertEqual(SessionRow.windowSlots(on, capacity: 20, floor: 8), 15)
        XCTAssertEqual(SessionRow.windowSlots(on, capacity: 10, floor: 8), 10,
                       "capacity clamps even when more lamps are on")
        let quiet = (0..<15).map { row(id: "quiet\($0)", lamp: .running) }
        XCTAssertEqual(SessionRow.windowSlots(quiet, capacity: 20, floor: 8), 15,
                       "a quiet lamp that is on counts: the window reads the switch, not the colour")
    }

    // Ruling 6, 30 Nov 2026: the floor held empty slots. Rows whose lamp is
    // off fill a quiet list's window up to the floor, and no further.
    func testWindowSlotsFillsAQuietListToTheFloorWithOffRows() {
        let off = (0..<30).map { row(id: "off\($0)", lamp: .ready, switchedOff: true) }
        XCTAssertEqual(SessionRow.windowSlots(off, capacity: 20, floor: 8), 8,
                       "nothing on: the floor, filled by rows whose lamp is off")
        let few = (0..<3).map { row(id: "on\($0)", lamp: .ready) }
        XCTAssertEqual(SessionRow.windowSlots(few + off, capacity: 20, floor: 8), 8,
                       "three on and thirty off is still the floor")
        let many = (0..<11).map { row(id: "on\($0)", lamp: .ready) }
        XCTAssertEqual(SessionRow.windowSlots(many + off, capacity: 20, floor: 8), 11,
                       "past the floor the window follows the lamps that are on, not the off rows")
        XCTAssertEqual(SessionRow.windowSlots(few + off, capacity: 5, floor: 8), 5,
                       "and the screen clamps the floor too")
    }

    // Ruling 6, 30 Nov 2026: the floor held on a machine with one row, as
    // empty slots. The window is never taller than the list.
    func testWindowSlotsIsNeverMoreThanTheRowsThereAre() {
        XCTAssertEqual(SessionRow.windowSlots([row(id: "a", lamp: .running, switchedOff: true)],
                                              capacity: 20, floor: 8), 1)
        let three = [row(id: "a", lamp: .ready), row(id: "b", lamp: .running, switchedOff: true),
                     row(id: "c", lamp: .running, switchedOff: true)]
        XCTAssertEqual(SessionRow.windowSlots(three, capacity: 20, floor: 8), 3)
        for count in 0...12 {
            for onCount in 0...count {
                let rows = (0..<count).map { row(id: "r\($0)", lamp: .ready, switchedOff: $0 >= onCount) }
                for capacity in [1, 4, 8, 20] {
                    for floor in [1, 4, 8] {
                        let slots = SessionRow.windowSlots(rows, capacity: capacity, floor: floor)
                        XCTAssertLessThanOrEqual(slots, rows.count)
                        XCTAssertLessThanOrEqual(slots, capacity)
                        XCTAssertGreaterThanOrEqual(slots, min(onCount, capacity),
                                                    "every lamp that is on shows, up to the screen")
                    }
                }
            }
        }
    }

    // Ruling 6, 30 Nov 2026: an empty list has no window at all.
    func testWindowSlotsOfAnEmptyListIsZero() {
        XCTAssertEqual(SessionRow.windowSlots([], capacity: 20, floor: 8), 0)
        XCTAssertEqual(SessionRow.windowSlots([], capacity: 1, floor: 1), 0)
    }

    // MARK: - hoverText

    func testHoverTextIsJustTheNameWithNoDetailAndAuxIsTheShortId() {
        let r = row(aux: SessionRow.shortId("a1b2c3d4e5"), detail: nil)
        XCTAssertEqual(SessionRow.hoverText(for: r), "name")
    }

    func testHoverTextAppendsTheDetailWhenPresent() {
        let r = row(detail: "silent for 2h, no output")
        XCTAssertEqual(SessionRow.hoverText(for: r), "name\nsilent for 2h, no output")
    }

    func testHoverTextFallsBackToAuxWhenThereIsNoDetailButAuxIsntJustTheId() {
        let r = row(aux: "stopped on a usage limit", detail: nil)
        XCTAssertEqual(SessionRow.hoverText(for: r), "name\nstopped on a usage limit")
    }

    // MARK: - displayName / shortId

    func testDisplayNamePrefersLiveNameThenCallsignThenFallback() {
        XCTAssertEqual(SessionRow.displayName(liveName: "tab title", callsign: "cs", fallback: "fb"),
                       "tab title")
        XCTAssertEqual(SessionRow.displayName(liveName: nil, callsign: "cs", fallback: "fb"), "cs")
        XCTAssertEqual(SessionRow.displayName(liveName: "", callsign: "", fallback: "fb"), "fb")
    }

    func testShortIdIsTheLeadingEight() {
        XCTAssertEqual(SessionRow.shortId("a1b2c3d4e5f6"), "a1b2c3d4")
    }

    // MARK: - switchedOffCopy

    func testSwitchedOffCopyForcesTheLampToRunningAndFlagsIt() {
        let r = row(lamp: .fault, switchedOff: false)
        let copy = r.switchedOffCopy()
        XCTAssertEqual(copy.lamp, .running)
        XCTAssertTrue(copy.switchedOff)
        XCTAssertEqual(copy.id, r.id, "everything else about the row survives the copy")
    }

    // Ruling 6, 30 Nov 2026: the rows whose lamp is off order by when they
    // last spoke, so the copy carries the date. It dropped it until that day.
    func testSwitchedOffCopyKeepsWhenTheRowLastSpoke() {
        let at = Date(timeIntervalSince1970: 1_757_000_000)
        let stopped = SessionRow.Fault(kind: .agentRestarted, reason: "stopped mid-turn")
        let r = row(lamp: .fault, detail: "the whole message", read: .unread,
                    door: .pane("tb-oc-ses_1"), at: at, fault: stopped)
        let copy = r.switchedOffCopy()
        XCTAssertEqual(copy.lastActivity, at)
        XCTAssertEqual(copy, SessionRow(id: r.id, name: r.name, aux: r.aux, lamp: .running,
                                        read: r.read, switchedOff: true, detail: r.detail,
                                        harness: r.harness, door: r.door,
                                        hasRecordedTurn: r.hasRecordedTurn, lastActivity: at,
                                        fault: stopped),
                       "only the lamp and the switch change")
    }

    // MARK: - withAux

    func testWithAuxChangesOnlyTheRightHandColumn() {
        let at = Date(timeIntervalSince1970: 1_757_000_000)
        let r = SessionRow(id: "a1b2c3d4e5", name: "name", aux: "a1b2c3d4", lamp: .running,
                           read: .opened, switchedOff: true, detail: "detail", harness: "remote",
                           door: .pane("tb-oc-ses_1"), hasRecordedTurn: true, lastActivity: at,
                           fault: SessionRow.Fault(kind: .agentFault, reason: "limit"))
        let renamed = r.withAux("3d ago")
        XCTAssertEqual(renamed.aux, "3d ago")
        XCTAssertEqual(renamed, SessionRow(
            id: r.id, name: r.name, aux: "3d ago", lamp: r.lamp, read: r.read,
            switchedOff: r.switchedOff, detail: r.detail, harness: r.harness, door: r.door,
            hasRecordedTurn: r.hasRecordedTurn, lastActivity: r.lastActivity, fault: r.fault))
        XCTAssertEqual(renamed.withAux(r.aux), r, "and putting the word back gives the row back")
    }

    // MARK: - ReadState

    func testOnlyUnreadIsAsking() {
        XCTAssertTrue(ReadState.unread.isAsking)
        XCTAssertFalse(ReadState.opened.isAsking)
        XCTAssertFalse(ReadState.none.isAsking)
    }
}

// MARK: - Lit rows order by recency (#454, ruled 14 Sep 2026)

extension SessionRowTests {

    private func lit(_ id: String, _ ago: TimeInterval?, lamp: Lamp = .ready) -> SessionRow {
        SessionRow(id: id, name: id, aux: "", lamp: lamp,
                   lastActivity: ago.map { Date(timeIntervalSinceNow: -$0) })
    }

    /// The whole point: newest first, whatever band enumerated it.
    func testLitRowsSortNewestFirst() {
        let sorted = SessionRow.quietRowsLast([
            lit("old", 900), lit("newest", 5), lit("middle", 60),
        ]).map(\.id)
        XCTAssertEqual(sorted, ["newest", "middle", "old"])
    }

    /// **The case that motivated it.** A remote row is enumerated last by
    /// construction, so before this it could never win a slot however recently
    /// it had spoken. Measured on the real panel beforehand: 0 of 12.
    func testARecentRemoteRowOutranksStaleLocalOnes() {
        let sorted = SessionRow.quietRowsLast([
            lit("local-old", 3600), lit("local-older", 7200),
            lit("remote-just-now", 2),          // arrives last, sorts first
        ]).map(\.id)
        XCTAssertEqual(sorted.first, "remote-just-now")
    }

    /// **Hearing a row must not move it** — Robert's own rule, and the reason
    /// the read-state ranking was reverted. Read-state bolds a row and drives
    /// the announcer; it does not order the grid.
    func testReadingARowDoesNotChangeItsPlace() {
        let before = SessionRow.quietRowsLast([
            lit("a", 10), lit("b", 20), lit("c", 30),
        ]).map(\.id)
        let afterReading = SessionRow.quietRowsLast([
            SessionRow(id: "a", name: "a", aux: "", lamp: .ready, read: .opened,
                       lastActivity: Date(timeIntervalSinceNow: -10)),
            lit("b", 20), lit("c", 30),
        ]).map(\.id)
        XCTAssertEqual(before, afterReading)
    }

    /// A band that cannot say when keeps its arrival place at the END of the
    /// lit rows. "I don't know" is not "never", and sorting it to 1970 would
    /// bury a live agent under every dated one.
    func testRowsWithNoTimestampKeepArrivalOrderAtTheEnd() {
        let sorted = SessionRow.quietRowsLast([
            lit("undated-first", nil), lit("dated", 100), lit("undated-second", nil),
        ]).map(\.id)
        XCTAssertEqual(sorted, ["dated", "undated-first", "undated-second"])
    }

    /// The partition is untouched: recency orders WITHIN the lit band only,
    /// and a quiet or switched-off row does not climb past a lit one by being
    /// recent. The dead row this held left with `.unlit` (ruling 6, 30 Nov
    /// 2026); the row whose lamp is off is the bottom band now.
    func testRecencyDoesNotDisturbTheLampPartition() {
        let sorted = SessionRow.quietRowsLast([
            SessionRow(id: "off", name: "", aux: "", lamp: .running,
                       switchedOff: true, lastActivity: Date()),
            SessionRow(id: "quiet", name: "", aux: "", lamp: .running,
                       lastActivity: Date()),
            lit("lit", 9999),
        ]).map(\.id)
        XCTAssertEqual(sorted, ["lit", "quiet", "off"])
    }

    /// Equal timestamps must not shuffle between repaints: `sorted(by:)` is
    /// not stable in Swift, so arrival is the tiebreak.
    func testEqualTimestampsKeepArrivalOrderEveryTime() {
        let at = Date()
        let rows = (1...6).map {
            SessionRow(id: "r\($0)", name: "", aux: "", lamp: .ready, lastActivity: at)
        }
        let expected = rows.map(\.id)
        for _ in 0..<50 {
            XCTAssertEqual(SessionRow.quietRowsLast(rows).map(\.id), expected)
        }
    }
}
