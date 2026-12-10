import XCTest
@testable import TranquilityCore

/// What the grid ACTUALLY draws, from this machine's real config, real
/// credentials and real servers, through the same band the app calls.
///
/// Guarded on TB_LIVE_GRID so it is inert in CI, which has none of the three.
final class LiveGridProbe: XCTestCase {

    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["TB_LIVE_GRID"] == nil,
                      "set TB_LIVE_GRID=1")
    }

    func testTheRowsTheGridWouldDraw() async throws {
        // Exactly what the app builds at launch.
        let registry = AgentProviders.registry()
        let configured = registry.configured()
        print("LIVE providers: \(configured.map(\.id).joined(separator: ", "))")

        let poller = AgentPoller(registry: registry)
        poller.trace = { print("LIVE trace: \($0)") }
        poller.start()
        defer { poller.stop() }

        // Let the seed and the first poll land.
        for _ in 0..<60 where poller.snapshot.agents.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 2_500_000_000)

        let snapshot = poller.snapshot
        print("LIVE snapshot: \(snapshot.agents.count) agent(s), "
            + "\(snapshot.requests.count) pending, "
            + "unreachable: \(snapshot.unreachable.keys.sorted())")

        // THE REAL LOCAL ROWS TOO. The first version of this probe passed
        // empty arrays here, so the only rows were remote and it "showed" four
        // scratch sessions filling the panel. That was a fixture describing
        // itself, not the grid: the real panel carries about twenty local
        // agents and the remote ones sort beneath them.
        let store = try QueueStore()
        let waiting = (try? store.waitingSessions()) ?? []
        let known = (try? store.allKnownSessions()) ?? []
        let discovered = SessionDiscovery.discoverIfScanned()?.sessions ?? []
        let live = Dictionary((ClaudeAgentsCLI().sessions() ?? []).map { ($0.sessionId, $0) },
                              uniquingKeysWith: { a, _ in a })
        print("LIVE local: \(waiting.count) waiting, \(known.count) known, "
            + "\(discovered.count) discovered, \(live.count) live")

        let verdict = GridAssembler.rows(GridAssembler.RowInputs(
            waiting: waiting, known: known, discovered: discovered,
            liveById: live, boundaries: (try? store.latestTurnBoundaries()) ?? [:],
            switchedOff: LampSwitch.load(), switchedOn: LampSwitch.loadOn(),
            evidence: { _, _ in nil }, isHeadless: { _ in false },
            family: { [$0] }, supersedesWaiting: { _, _ in false },
            isInFlight: { _ in false },
            recordedTurns: (try? store.sessionsWithARecordedTurn()) ?? [],
            remote: .init(agents: snapshot.agents, requests: snapshot.requests,
                          unread: [], unreachable: snapshot.unreachable)))

        print("LIVE grid: \(verdict.rows.count) row(s)")
        for row in verdict.rows.prefix(30) {
            print("  \(String(describing: row.lamp).padding(toLength: 9, withPad: " ", startingAt: 0))"
                + "\(row.name.prefix(44).padding(toLength: 46, withPad: " ", startingAt: 0))"
                + "\(row.aux.prefix(40))")
        }

        // Who still wears the retired quiet lamp?
        for row in verdict.rows where row.lamp == .running {
            print("LIVE quiet lamp still worn by: \(row.name.prefix(40)) "
                + "harness=\(row.harness ?? "nil") aux=\(row.aux.prefix(30))")
        }
        // ORDERING: what the panel would show if lit rows sorted live-first,
        // then newest-first, instead of by band order.
        let liveOrRemote = Set(live.keys).union(snapshot.agents.map(\.id))
        let lit = verdict.rows.filter { $0.lamp.isLit && !$0.switchedOff }
        print("LIVE lit rows: \(lit.count); lit AND live: "
            + "\(lit.filter { liveOrRemote.contains($0.id) }.count)")
        let reordered = lit.sorted {
            let a = liveOrRemote.contains($0.id), b = liveOrRemote.contains($1.id)
            return a == b ? false : a
        }
        let wouldShow = Array(reordered.prefix(12))
        let remoteSet = Set(snapshot.agents.map(\.id))
        print("LIVE under live-first ordering the panel would show "
            + "\(wouldShow.filter { remoteSet.contains($0.id) }.count) remote of 12:")
        for row in wouldShow {
            print("    \(remoteSet.contains(row.id) ? "REMOTE" : "local ") \(row.name.prefix(42))")
        }

        // Are the green rows actually ALIVE? The ruling says a killed agent
        // is grey, so a green row whose process is gone is a lie.
        let liveIDs = Set(live.keys)
        let greenRows = verdict.rows.filter { $0.lamp == .ready }
        let greenLive = greenRows.filter { liveIDs.contains($0.id) }.count
        print("LIVE green rows: \(greenRows.count), of which alive: \(greenLive), "
            + "dead-or-unknown: \(greenRows.count - greenLive)")
        // The one list (ruling 6, 30 Nov 2026): the rows whose lamp is on,
        // then the rows whose lamp is off, and a window onto its top.
        let list = SessionRow.onRows(verdict.rows) + SessionRow.offRows(verdict.rows)
        let window = SessionRow.windowSlots(verdict.rows, capacity: 12, floor: 4)
        print("LIVE the window's \(window) row(s) by panel order, with liveness:")
        for row in list.prefix(window) {
            print("    \(liveIDs.contains(row.id) ? "ALIVE" : "gone ") "
                + "\(String(describing: row.lamp).padding(toLength: 8, withPad: " ", startingAt: 0))"
                + "\(row.name.prefix(40))")
        }

        // The lamp histogram: what the three-lamp ruling (14 Sep) costs.
        var hist: [String: Int] = [:]
        for row in verdict.rows { hist[String(describing: row.lamp), default: 0] += 1 }
        print("LIVE lamps: " + hist.sorted { $0.value > $1.value }
            .map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        print("LIVE lit rows: \(verdict.rows.filter { $0.lamp.isLit && !$0.switchedOff }.count)")
        let on = SessionRow.onRows(verdict.rows)
        let quiet = on.filter { $0.lamp == .running }.count
        let green = on.filter { $0.lamp == .ready }.count
        let blue = on.filter { $0.lamp == .working }.count
        let amber = on.filter { $0.lamp == .fault }.count
        print("LIVE rows whose lamp is on: \(on.count); of those, "
            + "quiet=\(quiet) green=\(green) blue=\(blue) amber=\(amber); "
            + "rows whose lamp is off: \(SessionRow.offRows(verdict.rows).count)")

        let remoteIDs = Set(snapshot.agents.map(\.id))
        let remoteRows = verdict.rows.filter { remoteIDs.contains($0.id) }
        print("LIVE remote rows in the assembled grid: \(remoteRows.count) of \(verdict.rows.count)")

        // And what the PANEL shows before any scrolling: the window.
        let shown = Array(list.prefix(window))
        let remoteShown = shown.filter { remoteIDs.contains($0.id) }
        print("LIVE panel shows \(shown.count) of \(list.count) row(s) without scrolling, "
            + "of which \(remoteShown.count) are remote")
        for row in shown.prefix(14) {
            let tag = remoteIDs.contains(row.id) ? "REMOTE" : "local "
            print("  \(tag) \(String(describing: row.lamp).padding(toLength: 9, withPad: " ", startingAt: 0))\(row.name.prefix(46))")
        }
        if let at = verdict.rows.firstIndex(where: { $0.harness == "crobot" }) {
            let row = verdict.rows[at]
            let lit = verdict.rows.filter { $0.lamp.isLit && !$0.switchedOff }
            let litAt = lit.firstIndex(where: { $0.harness == "crobot" })
            print("LIVE crobot position: row \(at + 1) of \(verdict.rows.count), "
                + "lit rank \((litAt ?? -1) + 1) of \(lit.count), "
                + "lastActivity \(row.lastActivity.map { "\($0)" } ?? "nil")")
        } else {
            let remote = verdict.rows.filter { remoteIDs.contains($0.id) }
            var byHarness: [String: Int] = [:]
            for r in remote { byHarness[r.harness ?? "nil", default: 0] += 1 }
            print("LIVE remote rows by harness: \(byHarness)")
            print("LIVE snapshot providers: "
                + "\(Set(snapshot.agents.map(\.provider)).sorted())")
            for r in remote where r.harness == nil {
                let agent = snapshot.agents.first { $0.id == r.id }
                print("   nil-harness row \(r.id.prefix(10)) lamp=\(r.lamp) "
                    + "door=\(r.door) provider=\(agent?.provider ?? "?") "
                    + "name=\(r.name.prefix(38))")
                print("     in waiting=\(waiting.contains { $0.sessionId == r.id }) "
                    + "known=\(known.contains { $0.sessionId == r.id }) "
                    + "discovered=\(discovered.contains { $0.sessionId == r.id })")
            }
        }
        // BELOW THE FOLD = every row the window does not show until the user
        // scrolls. The Past Agents screen is gone (ruling 6). What is green there?
        let past = Array(list.dropFirst(window))
        let pastGreen = past.filter { (row: SessionRow) in row.lamp == .ready }
        print("LIVE below the fold: \(past.count), of which green: \(pastGreen.count)")
        var byHarness: [String: Int] = [:]
        for r in pastGreen { byHarness[r.harness ?? "nil", default: 0] += 1 }
        print("LIVE below-the-fold green by harness: \(byHarness)")
        for r in pastGreen.prefix(12) {
            print("   below-green \(String(describing: r.lamp).padding(toLength: 7, withPad: " ", startingAt: 0)) "
                + "\(r.harness ?? "nil")  door=\(r.door)  action=\(SessionRow.action(for: r))  "
                + "\(r.name.prefix(40))")
        }

        let crobot = verdict.rows.first { $0.harness == "crobot" }
        print("LIVE crobot row: \(crobot.map { "\($0.lamp) \($0.name.prefix(46))" } ?? "NOT IN THE GRID")")
    }

    /// The list this machine would draw straight after a restart: every
    /// transcript on disk, nothing running, the user's real folders and the
    /// user's real switch files. Prints the rule before 30 Nov 2026 (nothing
    /// quiet for more than 7 days held a place, `SessionRow.openFor`) beside
    /// the rule now (ruling 7: no age turns a lamp off).
    func testTheGridAfterARestart() throws {
        let now = Date()
        let found = SessionDiscovery.discover(window: 90 * 86_400, limit: 2_000, now: now, ttl: 0)
        // After a restart the registry answers "nobody", so every transcript
        // joins as gone.
        let gone = found.sessions.map { session in
            SessionDiscovery.Session(
                sessionId: session.sessionId, cwd: session.cwd,
                transcriptPath: session.transcriptPath, title: session.title,
                lastActivityAt: session.lastActivityAt, answered: session.answered,
                activity: session.activity, liveness: .gone,
                revivable: SessionDiscovery.landingDirectory(for: session.cwd) != nil,
                harness: session.harness)
        }
        let rows = GridAssembler.rows(GridAssembler.RowInputs(
            waiting: [], known: [], discovered: gone, liveById: [:], boundaries: [:],
            switchedOff: LampSwitch.load(), switchedOn: LampSwitch.loadOn(),
            evidence: { _, _ in nil }, isHeadless: { _ in false },
            family: { [$0] }, supersedesWaiting: { _, _ in false },
            isInFlight: { _ in false }, recordedTurns: [],
            livenessKnown: true, lampSince: LampSwitch.since())).rows
        let real = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VoiceDispatch/projects.json")
        let book = ProjectStore(url: real).current
        func days(_ row: SessionRow) -> String {
            String(format: "%.1f", now.timeIntervalSince(row.lastActivity ?? now) / 86_400)
        }
        func line(_ row: SessionRow) -> String {
            "\(row.aux) \(days(row))d \(book.folder(of: row.id)?.name ?? "-") | \(row.name.prefix(40))"
        }
        // The rows whose lamp is on, in the order the panel draws them, and
        // the rows whose lamp is off below them.
        let on = ProjectLayout.gridRows(rows, book: book)
        let off = SessionRow.offRows(rows)
        // The rule that left: a row quiet for more than 7 days held no place.
        let sevenDays = LampSwitch.openBeforeTheFirstDay
        let before = on.filter { now.timeIntervalSince($0.lastActivity ?? now) <= sevenDays }
        print("RESTART rows on disk: \(rows.count), folders: \(book.folders.count), "
            + "lamps on: \(on.count), lamps off: \(off.count), "
            + "window: \(SessionRow.windowSlots(rows, capacity: 20, floor: 8))")
        print("RESTART lamps on that the 7 days would have dropped: \(on.count - before.count)")
        for row in before.prefix(20) { print("RESTART before \(line(row))") }
        for row in on.prefix(40) { print("RESTART after  \(line(row))") }
        for row in off.prefix(8) { print("RESTART off    \(line(row))") }
        // Ruling 7: no row leaves the list, and no age decides which is on.
        XCTAssertEqual(on.count + off.count, rows.count)
        XCTAssertEqual(Set(on.map(\.id)), Set(SessionRow.onRows(rows).map(\.id)))
        XCTAssertEqual(Set((on + off).map(\.id)), Set(rows.map(\.id)))
    }

    /// Ruling 7, measured on this machine: the rows the grid draws now, beside
    /// the rows it would draw straight after a restart of the Mac (the same
    /// store and the same transcripts, and no process at all).
    ///
    /// Reads only. The first day is simulated in memory, exactly as the app
    /// records it, so the probe shows the grid as it will be on release day.
    func testARestartChangesNothing() throws {
        let now = Date()
        let store = try QueueStore()
        // The owed turns of sessions a person started, as `Coordinator.waiting`
        // picks them, WITHOUT its last filter: that one keeps only sessions
        // with a process, which is the dependency this probe measures.
        let owed = ((try? store.waitingSessions()) ?? [])
            .filter { !SessionDiscovery.isHeadless(transcriptPath: $0.transcriptPath) }
        let known = (try? store.allKnownSessions()) ?? []
        let discovered = SessionDiscovery.discover(now: now, ttl: 0).sessions
        let probe = ClaudeAgentsCLI().sessions()
        let liveList = (probe ?? []) + FileSessionOwnershipStore.shared.liveNonRegistrySessions(
            status: { _ in nil }, name: { _ in nil })
        let live = Dictionary(liveList.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        let boundaries = (try? store.latestTurnBoundaries()) ?? [:]
        let recorded = (try? store.sessionsWithARecordedTurn()) ?? []

        print("RULING7 owed turns: \(owed.count) from people's sessions, "
            + "\(owed.filter { live[$0.sessionId] != nil }.count) of them with a process")
        // What the app would have written down by now: the sessions whose
        // process says idle while the file says a turn is open.
        var seenIdle = TurnWitness.load()
        func inputs(live: [String: LiveSession], on: Set<String>, since: Date?,
                    waiting: [WaitingSession], discovered: [SessionDiscovery.Session])
            -> GridAssembler.RowInputs {
            GridAssembler.RowInputs(
                waiting: waiting, known: known, discovered: discovered, liveById: live,
                boundaries: boundaries, switchedOff: LampSwitch.load(), switchedOn: on,
                evidence: { SessionActivity.evidence(transcriptPath: $0, boundary: $1, now: now) },
                isHeadless: { SessionDiscovery.isHeadless(transcriptPath: $0) },
                family: { SessionLineage.family(of: $0) },
                supersedesWaiting: { _, _ in false }, isInFlight: { _ in false },
                recordedTurns: recorded, livenessKnown: probe != nil, lampSince: since,
                seenIdle: seenIdle)
        }
        // The first day, as the app records it: before it, only the owed
        // turns of agents with a process reach the grid.
        let withProcess = owed.filter { live[$0.sessionId] != nil }
        let before = GridAssembler.rows(inputs(live: live, on: LampSwitch.loadOn(), since: nil,
                                               waiting: withProcess, discovered: discovered)).rows
        let on = LampSwitch.firstDay(rows: before, live: Set(live.keys), now: now)
        print("RULING7 first day: \(on.count) of \(before.count) rows are on; "
            + "the on file held \(LampSwitch.loadOn().count) ids; \(live.count) processes")

        // From the first day on, as the app builds its inputs. The owed turns
        // follow the lamp (`Coordinator.waiting`), and the lit agents the
        // 30-day scan does not hold come from the archive walk.
        let off = LampSwitch.load()
        let owedLit = owed.filter {
            on.contains($0.sessionId)
                || Date(timeIntervalSince1970: Double($0.createdAtMs) / 1000) >= now
        }
        _ = SessionDiscovery.discoverArchive(now: now, ttl: 0)
        let have = Set(discovered.map(\.sessionId))
        let older = SessionDiscovery.archivedIfWalked(where: { found in
            !have.contains(found.sessionId) && !off.contains(found.sessionId)
                && (on.contains(found.sessionId) || found.lastActivityAt >= now)
        }, now: now)
        print("RULING7 owed turns of lit agents: \(owedLit.count); "
            + "lit agents older than the scan: \(older.count)")
        let all = discovered + older
        // After a restart the registry answers "nobody", so every Claude Code
        // transcript joins as gone. Codex has no registry and stays as it is.
        let afterRestart = all.map { found -> SessionDiscovery.Session in
            guard found.harness == ClaudeCodeAdapter().id else { return found }
            return SessionDiscovery.Session(
                sessionId: found.sessionId, cwd: found.cwd, transcriptPath: found.transcriptPath,
                title: found.title, lastActivityAt: found.lastActivityAt,
                answered: found.answered, activity: found.activity, liveness: .gone,
                revivable: SessionDiscovery.landingDirectory(for: found.cwd) != nil,
                harness: found.harness)
        }
        let first = GridAssembler.rows(inputs(live: live, on: on, since: now,
                                              waiting: owedLit, discovered: all))
        for id in first.sawIdle { seenIdle[id] = now }
        print("RULING7 seen idle with an open turn in the file: \(first.sawIdle.count)")
        let running = GridAssembler.rows(inputs(live: live, on: on, since: now,
                                                waiting: owedLit, discovered: all)).rows
        let restarted = GridAssembler.rows(inputs(live: [:], on: on, since: now,
                                                  waiting: owedLit, discovered: afterRestart)).rows
        func line(_ r: SessionRow) -> String {
            "\(SessionRow.shortId(r.id)) \(r.lamp) \(r.read) | \(r.aux.prefix(22)) | \(r.name.prefix(44))"
        }
        // The rows whose lamp is on, in the order given (ruling 6): what
        // the panel draws first, now and after the restart.
        let a = SessionRow.onRows(running), b = SessionRow.onRows(restarted)
        print("RULING7 lamps on now: \(a.count) of \(running.count) rows; "
            + "lamps on after a restart: \(b.count) of \(restarted.count) rows")
        let byId = Dictionary(b.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        var same = 0, changed = 0, missing = 0
        for row in a {
            guard let after = byId[row.id] else {
                missing += 1
                print("RULING7 MISSING after restart: \(line(row))")
                continue
            }
            if after == row { same += 1; continue }
            changed += 1
            var fields: [String] = []
            if after.lamp != row.lamp { fields.append("lamp \(row.lamp)>\(after.lamp)") }
            if after.read != row.read { fields.append("read \(row.read)>\(after.read)") }
            if after.name != row.name { fields.append("name") }
            if after.aux != row.aux { fields.append("aux") }
            if after.detail != row.detail { fields.append("detail") }
            if after.harness != row.harness {
                fields.append("harness \(row.harness ?? "nil")>\(after.harness ?? "nil")")
            }
            if after.door != row.door { fields.append("door") }
            if SessionRow.action(for: after) != SessionRow.action(for: row) {
                fields.append("tap \(SessionRow.action(for: row))>\(SessionRow.action(for: after))")
            }
            if SessionRow.lampAction(for: after) != SessionRow.lampAction(for: row) {
                fields.append("lampClick")
            }
            if SessionRow.hasDoor(after) != SessionRow.hasDoor(row) { fields.append("hasDoor") }
            if after.hasRecordedTurn != row.hasRecordedTurn { fields.append("recordedTurn") }
            if after.lastActivity != row.lastActivity { fields.append("lastActivity") }
            if after.fault != row.fault { fields.append("fault") }
            print("RULING7 CHANGED \(line(row)) :: \(fields.joined(separator: ", "))")
        }
        let added = b.filter { row in !a.contains { $0.id == row.id } }
        for row in added { print("RULING7 ADDED after restart: \(line(row))") }
        print("RULING7 same \(same), changed \(changed), missing \(missing), added \(added.count)")
        print("RULING7 order kept: \(a.map(\.id) == b.map(\.id))")
        // The rest of the one list: the rows whose lamp is off, newest first,
        // and how much of the list the window shows.
        let offNow = SessionRow.offRows(running), offAfter = SessionRow.offRows(restarted)
        print("RULING7 lamps off now: \(offNow.count); after a restart: \(offAfter.count); "
            + "same rows in the same order: \(offNow == offAfter); "
            + "same ids in the same order: \(offNow.map(\.id) == offAfter.map(\.id))")
        let slotsNow = SessionRow.windowSlots(running, capacity: 20, floor: 8)
        let slotsAfter = SessionRow.windowSlots(restarted, capacity: 20, floor: 8)
        print("RULING7 window now: \(slotsNow) row(s); after a restart: \(slotsAfter)")
        let folders = ProjectStore(url: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VoiceDispatch/projects.json")).current
        print("RULING7 drawn order with folders kept: "
            + "\(ProjectLayout.gridRows(running, book: folders).map(\.id) == ProjectLayout.gridRows(restarted, book: folders).map(\.id))")
        for row in a.prefix(26) { print("RULING7 row \(line(row))") }
    }
}
