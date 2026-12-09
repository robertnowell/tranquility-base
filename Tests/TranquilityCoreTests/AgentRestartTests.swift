import XCTest
@testable import TranquilityCore

/// The 19 Aug ruling, drilled: a restarted agent is on the grid, not in Past
/// Agents. Narrowed 30 Nov 2026 by ruling 7 to the turn that stopped mid-way. Fixtures are the real clocks off this machine at 22:32 — session
/// `04d50469`, killed between a tool call and its result and resumed seven
/// minutes later, is the row Robert was pointing at.
final class AgentRestartTests: XCTestCase {

    private let lastWord = Date(timeIntervalSince1970: 1_787_178_322)   // 22:25:22
    private let restart = Date(timeIntervalSince1970: 1_787_178_742.354) // 22:32:22

    // MARK: - The membership fact

    func testAProcessNewerThanTheConversationWasResumed() {
        XCTAssertTrue(AgentRestart.resumed(startedAt: restart, lastWord: lastWord))
    }

    func testALiveProcessThatWroteTheLastWordWasNot() {
        // The ordinary case, and the one this must never touch: an agent that
        // has been running since before it spoke is simply working.
        XCTAssertFalse(AgentRestart.resumed(startedAt: lastWord.addingTimeInterval(-600),
                                            lastWord: lastWord))
    }

    func testNoProcessClockMeansNoRule() {
        // A CLI that stops reporting `startedAt` costs this rule and nothing
        // else: the row falls back to exactly the lamp it had before.
        XCTAssertFalse(AgentRestart.resumed(startedAt: nil, lastWord: lastWord))
    }

    func testAnUnreadableTranscriptIsNotEvidenceOfARestart() {
        // Absence of a last word is absence of evidence, and an unreadable file
        // has never been allowed to light a lamp here.
        XCTAssertFalse(AgentRestart.resumed(startedAt: restart, lastWord: nil))
    }

    func testTypingIntoTheRestartedSessionRetiresTheRule() {
        // The moment the conversation is newer than the process, this is over —
        // no timer, no clearing gesture, no state to get stuck.
        XCTAssertFalse(AgentRestart.resumed(startedAt: restart,
                                            lastWord: restart.addingTimeInterval(30)))
    }

    func testTheHookCountsAsAWordBeforeTheFileHasIt() {
        // Race #118: a prompt is submitted before its line reaches disk. For
        // that second the file's newest entry is still the pre-restart one, and
        // the boundary is the only witness that the user has spoken.
        let boundary = SessionActivity.TurnBoundary(kind: .userPromptSubmit,
                                                    at: restart.addingTimeInterval(5))
        let word = AgentRestart.lastWord(observedAt: lastWord, boundary: boundary)
        XCTAssertEqual(word, boundary.at)
        XCTAssertFalse(AgentRestart.resumed(startedAt: restart, lastWord: word))
    }

    func testAnOldBoundaryDoesNotSpeakForTheNewProcess() {
        let boundary = SessionActivity.TurnBoundary(kind: .userPromptSubmit,
                                                    at: lastWord.addingTimeInterval(-60))
        let word = AgentRestart.lastWord(observedAt: lastWord, boundary: boundary)
        XCTAssertEqual(word, lastWord)
        XCTAssertTrue(AgentRestart.resumed(startedAt: restart, lastWord: word))
    }

    // MARK: - The words, which follow the state

    func testAStoppedTurnSaysSo() {
        // `04d50469`: killed on a tool result. Its work is stranded. The words
        // do not name a restart: the same row stands for every way a process
        // ends in the middle of a turn (ruling 4, 16 Nov 2026).
        XCTAssertEqual(AgentRestart.stopped(for: .working)?.short, "stopped mid-turn")
        XCTAssertEqual(AgentRestart.stopped(for: .stalled(reason: "silent for 2h"))?.short,
                       "stopped mid-turn")
    }

    func testAFinishedTurnHasNothingToAdd() {
        // Ruling 7, 30 Nov 2026: a restart changes nothing. A turn that had
        // finished is green with a new process, an old one or none. It said
        // "restarted, waiting on you" in amber from 19 Aug until then.
        XCTAssertNil(AgentRestart.stopped(for: .idle))
        XCTAssertNil(AgentRestart.stopped(for: nil))
    }

    func testAnErrorKeepsItsOwnWords() {
        // Already amber, already on the grid, and the error it names tells the
        // reader more than the stop would.
        XCTAssertNil(AgentRestart.stopped(for: .blocked(reason: "usage limit")))
    }

    func testTheWordsTellTheUserHowToResume() {
        XCTAssertTrue(AgentRestart.stopped(for: .working)?.full.contains("continue") == true)
    }

    // MARK: - The field it all rests on

    /// The CLI's own field, decoded the way `claude agents --json` writes it.
    func testStartedAtDecodesFromTheAgentsPayload() throws {
        let json = """
            [{"pid":36980,"sessionId":"04d50469","cwd":"/Users/robertnowell/Projects",
              "kind":"interactive","startedAt":1787178742354,"name":"projects-19",
              "status":"idle"}]
            """.data(using: .utf8)!
        let sessions = try JSONDecoder().decode([LiveSession].self, from: json)
        XCTAssertEqual(sessions.first?.startedAtDate, restart)
    }

    /// And a payload without the field still decodes — the whole grid must not
    /// depend on one optional key.
    func testAPayloadWithoutStartedAtStillDecodes() throws {
        let json = #"[{"pid":1,"sessionId":"x","status":"idle"}]"#.data(using: .utf8)!
        let sessions = try JSONDecoder().decode([LiveSession].self, from: json)
        XCTAssertNil(sessions.first?.startedAtDate)
    }
}
