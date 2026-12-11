import XCTest
@testable import TranquilityCore

/// Project folders, ruled 29 Sep 2026 (`docs/rulings/ruling-project-folders.md`).
/// Each test names the rule it pins.
final class ProjectFoldersTests: XCTestCase {

    private func row(_ id: String, _ lamp: Lamp, at seconds: TimeInterval? = nil) -> SessionRow {
        SessionRow(id: id, name: id, aux: id, lamp: lamp,
                   read: lamp == .ready ? .unread : .none, hasRecordedTurn: true,
                   lastActivity: seconds.map { Date(timeIntervalSince1970: $0) })
    }

    private func book(_ folders: [(String, [String])], collapsed: Set<String> = [], pinned: Bool = true) -> ProjectBook {
        var book = ProjectBook()
        for (name, ids) in folders {
            book.create(name: name, with: ids, id: name.lowercased())
            book.setPinned(name.lowercased(), pinned)
            if collapsed.contains(name) { book.setCollapsed(name.lowercased(), true) }
        }
        return book
    }

    private func shape(_ lines: [ProjectLayout.Line]) -> [String] {
        lines.map { line in
            switch line {
            case let .header(folder, lamp, hollow, lit, _):
                return "[\(folder.name)\(lamp.map { " \(hollow ? "heard-" : "")\($0.trackName) \(lit)" } ?? "")]"
            case let .row(row, folder): return folder == nil ? row.id : "  " + row.id
            }
        }
    }

    // MARK: - Rules 1 and 2: folders on top, lamps inside

    // MARK: A continued agent starts in its source's folder (12 Nov 2026)

    func testAContinuedAgentJoinsItsSourcesFolder() {
        var book = ProjectBook()
        let folder = book.create(name: "Kopi", with: ["a", "b"])
        XCTAssertEqual(book.follow("clone", source: "a"), folder)
        XCTAssertEqual(book.folder(of: "clone")?.id, folder)
        XCTAssertEqual(book.memberCount(of: folder), 3)
    }

    func testAContinuedAgentStaysLooseWhenItsSourceIsLoose() {
        var book = ProjectBook()
        book.create(name: "Kopi", with: ["a", "b"])
        XCTAssertNil(book.follow("clone", source: "loose"))
        XCTAssertNil(book.folder(of: "clone"))
    }

    func testAContinuedAgentTheUserAlreadyFiledIsNotMoved() {
        var book = ProjectBook()
        let kopi = book.create(name: "Kopi", with: ["a", "b"])
        let mirai = book.create(name: "Mirai", with: ["c", "clone"])
        XCTAssertNil(book.follow("clone", source: "a"))
        XCTAssertEqual(book.folder(of: "clone")?.id, mirai)
        XCTAssertEqual(book.memberCount(of: kopi), 2)
    }

    func testFollowingFindsASourceFiledUnderItsOrigin() {
        var book = ProjectBook()
        let origin: (String) -> String = { $0 == "a-continued" ? "a" : $0 }
        let folder = book.create(name: "Kopi", with: ["a", "b"])
        XCTAssertEqual(book.follow("clone", source: "a-continued", origin: origin), folder)
    }

    func testPinnedFoldersSitAboveLooseRows() {
        let shown = SessionRow.quietRowsLast([row("loose1", .ready, at: 50), row("m1", .working, at: 10),
                                              row("loose2", .working, at: 40)])
        let lines = ProjectLayout.lines(shown, book: book([("Mirai", ["m1"])]))
        XCTAssertEqual(shape(lines), ["[Mirai]", "  m1", "loose1", "loose2"])
    }

    func testFolderMembersUseActivityRegardlessOfLamp() {
        let shown = SessionRow.quietRowsLast([row("a", .working, at: 90), row("b", .ready, at: 20),
                                              row("c", .ready, at: 30), row("x", .ready, at: 10)])
        let lines = ProjectLayout.lines(shown, book: book([("Kopi", ["a", "b", "c"])]))
        XCTAssertEqual(shape(lines), ["[Kopi]", "  a", "  c", "  b", "x"])
    }

