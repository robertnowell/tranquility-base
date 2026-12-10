import XCTest
@testable import TranquilityCore

final class TerminalTabFocusTests: XCTestCase {

    // MARK: - Window identity (replacing the tty match, 14 Sep)

    func testNothingMatchesOnATtyAnyMore() throws {
        // The regression guard for the whole defect. A tty is not a unique
        // key: Terminal reports the stale tty of tabs whose shell exited and
        // macOS recycles the numbers, so five windows claimed /dev/ttys045 on
        // one machine and GO TO AGENT raised a dead one twelve times while
        // reporting success. If a tab walk ever comes back, this fails.
        let attach = try XCTUnwrap(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: "tb",
            tmuxTmpDir: "/x", sessionName: "tb-e8c484b1"))
        let raise = TerminalTabFocus.raiseScript(windowId: 4211)
        for script in [attach, raise] {
            XCTAssertFalse(script.contains("tty"),
                           "no focus path may address a tab by tty: \(script)")
            XCTAssertFalse(script.contains("tabs of windows"),
                           "no focus path may walk tabs: \(script)")
        }
    }

    func testRaiseScriptAddressesOneWindowByIdAndSaysWhenItIsGone() {
        let script = TerminalTabFocus.raiseScript(windowId: 4211)
        XCTAssertTrue(script.contains("window id 4211"))
        XCTAssertTrue(script.contains("exists window id 4211"),
                      "a closed window must be a fact, not a near-miss")
        // And `exists` alone is not that fact. Measured against the real
        // Terminal: a CLOSED window still answers `exists` with true, as a
        // zombie reporting tabs = 0. Raising it succeeds and shows nothing,
        // which is this file's own defect one layer up.
        XCTAssertTrue(script.contains("count of tabs of window id 4211"),
                      "a window with no tabs has nothing to show")
        XCTAssertTrue(script.contains("return \"notfound\""))
        XCTAssertTrue(script.contains("return \"ok\""))
    }

    func testRaiseScriptDoesNotAskTheWindowItsName() {
        // One window shows every agent in turn (ruled 9 Dec 2026), and
        // Terminal names a window after the command it first ran. A check on
        // the name would refuse the window for every agent but the first.
        XCTAssertFalse(TerminalTabFocus.raiseScript(windowId: 725).contains("name of window"))
    }

    // MARK: - One window, and tmux says whether it is alive (9 Dec)

    private let viewer = TerminalViewer.Record(windowId: 725, clientPid: 4100, socket: "tb")
    private func client(_ pid: Int, _ tty: String, _ session: String) -> TerminalTabFocus.Client {
        TerminalTabFocus.Client(pid: pid, tty: tty, session: session)
    }

    func testWithNoRecordAWindowIsOpened() {
        // A window from a build before the ruling is on the server, showing
        // this very agent. It was not recorded, so it is not adopted: this
        // app does not know which Terminal window it is.
        XCTAssertEqual(
            TerminalTabFocus.plan(for: "tb-2894d1e0", viewer: nil,
                                  clients: [client(900, "/dev/ttys004", "tb-2894d1e0")]),
            .open)
    }

    func testAWindowWhoseClientIsGoneIsNotReused() {
        // The window was closed by hand. Terminal goes on answering for its
        // id (14 Sep), and tmux does not list a client that has exited.
        XCTAssertEqual(TerminalTabFocus.plan(for: "tb-2894d1e0", viewer: viewer, clients: []), .open)
        XCTAssertEqual(
            TerminalTabFocus.plan(for: "tb-2894d1e0", viewer: viewer,
                                  clients: [client(4101, "/dev/ttys004", "tb-2894d1e0")]),
            .open, "another client's pid is not this window")
    }

    func testTheWindowThatShowsTheAgentIsRaisedAsItIs() {
        XCTAssertEqual(
            TerminalTabFocus.plan(for: "tb-2894d1e0", viewer: viewer,
                                  clients: [client(4100, "/dev/ttys009", "tb-2894d1e0")]),
            .reuse(windowId: 725, switchClient: nil, detach: []))
    }

    func testTheWindowIsMovedToTheAgentAskedFor() {
        // The ruling itself: the window shows one agent, Go to Agent names
        // another, and the same window changes. tmux is told which client by
        // the name tmux gave it.
        XCTAssertEqual(
            TerminalTabFocus.plan(for: "tb-2894d1e0", viewer: viewer,
                                  clients: [client(4100, "/dev/ttys009", "tb-29124722")]),
            .reuse(windowId: 725, switchClient: "/dev/ttys009", detach: []))
    }

    func testAnOlderWindowOnTheSameAgentIsDetachedAndOursIsNot() {
        // A second view onto one pane is never left behind (23 Aug). A
        // window from before the ruling still shows the agent asked for.
        let clients = [client(4100, "/dev/ttys009", "tb-29124722"),
                       client(900, "/dev/ttys004", "tb-2894d1e0"),
                       client(901, "/dev/ttys005", "tb-50e56771")]
        XCTAssertEqual(
            TerminalTabFocus.plan(for: "tb-2894d1e0", viewer: viewer, clients: clients),
            .reuse(windowId: 725, switchClient: "/dev/ttys009", detach: ["/dev/ttys004"]),
            "only a client on the agent asked for is detached, and never our own")
    }

    func testTheClientListIsDecodedAndHalfAClientIsLeftOut() {
        let listing = "4100\t/dev/ttys009\ttb-29124722\n900\t/dev/ttys004\ttb-2894d1e0\n"
        XCTAssertEqual(TerminalTabFocus.clients(from: listing),
                       [client(4100, "/dev/ttys009", "tb-29124722"),
                        client(900, "/dev/ttys004", "tb-2894d1e0")])
        // 27 Aug: outside a UTF-8 locale tmux writes the tab as `_`, and the
        // three fields arrive as one. No client is better than a wrong one:
        // with none listed a window is opened, which is always right.
        XCTAssertEqual(TerminalTabFocus.clients(from: "4100_/dev/ttys009_tb-29124722\n"), [])
        XCTAssertEqual(TerminalTabFocus.clients(from: "x\t/dev/ttys009\ttb-1\n4100\t\ttb-1\n"), [])
        XCTAssertEqual(TerminalTabFocus.clients(from: ""), [])
    }

    func testTheWindowRecordSurvivesTheProcessAndABadFileIsNoRecord() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("viewer-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(TerminalViewer.current(at: url))
        TerminalViewer.remember(viewer, at: url)
        XCTAssertEqual(TerminalViewer.current(at: url), viewer)
        // What a new process reads: the file, not this process's memory.
        XCTAssertEqual(TerminalViewer.read(from: url), viewer)
        TerminalViewer.forget(at: url)
        XCTAssertNil(TerminalViewer.current(at: url))
        XCTAssertNil(TerminalViewer.read(from: url))
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(TerminalViewer.read(from: url), "a file that cannot be read is no record")
    }

    // MARK: - The window we measured, not the window we guessed (17 Sep)

    func testAttachMeasuresTheWindowItOpenedRatherThanReadingWindowOne() throws {
        // `do script` opens a new window and leaves it frontmost, but
        // Terminal has not re-ordered its windows at the instant the next
        // line runs, so `window 1` is still the window that was frontmost
        // BEFORE — another agent's. Probed live 17 Sep, twice: window 1 said
        // 1028 when the new window was 1235, then 1235 when it was 1237.
        // Off by one attach, every time, and the wrong id was remembered.
        let script = try XCTUnwrap(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: "tb",
            tmuxTmpDir: "/x", sessionName: "tb-e8c484b1"))
        XCTAssertFalse(script.contains("window 1"),
                       "an index is a guess about ordering; the id must be measured")
        XCTAssertTrue(script.contains("set newTab to do script"),
                      "do script returns the tab it made; that is the window's identity")
        XCTAssertTrue(script.contains("first window whose selected tab is newTab"))
        XCTAssertTrue(script.contains("set idsBefore to id of windows"),
                      "the before/after diff is the fallback when the tab lookup fails")
        let before = try XCTUnwrap(script.range(of: "set idsBefore"))
        let open = try XCTUnwrap(script.range(of: "do script"))
        XCTAssertLessThan(before.lowerBound, open.lowerBound,
                          "the before-list must be taken before the window opens")
    }

    func testAttachReportsTheWindowItOpened() throws {
        let script = try XCTUnwrap(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: "tb",
            tmuxTmpDir: "/x", sessionName: "tb-e8c484b1"))
        XCTAssertTrue(script.contains("\"ok|\""))
        XCTAssertEqual(TerminalTabFocus.windowId(fromAttach: "ok|4211"), 4211)
        XCTAssertEqual(TerminalTabFocus.windowId(fromAttach: "ok|4211\n"), 4211)
        XCTAssertNil(TerminalTabFocus.windowId(fromAttach: "ok|"),
                     "an unreadable id costs a reopen, never a wrong window")
        XCTAssertNil(TerminalTabFocus.windowId(fromAttach: "ok"))
    }

    func testAttachDetachesTheOldClientRatherThanMirroringOntoIt() throws {
        // 23 Aug: GO TO AGENT clicked twice opened two Terminal windows onto
        // the same pane. That was handled by searching Terminal for the
        // existing client's tty; `-d` is tmux's own verb for it and needs no
        // search at all, so the old window closes itself.
        let script = try XCTUnwrap(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: "tb",
            tmuxTmpDir: "/x", sessionName: "tb-e8c484b1"))
        XCTAssertTrue(script.contains("attach -d -t"))
    }

    // MARK: - tmux attach (the 22 Aug fix: every launch is tmux, so the tab
    // walk above never matches TB's own sessions any more)

    func testAttachScriptOnOurSocketSetsTmuxTmpDirAndDashL() throws {
        let script = try XCTUnwrap(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: "tb",
            tmuxTmpDir: "/Users/robert/Library/Application Support/VoiceDispatch/tmux",
            sessionName: "tb-e8c484b1"))
        XCTAssertTrue(script.contains("TMUX_TMPDIR"))
        XCTAssertTrue(script.contains("-L "))
        XCTAssertTrue(script.contains("\"tb-e8c484b1\""))
        XCTAssertTrue(script.contains("attach -d -t"))
        XCTAssertTrue(script.contains("do script"))
    }

    func testAttachScriptOnTheDefaultServerSkipsTmuxTmpDirAndDashL() throws {
        let script = try XCTUnwrap(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: nil,
            tmuxTmpDir: "/unused", sessionName: "tb-probe"))
        XCTAssertFalse(script.contains("TMUX_TMPDIR"))
        XCTAssertFalse(script.contains("-L"))
        XCTAssertTrue(script.contains("\"tb-probe\""))
    }

    func testAttachScriptRefusesAnUnexpectedSessionName() {
        // A live tmux server's own listing is the one input here that did
        // not originate inside this process — filtered on principle, even
        // though every session name this app creates is `tb-<hex>`.
        XCTAssertNil(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: "tb", tmuxTmpDir: "/x",
            sessionName: "tb-e8c\" then do shell script \"rm -rf ~\""))
        XCTAssertNil(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: "tb", tmuxTmpDir: "/x",
            sessionName: ""))
        XCTAssertNil(TerminalTabFocus.attachScript(
            binary: "/opt/homebrew/bin/tmux", socket: "tb", tmuxTmpDir: "/x",
            sessionName: String(repeating: "a", count: 65)))
    }

    // MARK: - Outcome mapping (pure, no Terminal required)

    func testOutcomeMapping() {
        XCTAssertEqual(
            TerminalTabFocus.outcome(of: .success("ok"), timeout: 5), .focused)
        XCTAssertEqual(
            TerminalTabFocus.outcome(of: .success("notfound"), timeout: 5), .tabGone)
        XCTAssertEqual(
            TerminalTabFocus.outcome(
                of: .failure(ScriptError(message: "killed after 5s", timedOut: true)),
                timeout: 5),
            .timedOut(seconds: 5))
        XCTAssertEqual(
            TerminalTabFocus.outcome(
                of: .failure(ScriptError(message: "Not authorized")), timeout: 5),
            .failed("Not authorized"))
    }
}

