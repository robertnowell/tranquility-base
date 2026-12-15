import XCTest
@testable import TranquilityCore

final class AgentHandoffTests: XCTestCase {
    private let roster: [AgentRoster.Agent] = [
        .init(id: "claude-code", name: "Claude Code", glyph: "✳", standing: .ready),
        .init(id: "codex", name: "Codex", glyph: "◆", standing: .needsSetup(.install("Install Codex"))),
        .init(id: "crobot", name: "crobot", glyph: "◇", standing: .ready),
        .init(id: "opencode", name: "OpenCode", glyph: "○", standing: .ready),
    ]

    /// 15 Dec 2026: "That agent is no longer available to hand off", of an
    /// agent whose conversation and folder were both on disk. A handoff
    /// needs neither a process nor a sign-in from its source.
    func testAStoppedAgentIsStillASourceAndARunningOneAnswersFirst() {
        func stored(_ id: String, cwd: String?, harness: String) -> SessionDiscovery.Session {
            SessionDiscovery.Session(sessionId: id, cwd: cwd, transcriptPath: "/tmp/t.jsonl", title: nil,
                                     lastActivityAt: Date(), answered: false, activity: nil,
                                     liveness: .gone, revivable: true, harness: harness)
        }
        let running = LiveSession(pid: 1, sessionId: "live", cwd: "/tmp/live", status: "idle",
                                  name: nil, waitingFor: nil)
        let disk = ["live": stored("live", cwd: "/tmp/older", harness: "claude-code"),
                    "stopped": stored("stopped", cwd: "/tmp/stopped", harness: "codex")]
        func source(_ id: String) -> AgentHandoff.Source? {
            AgentHandoff.source(sessionId: id, running: { [running] }, onDisk: { disk[$0] })
        }
        XCTAssertEqual(source("stopped"), .init(harness: "codex", directory: "/tmp/stopped"),
                       "a stopped agent is read from disk")
        XCTAssertEqual(source("live"), .init(harness: "claude-code", directory: "/tmp/live"),
                       "a running agent's own record wins")
        XCTAssertNil(source("never"), "no conversation on disk is nothing to hand off")
    }

    func testEveryReadyAgentIsADestinationIncludingTheSourcesOwnKind() {
        let offered = AgentHandoff.destinations(ready: roster)
        XCTAssertEqual(offered.map(\.harness), ["claude-code", "crobot", "opencode"])
        XCTAssertEqual(offered.map(\.label), ["Claude Code", "crobot", "OpenCode"])
    }

    func testAnAgentThatCannotCarryTheFragmentIsNotOffered() {
        let offered = AgentHandoff.destinations(ready: roster, carriesFragment: { $0 != "crobot" })
        XCTAssertEqual(offered.map(\.harness), ["claude-code", "opencode"])
    }

    func testSourceLabelComesFromTheRoster() {
        XCTAssertEqual(AgentHandoff.sourceLabel(for: "opencode"), "OpenCode")
        XCTAssertEqual(AgentHandoff.sourceLabel(for: "codex"), "Codex")
        XCTAssertEqual(AgentHandoff.sourceLabel(for: "future-harness"), "future-harness")
    }

    func testFragmentPointsAtLogsAndOnlyValidatedReports() {
        let withoutReports = AgentHandoff.fragment(
            sourceName: "Search indexing",
            sourceHarness: CodexAdapter().id,
            sourceSessionId: "session-123",
            logLocation: "/logs/session-123.jsonl",
            reportsDirectory: nil)
        XCTAssertTrue(withoutReports.hasPrefix(
            "Please continue the work of \u{201C}Search indexing\u{201D} (Codex, session session-123)."))
        XCTAssertTrue(withoutReports.contains("/logs/session-123.jsonl"))
        XCTAssertFalse(withoutReports.contains("Recent reports"))
        XCTAssertFalse(withoutReports.contains("The work lives in"))
        XCTAssertTrue(withoutReports.contains("user's current instruction"))

        let withReports = AgentHandoff.fragment(
            sourceName: "Search indexing",
            sourceHarness: ClaudeCodeAdapter().id,
            sourceSessionId: "session-123",
            directory: "/work/search",
            logLocation: "/logs/session-123.jsonl",
            reportsDirectory: "/reports/session-123")
        XCTAssertTrue(withReports.contains("(Claude Code, session session-123)"))
        XCTAssertTrue(withReports.contains("The work lives in:\n/work/search"))
        XCTAssertTrue(withReports.contains(
            "Recent reports are available under:\n/reports/session-123"))
    }