    func testHearingARowStillDoesNotMoveItInsideAFolder() {
        let shown = [SessionRow(id: "read", name: "", aux: "", lamp: .ready, read: .opened, hasRecordedTurn: true),
                     SessionRow(id: "unread", name: "", aux: "", lamp: .ready, read: .unread, hasRecordedTurn: true)]
        let lines = ProjectLayout.lines(shown, book: book([("F", ["read", "unread"])]))
        XCTAssertEqual(lines.compactMap(\.row?.id), ["read", "unread"])
    }

    // MARK: - Rule 3: folder order is the user's, and sticky

    func testALitLampNeverMovesAFolder() {
        let order = book([("First", ["q"]), ("Second", ["s"])])
        let secondAsks = SessionRow.quietRowsLast([row("q", .working, at: 5), row("s", .ready, at: 9)])
        XCTAssertEqual(ProjectLayout.lines(secondAsks, book: order).compactMap(\.folder?.name),
                       ["First", "Second"])
        let amber = SessionRow.quietRowsLast([row("q", .running), row("s", .fault, at: 9)])
        XCTAssertEqual(ProjectLayout.lines(amber, book: order).compactMap(\.folder?.name),
                       ["First", "Second"])
    }

    func testADraggedFolderStaysWhereItWasPut() {
        var b = book([("First", ["q"]), ("Second", ["s"])])
        b.move("second", to: "first", after: false)
        let firstAsks = SessionRow.quietRowsLast([row("q", .ready, at: 9), row("s", .working, at: 5)])
        XCTAssertEqual(ProjectLayout.lines(firstAsks, book: b).compactMap(\.folder?.name),
                       ["Second", "First"])
    }

    func testDraggingAHeaderSetsTheOrder() {
        var b = book([("First", ["q"]), ("Second", ["s"]), ("Third", ["t"])])
        b.move("third", to: "first", after: false)
        XCTAssertEqual(b.folders.map(\.name), ["Third", "First", "Second"])
        b.move("third", to: "second", after: true)
        XCTAssertEqual(b.folders.map(\.name), ["First", "Second", "Third"])
    }

    // MARK: - Folders come first in the one list (ruled 2 Oct 2026 as pins; ruling 6, 30 Nov 2026)

    // Ruling 6, 30 Nov 2026: loose rows left the grid when it was full. No
    // row leaves now. The loose rows are last, so they are the ones below
    // the fold.
    func testLooseRowsSitBelowEveryFolderRowAndNoneLeaves() {
        let b = book([("A", ["a1", "a2"]), ("B", ["b1"])])
        // Loose rows are the newest, so a recency order would put them first.
        let rows = SessionRow.quietRowsLast([row("l1", .ready, at: 99), row("l2", .ready, at: 98),
                                             row("a1", .ready, at: 10), row("a2", .working, at: 9),
                                             row("b1", .ready, at: 8)])
        XCTAssertEqual(ProjectLayout.gridRows(rows, book: b).map(\.id),
                       ["a1", "a2", "b1", "l1", "l2"])
    }

    // Ruling 6, 30 Nov 2026: the lowest folder lost its rows first when slots
    // ran out. Every row whose lamp is on is in the list however many there
    // are: folders in the user's order, each in its own lamp order.
    func testNoFolderLosesARowHoweverManyLampsAreOn() {
        let top = (0..<20).map { "t\($0)" }, low = (0..<20).map { "w\($0)" }
        let loose = (0..<20).map { "l\($0)" }
        let b = book([("Top", top), ("Low", low)])
        // Scrambled across the groups, and the low folder and the loose rows
        // are the newest.
        var input: [SessionRow] = []
        for n in 0..<20 {
            input.append(row(loose[n], n % 2 == 0 ? .ready : .working, at: 3_000 - Double(n)))
            input.append(row(low[n], n % 2 == 0 ? .working : .fault, at: 2_000 - Double(n)))
            input.append(row(top[n], n % 3 == 0 ? .running : .ready, at: 1_000 - Double(n)))
        }
        let rows = SessionRow.quietRowsLast(input)
        let drawn = ProjectLayout.gridRows(rows, book: b).map(\.id)
        XCTAssertEqual(drawn.count, 60, "sixty lamps on are sixty rows")
        XCTAssertEqual(Set(drawn), Set(top + low + loose))
        func lampOrder(_ ids: [String]) -> [String] { ProjectLayout.recent(rows).map(\.id).filter { ids.contains($0) } }
        XCTAssertEqual(drawn, lampOrder(top) + lampOrder(low) + lampOrder(loose),
                       "the top folder, then the low one, then the loose rows, each in lamp order")
    }

