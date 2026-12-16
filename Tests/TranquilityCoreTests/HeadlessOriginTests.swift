import XCTest
@testable import TranquilityCore

/// Who started a session, when no conversation file says so.
///
/// 16 Dec 2026, Robert: "whats w/ all these rando proceesses in the grid,
/// aren't headless agents not supposed to appear here?" Ten rows with one
/// project's name were two runs of a reviewer that starts five
/// `claude -p --no-session-persistence` sessions. The headless rule read one
/// instrument, the `entrypoint` line of the conversation file, and that flag
/// writes no file. The hook now records the same word from Claude Code's
/// environment, and these tests pin each step of its way to the rule: the
/// real hook writes it, the store keeps it, and the rule reads it first.
final class HeadlessOriginTests: XCTestCase {
    var tmpDir: URL!
    var store: QueueStore!

    private var repo: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    override func setUpWithError() throws {
        tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vd-origin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        store = try QueueStore(url: tmpDir.appendingPathComponent("queue.sqlite"))
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: tmpDir)
    }

    // MARK: - The real hook

    /// Runs `hooks/tbase-hook.sh` as a harness does and returns the one line
    /// it appended to the spool.
    private func spoolLine(transcriptPath: String, entrypoint: String?) throws -> [String: Any] {
        let support = tmpDir.appendingPathComponent("support-\(UUID().uuidString)")
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = tmpDir.path
        env["VOICE_DISPATCH_SUPPORT_DIR"] = support.path
        // The test process may itself run under a hook-silenced parent.
        env["VOICE_LOOP_MARKER"] = nil
        env["CLAUDE_CODE_ENTRYPOINT"] = entrypoint
        let payload: [String: Any] = [
            "session_id": "11111111-2222-4333-8444-555566667777",
            "hook_event_name": "Stop", "prompt_id": UUID().uuidString,
            "cwd": "/Users/x/Projects/pr-reviewer",
            "transcript_path": transcriptPath, "last_assistant_message": "done"]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [repo.appendingPathComponent("hooks/tbase-hook.sh").path]
        p.environment = env
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        let spool = try String(contentsOf: support.appendingPathComponent("spool.jsonl"),
                               encoding: .utf8)
        let lines = spool.split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8))
                             as? [String: Any])
    }

    func testTheHookRecordsThatClaudeCodeStartedTheSessionHeadless() throws {
        let line = try spoolLine(
            transcriptPath: "/Users/x/.claude/projects/-p/never-written.jsonl",
            entrypoint: "sdk-cli")
        XCTAssertEqual(line["entrypoint"] as? String, "sdk-cli")
    }

    func testTheHookRecordsAPersonsSession() throws {
        let line = try spoolLine(
            transcriptPath: "/Users/x/.claude/projects/-p/s.jsonl", entrypoint: "cli")
        XCTAssertEqual(line["entrypoint"] as? String, "cli")
    }

    /// A Claude Code that sets no such variable leaves the record empty, and
    /// the conversation file answers as it did before.
    func testTheHookRecordsNothingWhenClaudeCodeSaysNothing() throws {
        let line = try spoolLine(
            transcriptPath: "/Users/x/.claude/projects/-p/s.jsonl", entrypoint: nil)
        XCTAssertTrue(line["entrypoint"] is NSNull)
    }

    /// A Codex session started from a shell inside Claude Code inherits that
    /// shell's variable. It says how the other session started, so the hook
    /// does not record it.
    func testTheHookDoesNotRecordAnInheritedValueForCodex() throws {
        let line = try spoolLine(
            transcriptPath: "/Users/x/.codex/sessions/2026/12/16/rollout-1.jsonl",
            entrypoint: "sdk-cli")
        XCTAssertTrue(line["entrypoint"] is NSNull)
    }

    // MARK: - The store

    func testTheRecordReachesEachListTheRuleReads() throws {
        let spool = tmpDir.appendingPathComponent("spool.jsonl")
        let line = #"{"id":"e1","createdAtMs":5000,"hookEvent":"Stop","sessionId":"s1","#
            + #""promptId":"p1","transcriptPath":"/nowhere/s1.jsonl","tty":"??","#
            + #""lastAssistantMessage":"done","harness":"claude","entrypoint":"sdk-cli"}"#
        try (line + "\n").write(to: spool, atomically: true, encoding: .utf8)
        XCTAssertEqual(try SpoolDrainer(store: store, spoolURL: spool).drain().inserted, 1)

        XCTAssertEqual(try store.waitingSessions().first?.entrypoint, "sdk-cli")
        XCTAssertEqual(try store.allKnownSessions().first?.entrypoint, "sdk-cli")
        XCTAssertEqual(try store.knownSession("s1")?.entrypoint, "sdk-cli")
        XCTAssertEqual(try store.latestStop(for: "s1")?.entrypoint, "sdk-cli")
        var seen: [String?] = []
        _ = try store.litWaitingSessions(on: [], since: Date(timeIntervalSince1970: 1)) {
            seen.append($0.entrypoint); return true
        }
        XCTAssertEqual(seen, ["sdk-cli"])
    }

    /// A line written by the hook as it was carries no such field.
    func testALineFromAnOlderHookStoresNoRecord() throws {
        let spool = tmpDir.appendingPathComponent("spool.jsonl")
        try (#"{"id":"e1","createdAtMs":5000,"hookEvent":"Stop","sessionId":"s1","#
            + #""promptId":"p1","lastAssistantMessage":"done"}"# + "\n")
            .write(to: spool, atomically: true, encoding: .utf8)
        XCTAssertEqual(try SpoolDrainer(store: store, spoolURL: spool).drain().inserted, 1)
        XCTAssertNil(try store.allKnownSessions().first?.entrypoint)
    }

    // MARK: - The rule

    private func file(entrypoint: String?) throws -> String {
        let path = tmpDir.appendingPathComponent("t-\(UUID().uuidString).jsonl").path
        let entry = entrypoint.map { #""entrypoint":"\#($0)","# } ?? ""
        try (#"{"type":"user",\#(entry)"cwd":"/tmp"}"# + "\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    func testTheRecordAnswersWhenThereIsNoFile() {
        let missing = tmpDir.appendingPathComponent("never-written.jsonl").path
        XCTAssertTrue(SessionDiscovery.isHeadless(entrypoint: "sdk-cli", transcriptPath: missing))
        XCTAssertTrue(SessionDiscovery.isHeadless(entrypoint: "sdk-cli", transcriptPath: nil))
        XCTAssertFalse(SessionDiscovery.isHeadless(entrypoint: "cli", transcriptPath: missing))
        XCTAssertFalse(SessionDiscovery.isHeadless(entrypoint: "some-future-entrypoint",
                                                   transcriptPath: missing),
                       "a word a later Claude Code invents must not hide a session")
    }

    /// No record is not an answer. The file is asked, and no file is yours.
    func testNoRecordAsksTheFileAsBefore() throws {
        let missing = tmpDir.appendingPathComponent("never-written.jsonl").path
        XCTAssertFalse(SessionDiscovery.isHeadless(entrypoint: nil, transcriptPath: missing))
        XCTAssertFalse(SessionDiscovery.isHeadless(entrypoint: "", transcriptPath: missing))
        XCTAssertTrue(SessionDiscovery.isHeadless(
            entrypoint: nil, transcriptPath: try file(entrypoint: "sdk-cli")))
        XCTAssertFalse(SessionDiscovery.isHeadless(
            entrypoint: nil, transcriptPath: try file(entrypoint: "cli")))
    }

    /// The grid asks by path. A stored session with a record answers for its
    /// path, and a path with no record is absent.
    func testTheGridFindsTheRecordByPath() {
        func stored(_ id: String, path: String?, entrypoint: String?) -> WaitingSession {
            var session = WaitingSession(sessionId: id, latestId: 1, createdAtMs: 0,
                                         transcriptPath: path, hookEvent: .stop)
            session.entrypoint = entrypoint
            return session
        }
        let byPath = SessionDiscovery.recordedEntrypoints([
            stored("a", path: "/p/a.jsonl", entrypoint: "sdk-cli"),
            stored("b", path: "/p/b.jsonl", entrypoint: "cli"),
            stored("c", path: "/p/c.jsonl", entrypoint: nil),
            stored("d", path: nil, entrypoint: "sdk-cli")])
        XCTAssertEqual(byPath, ["/p/a.jsonl": "sdk-cli", "/p/b.jsonl": "cli"])
    }

    /// A run that is still going has a process, and the grid's live bands ask
    /// the same rule. With the record the row is refused while it runs.
    func testARunningHeadlessRunWithNoFileGetsNoRow() {
        let missing = tmpDir.appendingPathComponent("never-written.jsonl").path
        let byPath = ["\(missing)": "sdk-cli"]
        let isHeadless: (String?) -> Bool = { path in
            SessionDiscovery.isHeadless(
                entrypoint: path.flatMap { byPath[$0] }, transcriptPath: path)
        }
        XCTAssertTrue(isHeadless(missing))
        XCTAssertFalse(isHeadless(tmpDir.appendingPathComponent("other.jsonl").path))
        XCTAssertFalse(isHeadless(nil))
    }

    // MARK: - The hub

    func testAHeadlessRunWithNoFileIsNotAnAgentInTheHub() {
        var run = WaitingSession(
            sessionId: "s", latestId: 1, createdAtMs: 0,
            cwd: "/Users/x/Projects/pr-reviewer",
            transcriptPath: tmpDir.appendingPathComponent("never-written.jsonl").path,
            hookEvent: .stop)
        XCTAssertFalse(HubMirror.isRobot(run), "no record and no file is yours")
        run.entrypoint = "sdk-cli"
        XCTAssertTrue(HubMirror.isRobot(run))
    }
}