    // MARK: - The conversation itself (14 Nov)

    func testTheSameHarnessOnTheSameStoreForksAndEverythingElsePastes() {
        let claude = ClaudeCodeAdapter()
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "claude-code", destination: claude, sourceSessionId: "abc",
                               sourceConfigDirectory: nil, destinationConfigDirectory: nil),
            .nativeFork(arguments: ["--resume", "abc", "--fork-session"]))
        // Another harness cannot be handed this one's history.
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "codex", destination: claude, sourceSessionId: "abc",
                               sourceConfigDirectory: nil, destinationConfigDirectory: nil),
            .pastedLog)
        // A saved account reads another store: the session is not in it.
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "claude-code", destination: claude, sourceSessionId: "abc",
                               sourceConfigDirectory: nil, destinationConfigDirectory: "/Users/x/.claude-work"),
            .pastedLog)
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "claude-code", destination: claude, sourceSessionId: "abc",
                               sourceConfigDirectory: "/Users/x/.claude-work/",
                               destinationConfigDirectory: "/Users/x/.claude-work"),
            .nativeFork(arguments: ["--resume", "abc", "--fork-session"]))
        // Codex has a fork command nobody has run under this app yet.
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "codex", destination: CodexAdapter(), sourceSessionId: "abc",
                               sourceConfigDirectory: nil, destinationConfigDirectory: nil),
            .pastedLog)
    }

    /// The case the first version missed, and the only one the app ever
    /// produced: every binding on the Mac it shipped to names the default
    /// store by path, and the default destination names no store at all.
    func testASourceBoundToTheDefaultStoreForksIntoTheDefaultDestination() {
        let claude = ClaudeCodeAdapter()
        let fork = AgentHandoff.Carry.nativeFork(arguments: ["--resume", "abc", "--fork-session"])
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "claude-code", destination: claude, sourceSessionId: "abc",
                               sourceConfigDirectory: "/Users/x/.claude", destinationConfigDirectory: nil,
                               defaultConfigDirectory: "/Users/x/.claude"),
            fork)
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "claude-code", destination: claude, sourceSessionId: "abc",
                               sourceConfigDirectory: nil, destinationConfigDirectory: "/Users/x/.claude/",
                               defaultConfigDirectory: "/Users/x/.claude"),
            fork)
        // The other side of the rule: a source in a saved account's store
        // does not fork into the default one, and the reverse.
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "claude-code", destination: claude, sourceSessionId: "abc",
                               sourceConfigDirectory: "/Users/x/.claude-work", destinationConfigDirectory: nil,
                               defaultConfigDirectory: "/Users/x/.claude"),
            .pastedLog)
        XCTAssertEqual(
            AgentHandoff.carry(sourceBackend: "claude-code", destination: claude, sourceSessionId: "abc",
                               sourceConfigDirectory: "/Users/x/.claude", destinationConfigDirectory: "/Users/x/.claude-work",
                               defaultConfigDirectory: "/Users/x/.claude"),
            .pastedLog)
    }

    func testTheCarryReadFromTheStoresForksASessionBoundToTheDefaultStore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-carry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bindings = SessionAccountStore(fileURL: directory.appendingPathComponent("session-accounts.json"))
        let accounts = SavedAccountStore(fileURL: directory.appendingPathComponent("saved-accounts.json"))
        let claude = ClaudeCodeAdapter().id
        try bindings.bind("abc", targetID: claude, root: SavedAccountStore.defaultRoot)
        // The fixture holds what the real file holds: the store by path.
        XCTAssertEqual(bindings.binding("abc")?.configDirectory, SavedAccountStore.defaultRoot.path)
        XCTAssertEqual(
            AgentHandoff.carry(sourceSessionId: "abc", sourceBackend: claude, destinationSelection: claude,
                               bindings: bindings, accounts: accounts),
            .nativeFork(arguments: ["--resume", "abc", "--fork-session"]))
        // A session nobody bound lives in the default store too.
        XCTAssertEqual(
            AgentHandoff.carry(sourceSessionId: "unbound", sourceBackend: claude, destinationSelection: claude,
                               bindings: bindings, accounts: accounts),
            .nativeFork(arguments: ["--resume", "unbound", "--fork-session"]))
        XCTAssertEqual(
            AgentHandoff.carry(sourceSessionId: "abc", sourceBackend: claude,
                               destinationSelection: CodexAdapter().id, bindings: bindings, accounts: accounts),
            .pastedLog)
    }

    func testAPastedLogRidesTheFragmentWithTheCommandsThatReachTheRest() {
        let log = "[41] user 2026-11-14 10:00:00\nRename the folders.\n\n[end of log: entry 41 of 41]"
        let fragment = AgentHandoff.fragment(
            sourceName: "Folder namer", sourceHarness: "codex", sourceSessionId: "s-1",
            logLocation: "/logs/s-1.jsonl", recentLog: log, reportsDirectory: nil)
        XCTAssertTrue(fragment.contains(log))
        XCTAssertTrue(fragment.contains("hq-log search s-1"))
        XCTAssertTrue(fragment.contains("hq-log outline s-1"))
        XCTAssertTrue(fragment.contains("hq-log show s-1"))
        XCTAssertFalse(fragment.contains("Read the recent end of the log"))
        // The log sits before the sentence that hands over to the user.
        let logAt = fragment.range(of: log)!.lowerBound
        let handAt = fragment.range(of: "user's current instruction")!.lowerBound
        XCTAssertLessThan(logAt, handAt)
    }

    func testAnOlderHandoffInsideThePastedLogDoesNotSwallowTheInstruction() {
        let older = AgentHandoff.fragment(
            sourceName: "First", sourceHarness: "codex", sourceSessionId: "s-0",
            logLocation: "/logs/s-0.jsonl", reportsDirectory: nil)
        let fragment = AgentHandoff.fragment(
            sourceName: "Second", sourceHarness: "codex", sourceSessionId: "s-1",
            logLocation: "/logs/s-1.jsonl",
            recentLog: "[1] user\n" + older + "\n\nan old instruction", reportsDirectory: nil)
        let sent = AttachmentTray.compose(transcript: "The new instruction.", fragments: [fragment])
        let read = AgentHandoff.continuation(in: sent)
        XCTAssertEqual(read?.sourceName, "Second")
        XCTAssertEqual(read?.sourceSessionId, "s-1")
        XCTAssertEqual(read?.instruction, "The new instruction.")
    }

    func testTheRecentLogIsTheCommandsOwnOutputAndAMissingFileIsNil() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("s.jsonl")
        let rows = (1...40).map {
            "{\"type\":\"user\",\"timestamp\":\"2026-11-14T10:00:00Z\","
            + "\"message\":{\"content\":\"message number \($0) \(String(repeating: "x", count: 200))\"}}"
        }
        try rows.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let command = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("skills/bin/hq-log").path
        let tail = try XCTUnwrap(AgentHandoff.recentLog(logPath: log.path, tokens: 500, command: command))
        XCTAssertTrue(tail.contains("message number 40"))
        XCTAssertFalse(tail.contains("message number 1 "))
        XCTAssertTrue(tail.contains("are not shown here"))
        XCTAssertTrue(tail.hasSuffix("[end of log: entry 40 of 40]"))
        XCTAssertEqual(tail, AgentHandoff.recentLog(logPath: log.path, tokens: 500, command: command))
        XCTAssertNil(AgentHandoff.recentLog(logPath: dir.appendingPathComponent("no.jsonl").path, command: command))
    }

    /// The card a continuation opens on names its source, and the spoken
    /// line stays one fixed sentence so the greeting cache can hold it.
    func testAContinuationsCardNamesItsSourceAndSpeaksOneFixedSentence() {
        let a = LaunchGreeting.continuationLine(sourceName: "nicogum")
        let b = LaunchGreeting.continuationLine(sourceName: "YouVape email flows")
        XCTAssertTrue(a.contains("\u{201C}nicogum\u{201D}"))
        XCTAssertTrue(b.contains("\u{201C}YouVape email flows\u{201D}"))
        XCTAssertNotEqual(a, b)
        XCTAssertFalse(LaunchGreeting.lines.contains(LaunchGreeting.continuationSpoken))
        XCTAssertFalse(LaunchGreeting.continuationSpoken.contains("nicogum"))
    }
}