    // Ruling 6, 30 Nov 2026: the grid was for lit lamps, and a folder pinned
    // among them. It is for lamps that are on, and a folder never brings a
    // row whose lamp is off in among them.
    func testAFolderNeverPutsARowWhoseLampIsOffAmongTheLampsThatAreOn() {
        let b = book([("F", ["filed", "on"])])
        let rows = SessionRow.quietRowsLast([row("lit", .ready, at: 5), row("on", .working, at: 4),
                                             row("filed", .ready, at: 9).switchedOffCopy()])
        XCTAssertEqual(ProjectLayout.gridRows(rows, book: b).map(\.id), ["on", "lit"])
        XCTAssertEqual(SessionRow.offRows(rows).map(\.id), ["filed"],
                       "the filed row is in the one list, below the lamps that are on")
    }

    func testWithNoFoldersTheRowsAreExactlyTheLampsThatAreOn() {
        let rows = SessionRow.quietRowsLast([row("a", .ready, at: 3), row("b", .working, at: 2),
                                             row("c", .running), row("d", .ready, at: 9).switchedOffCopy()])
        XCTAssertEqual(ProjectLayout.gridRows(rows, book: .empty).map(\.id),
                       SessionRow.onRows(rows).map(\.id))
        XCTAssertEqual(ProjectLayout.gridRows(rows, book: .empty).map(\.id), ["a", "b", "c"])
    }

    // MARK: - After a restart nothing leaves the list (ruling 7, 30 Nov 2026)

    // Ruling 7, 30 Nov 2026: after a restart the newest agents took the slots
    // and nothing quiet over seven days was drawn. No age takes a row out of
    // the list, and a folder keeps its place whatever the age of its rows.
    func testNoAgeTakesARowOutOfTheListAndAFolderKeepsItsPlace() {
        // The measured case: the top folder holds agents from weeks ago, and
        // this morning's agents are loose.
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        func aged(_ id: String, daysAgo: Double) -> SessionRow {
            SessionRow(id: id, name: id, aux: "", lamp: .ready,
                       lastActivity: now.addingTimeInterval(-daysAgo * 86_400))
        }
        let b = book([("Old", ["o1", "o2"])])
        let rows = [aged("o1", daysAgo: 40), aged("o2", daysAgo: 3),
                    aged("today", daysAgo: 0.1), aged("yesterday", daysAgo: 1),
                    aged("lastMonth", daysAgo: 30)]
        XCTAssertEqual(ProjectLayout.gridRows(rows, book: b).map(\.id),
                       ["o2", "o1", "today", "yesterday", "lastMonth"],
                       "every lamp that is on, the folder first, and forty days is no reason to leave")
        // The same agents with their lamps off: newest first, and all five.
        XCTAssertEqual(ProjectLayout.gridRows(rows.map { $0.switchedOffCopy() }, book: b).map(\.id), [])
        XCTAssertEqual(SessionRow.offRows(rows.map { $0.switchedOffCopy() }).map(\.id),
                       ["today", "yesterday", "o2", "lastMonth", "o1"],
                       "the rows whose lamp is off stay flat (rule 8), and none is too old to list")
    }

    func testARowThatCannotSayWhenKeepsItsPlaceAfterTheDatedOnes() {
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        let rows = [row("unknown", .running).switchedOffCopy(),
                    SessionRow(id: "dated", name: "dated", aux: "", lamp: .running, switchedOff: true,
                               lastActivity: now.addingTimeInterval(-60))]
        XCTAssertEqual(SessionRow.offRows(rows).map(\.id), ["dated", "unknown"])
    }

    // Ruling 6, 30 Nov 2026: the folder's row took the one slot. The order is
    // what remains of the pin: the folder's row first, the newer loose row
    // below it, and both are in the list.
    func testFoldersStillComeFirstAmongAgentsThatAreDoingSomething() {
        let b = book([("F", ["f"])])
        let rows = SessionRow.quietRowsLast([row("loose", .ready, at: 99), row("f", .ready, at: 1)])
        XCTAssertEqual(ProjectLayout.gridRows(rows, book: b).map(\.id),
                       ["f", "loose"], "the 2 Oct ruling stands as an order")
    }