final class AppleScriptRunTests: XCTestCase {

    // MARK: - Async variant

    func testAsyncRunReturnsScriptResult() async {
        let result = await AppleScript.run(script: "return \"hi\"", timeout: 10)
        XCTAssertEqual(try? result.get(), "hi")
    }

    func testAsyncRunSurfacesScriptErrors() async {
        let result = await AppleScript.run(script: "error \"boom\"", timeout: 10)
        guard case .failure(let e) = result else { return XCTFail("expected failure") }
        XCTAssertFalse(e.timedOut)
        XCTAssertTrue(e.message.contains("boom"))
    }

    func testAsyncRunKillsAStalledScriptAtTheDeadline() async {
        let started = Date()
        let result = await AppleScript.run(script: "delay 30", timeout: 0.5)
        let elapsed = Date().timeIntervalSince(started)
        guard case .failure(let e) = result else { return XCTFail("expected timeout") }
        XCTAssertTrue(e.timedOut, "deadline kill must be marked as such: \(e.message)")
        XCTAssertLessThan(elapsed, 5, "the 30 s delay must not be waited out")
    }

    // MARK: - The 64 KB pipe deadlock (issue 14, latent half)

    /// Builds ~256 KB of output — four times the pipe buffer. Before the
    /// concurrent drain, both run() variants deadlocked here forever: the
    /// child blocked writing, the parent blocked in waitUntilExit.
    private let bigOutputScript = """
        set s to "0123456789abcdef"
        repeat 14 times
          set s to s & s
        end repeat
        return s
        """

    func testSyncRunSurvivesOutputLargerThanThePipeBuffer() {
        let result = AppleScript.run(script: bigOutputScript)
        XCTAssertEqual((try? result.get())?.count, 16 * 16384)
    }

    func testAsyncRunSurvivesOutputLargerThanThePipeBuffer() async {
        let result = await AppleScript.run(script: bigOutputScript, timeout: 30)
        XCTAssertEqual((try? result.get())?.count, 16 * 16384)
    }
}