    func testAContinuationIsOrderedWithItsOriginsFolder() {
        let origin: (String) -> String = { $0 == "continued" ? "first" : $0 }
        let b = book([("Mirai", ["first"])])
        let rows = SessionRow.quietRowsLast([row("loose", .ready, at: 99), row("continued", .ready, at: 1)])
        XCTAssertEqual(ProjectLayout.gridRows(rows, book: b, origin: origin).map(\.id),
                       ["continued", "loose"])
    }

    // MARK: - Rule 4: collapsed is one lamp and a count

    func testCollapsedFolderShowsItsMostUrgentLampAndLitCount() {
        let b = book([("TB", ["w", "g", "i"])], collapsed: ["TB"])
        let shown = SessionRow.quietRowsLast([row("w", .working, at: 50), row("g", .ready, at: 10),
                                              row("i", .running)])
        XCTAssertEqual(shape(ProjectLayout.lines(shown, book: b)), ["[TB ready 2]"])
    }

    func testCollapsedFolderWithOnlyBlueWearsBlue() {
        let b = book([("TB", ["w"])], collapsed: ["TB"])
        XCTAssertEqual(shape(ProjectLayout.lines([row("w", .working, at: 1)], book: b)), ["[TB working 1]"])
    }

    // 1 Oct 2026: a collapsed folder of heard greens showed a solid green.
    func testCollapsedFolderIsSolidOnlyWhenAMemberIsSolid() {
        let b = book([("Apartment", ["a", "b"])], collapsed: ["Apartment"])
        func ready(_ id: String, _ read: ReadState) -> SessionRow {
            SessionRow(id: id, name: id, aux: id, lamp: .ready, read: read, hasRecordedTurn: true)
        }
        XCTAssertEqual(shape(ProjectLayout.lines([ready("a", .opened), ready("b", .opened)], book: b)),
                       ["[Apartment heard-ready 2]"])
        XCTAssertEqual(shape(ProjectLayout.lines([ready("a", .opened), ready("b", .unread)], book: b)),
                       ["[Apartment ready 2]"])
        // Blue carries no read state, on the row or the header.
        let blue = SessionRow(id: "a", name: "a", aux: "a", lamp: .working, read: .opened, hasRecordedTurn: true)
        XCTAssertEqual(shape(ProjectLayout.lines([blue], book: b)), ["[Apartment working 1]"])
    }

    func testAnOpenHeaderWearsNoLamp() {
        let lines = ProjectLayout.lines([row("g", .ready, at: 1)], book: book([("F", ["g"])]))
        guard case let .header(_, lamp, _, _, _) = lines[0] else { return XCTFail("no header") }
        XCTAssertNil(lamp)
    }

    // MARK: - Rule 5: hide and wait

    // Ruling 6, 30 Nov 2026: a folder of only dead agents sank below every
    // folder with a live one (5 Oct 2026). No row is dead now, so no folder
    // sinks: every folder keeps the place the user gave it (rule 3), whatever
    // lamps its rows wear and whether they are on or off.
    func testAFolderKeepsItsPlaceWhateverItsRowsLampsAre() {
        let b = book([("Catbot", ["filed"]), ("Idle", ["i"]), ("Kopi", ["k"]), ("Old", ["f2"])])
        let rows = [row("filed", .ready, at: 1).switchedOffCopy(), row("i", .running, at: 2),
                    row("k", .ready, at: 3), row("f2", .fault, at: 4).switchedOffCopy()]
        XCTAssertEqual(shape(ProjectLayout.lines(rows, book: b)),
                       ["[Catbot]", "  filed", "[Idle]", "  i", "[Kopi]", "  k", "[Old]", "  f2"])
        XCTAssertEqual(ProjectLayout.arrange(rows, book: b).folders.map(\.folder.name),
                       ["Catbot", "Idle", "Kopi", "Old"])
    }


    func testAFolderWithNothingOnTheGridIsNotDrawnButSurvives() {
        let b = book([("Kopi", ["gone"])])
        XCTAssertEqual(shape(ProjectLayout.lines([row("x", .ready, at: 1)], book: b)), ["x"])
        XCTAssertNotNil(b.folder(id: "kopi"))
    }

    // Ruling 6, 30 Nov 2026: this was a revived agent. There is no revive:
    // an agent whose lamp turns on again lands back in its folder.
    func testAnAgentWhoseLampTurnsOnAgainLandsBackInItsFolder() {
        let b = book([("Kopi", ["k"])])
        let off = [row("k", .ready, at: 1).switchedOffCopy()]
        XCTAssertEqual(shape(ProjectLayout.lines(ProjectLayout.gridRows(off, book: b), book: b)), [],
                       "with its lamp off the folder has nothing among the lamps that are on")
        let on = [row("k", .ready, at: 1)]
        XCTAssertEqual(shape(ProjectLayout.lines(ProjectLayout.gridRows(on, book: b), book: b)),
                       ["[Kopi]", "  k"])
    }

    func testMembershipFollowsAContinuationToItsOrigin() {
        var b = ProjectBook()
        let origin: (String) -> String = { $0 == "continued" ? "first" : $0 }
        b.create(name: "Mirai", with: ["first"], id: "m")
        XCTAssertEqual(b.folder(of: "continued", origin: origin)?.name, "Mirai")
    }

    func testDraggingTheLastAgentOutDeletesTheFolder() {
        var b = book([("Pair", ["a", "b"])])
        XCTAssertNil(b.leave("a"))
        XCTAssertNotNil(b.folder(id: "pair"))
        XCTAssertEqual(b.leave("b")?.name, "Pair")
        XCTAssertNil(b.folder(id: "pair"))
    }

    func testMovingTheLastAgentToAnotherFolderDeletesTheOldOne() {
        var b = book([("Old", ["a"]), ("New", ["n"])])
        b.join("a", folder: "new")
        XCTAssertNil(b.folder(id: "old"))
        XCTAssertEqual(b.folder(of: "a")?.name, "New")
    }

    func testDeletingAFolderLeavesItsAgentsLoose() {
        var b = book([("F", ["a", "b"])])
        b.delete("f")
        XCTAssertTrue(b.members.isEmpty)
        XCTAssertTrue(b.folders.isEmpty)
    }

    // MARK: - Identity and persistence

    func testRekeyFollowsAForkAndARecordedDestinationWins() {
        var b = book([("A", ["old"]), ("B", ["new"])])
        XCTAssertTrue(b.rekey(from: "old", to: "new"))
        XCTAssertEqual(b.folder(of: "new")?.name, "B")
        var c = book([("A", ["old"])])
        c.rekey(from: "old", to: "fork")
        XCTAssertEqual(c.folder(of: "fork")?.name, "A")
        XCTAssertNil(c.members["old"])
    }

    func testStoreRoundTripsThroughDisk() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("projects-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("projects.json")
        let store = ProjectStore(url: url)
        let id = store.update { $0.create(name: "Mirai", with: ["a", "b"]) }
        store.update { $0.setCollapsed(id, true); $0.rename(id, to: "Mirai BFCM") }
        let reread = ProjectStore(url: url).current
        XCTAssertEqual(reread.folder(of: "b")?.name, "Mirai BFCM")
        XCTAssertEqual(reread.folder(id: id)?.collapsed, true)
        XCTAssertEqual(reread.names, ["Mirai BFCM"])
    }

    func testAMissingOrCorruptFileIsAnEmptyBook() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID()).json")
        XCTAssertEqual(ProjectStore.load(from: url), .empty)
        try Data("{not json".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(ProjectStore.load(from: url), .empty)
    }

    func testTheSharedStoreIsNotWhatTestsWrite() {
        // A fixture must never land in the user's real projects.json (the
        // class of bug in "swift test wrote real hubs").
        XCTAssertNotEqual(ProjectStore(url: URL(fileURLWithPath: "/tmp/x.json")).url, ProjectStore.url)
    }

    // MARK: - Activity and explicit pins (11 Dec 2026)

    func testFoldersAndLooseAgentsShareRecentActivityOrder() {
        let b = book([("Old", ["old"]), ("New", ["new", "older"])], pinned: false)
        let rows = [row("old", .ready, at: 10), row("new", .working, at: 90),
                    row("older", .ready, at: 2), row("loose", .ready, at: 50)]
        XCTAssertEqual(shape(ProjectLayout.lines(rows, book: b)),
                       ["[New]", "  new", "  older", "loose", "[Old]", "  old"])
        XCTAssertEqual(ProjectLayout.gridRows(rows, book: b).map(\.id),
                       ["new", "older", "loose", "old"])
    }

    func testActivityMovesAnUnpinnedFolderButNeverAPin() {
        var b = book([("A", ["a"]), ("B", ["b"]), ("C", ["c"])], pinned: false)
        b.setPinned("b", true)
        b.setPinned("a", true)
        func order(_ at: Double) -> [String] {
            ProjectLayout.lines([row("a", .ready, at: 1), row("b", .working, at: 2),
                                 row("c", .ready, at: at), row("loose", .working, at: 50)], book: b)
                .compactMap { $0.folder?.name ?? ($0.row?.id == "loose" ? "loose" : nil) }
        }
        XCTAssertEqual(order(10), ["B", "A", "loose", "C"])
        XCTAssertEqual(order(100), ["B", "A", "C", "loose"])
        b.move("a", to: "b", after: false)
        XCTAssertEqual(order(200), ["A", "B", "C", "loose"])
        b.move("c", to: "a", after: false)
        XCTAssertEqual(order(200), ["A", "B", "C", "loose"], "an unpinned folder cannot acquire a manual position")
    }

    func testUnpinningReturnsToActivityOrderAndRepinningAppends() {
        var b = book([("A", ["a"]), ("B", ["b"])])
        b.setPinned("a", false)
        XCTAssertEqual(ProjectLayout.gridRows([row("a", .ready, at: 100), row("b", .ready, at: 1)], book: b).map(\.id), ["b", "a"])
        b.setPinned("a", true)
        XCTAssertEqual(b.folders.filter(\.pinned).map(\.id), ["b", "a"])
        b.setPinned("b", true)
        XCTAssertEqual(b.folders.filter(\.pinned).map(\.id), ["b", "a"], "pinning twice never reorders")
    }

    func testOldStoreMigratesWithoutLosingMembershipAndPinsRoundTrip() throws {
        let json = #"{"folders":[{"id":"a","name":"A","collapsed":true}],"members":{"one":"a"},"names":["A"]}"#
        var b = try JSONDecoder().decode(ProjectBook.self, from: Data(json.utf8))
        XCTAssertEqual(b.folder(of: "one")?.pinned, false)
        XCTAssertEqual(b.folder(id: "a")?.collapsed, true)
        b.setPinned("a", true)
        XCTAssertEqual(try JSONDecoder().decode(ProjectBook.self, from: JSONEncoder().encode(b)), b)
    }

    func testRegroupingTwoAgentsRemovesTheirEmptySourcesAndCreatesNoPins() {
        var b = book([("A", ["a"]), ("B", ["b", "c"])])
        b.create(name: "Pair", with: ["a", "b"], id: "pair")
        XCTAssertNil(b.folder(id: "a"))
        XCTAssertEqual(b.memberCount(of: "b"), 1)
        XCTAssertEqual(b.memberCount(of: "pair"), 2)
        XCTAssertEqual(b.folder(id: "pair")?.pinned, false)
    }

    func testLeavingARecentFolderUsesTheAgentsOwnTime() {
        var b = book([("F", ["new", "old"])], pinned: false)
        b.leave("old")
        XCTAssertEqual(ProjectLayout.gridRows([row("new", .working, at: 100), row("old", .ready, at: 1),
                                              row("middle", .ready, at: 50)], book: b).map(\.id),
                       ["new", "middle", "old"])
    }

    // MARK: - Namer

    func testNamerReplyIsCleanedOfQuotesAndLabels() {
        XCTAssertEqual(ProjectNamer.clean("\"Mirai\"\n"), "Mirai")
        XCTAssertEqual(ProjectNamer.clean("Name: U Vape Checkout."), "U Vape Checkout")
        XCTAssertEqual(ProjectNamer.clean("Agent Naming"), "Agent Naming")
    }

    func testNamerRefusesGenericNames() {
        XCTAssertNil(ProjectNamer.clean("Misc"))
        XCTAssertNil(ProjectNamer.clean("  "))
        XCTAssertNil(ProjectNamer.clean("Miscellaneous"))
    }

    /// The three replies that became folders on Robert's Mac, verbatim from
    /// model-calls.jsonl. Each was cut to its first two words and kept.
    func testNamerRefusesAReplyThatIsNotANameRatherThanCuttingItDown() {
        XCTAssertNil(ProjectNamer.clean(
            "These sessions don't fit your existing folders. Based on the content:\n\n"
            + "- Session A (Mirai Clinical meeting) → **Mirai Clinical**\n"
            + "- Session B (Shared expenses/utilities) → **Household**"))
        XCTAssertNil(ProjectNamer.clean("Session A: Puerto Rico\nSession B: Tranquility Base"))
        XCTAssertNil(ProjectNamer.clean("These sessions do not share a project"))
        XCTAssertNil(ProjectNamer.clean("Session A: Puerto Rico"))
    }

    func testNamerRefusesANameAnotherFolderWears() {
        XCTAssertNil(ProjectNamer.clean("Tranquility Base", taken: ["Tranquility Base", "Mirai"]))
        XCTAssertNil(ProjectNamer.clean("tranquility-base", taken: ["Tranquility Base"]))
        XCTAssertEqual(ProjectNamer.clean("Agent Naming", taken: ["Tranquility Base"]), "Agent Naming")
    }

    func testFallbackNeverRepeatsATakenName() {
        let agents = [ProjectNamer.Agent(title: "Rename from the grid", folder: "tranquility-base"),
                      ProjectNamer.Agent(title: "Folder namer", folder: "tranquility-base")]
        XCTAssertEqual(ProjectNamer.fallback(agents, taken: []), "Tranquility Base")
        XCTAssertEqual(ProjectNamer.fallback(agents, taken: ["Tranquility Base"]), "Tranquility Base 2")
        XCTAssertEqual(ProjectNamer.fallback(agents, taken: ["Tranquility Base", "tranquility base 2"]),
                       "Tranquility Base 3")
    }

    func testFallbackPrefersTheSharedDirectory() {
        let agents = [ProjectNamer.Agent(title: "Flows for BFCM", folder: "mirai-klaviyo"),
                      ProjectNamer.Agent(title: "Segment audit", folder: "mirai-klaviyo")]
        XCTAssertEqual(ProjectNamer.fallback(agents), "Mirai Klaviyo")
    }

    func testFallbackUsesASharedTitleWord() {
        let agents = [ProjectNamer.Agent(title: "Kopi hero generator defects", folder: nil),
                      ProjectNamer.Agent(title: "Fill the Kopi calendar", folder: "other")]
        XCTAssertEqual(ProjectNamer.fallback(agents), "Kopi")
    }

    func testFallbackKeepsASharedOpeningIncludingOneLetterWords() {
        let agents = [ProjectNamer.Agent(title: "U Vape checkout flow", folder: nil),
                      ProjectNamer.Agent(title: "U Vape newsletter drafts", folder: nil)]
        XCTAssertEqual(ProjectNamer.fallback(agents), "U Vape")
    }

    func testFallbackKeepsTheUsersCapitals() {
        let agents = [ProjectNamer.Agent(title: "BlankShirts order sync", folder: nil),
                      ProjectNamer.Agent(title: "Weekly report", folder: nil)]
        XCTAssertEqual(ProjectNamer.fallback(agents), "BlankShirts")
    }

    func testPromptSaysWhatIsTakenAndWhatEachAgentIsFor() {
        let text = ProjectNamer.prompt(
            [.init(title: "Flows for BFCM", folder: "mirai", goal: "We are forking the flows for the sale."),
             .init(title: "Segment audit", folder: nil)],
            taken: ["Mirai", "Kopi"])
        XCTAssertTrue(text.contains("Folder names already taken: Mirai, Kopi."))
        XCTAssertTrue(text.contains("Session A: Flows for BFCM  (directory: mirai)"))
        XCTAssertTrue(text.contains("It is working on: We are forking the flows for the sale."))
        XCTAssertTrue(text.contains("Session B: Segment audit"))
        // The old instruction, which pulled answers toward names that did not fit.
        XCTAssertFalse(ProjectNamer.system.lowercased().contains("reply with exactly that name"))
    }
}
