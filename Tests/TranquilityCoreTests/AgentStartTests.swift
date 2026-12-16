import XCTest
@testable import TranquilityCore

/// `AgentStart.ensureRunning`: the one function every door calls (ruled
/// 14 Nov 2026). Every case with no proof the process is gone starts nothing.
final class AgentStartTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    }
    private let pane = TmuxPaneAddress(socketName: "tb", paneId: "%7",
                                       sessionName: "tb-fixture", paneTty: "/dev/ttys998")
    private let claude = ClaudeCodeAdapter().id
    private let codex = CodexAdapter().id
    private var here: String { SessionDiscovery.landingDirectory(for: NSTemporaryDirectory())! }

    /// Each test its own id: the reservation is process-wide.
    private func id(_ name: String = #function) -> String { "agent-start-\(name)" }

    private func row(_ id: String, _ liveness: SessionDiscovery.Liveness, revivable: Bool = true,
                     harness: String? = nil) -> SessionDiscovery.Session {
        SessionDiscovery.Session(sessionId: id, cwd: NSTemporaryDirectory(),
                                 transcriptPath: "/tmp/t.jsonl", title: nil,
                                 lastActivityAt: Date(), answered: false, activity: nil,
                                 liveness: liveness, revivable: revivable,
                                 harness: harness ?? claude)
    }

    private func witness(
        _ found: SessionDiscovery.Session?, owns: Bool = false,
        stranger: ResumeGuard.Holder? = nil, starts: Counter,
        resume: Result<TmuxPaneAddress, ScriptError>? = nil,
        attach: Result<SessionLauncher.CodexResumeOutcome, ScriptError> = .success(.attached(tty: "/dev/ttys998")),
        adopt: TmuxPaneAddress? = nil, pid: Int? = 4242,
        startsSignedOut: Counter? = nil
    ) -> AgentStart.Witness {
        let resumed = resume ?? .success(pane)
        return AgentStart.Witness(
            discover: { _ in found },
            ownsLiveProcess: { _ in owns },
            stranger: { _, _ in stranger },
            resume: { _, _, whenSignedOut in
                starts.bump()
                if whenSignedOut == .startsForSignIn { startsSignedOut?.bump() }
                return resumed
            },
            attach: { _, _ in starts.bump(); return attach },
            adopt: { _, _ in adopt },
            awaitPid: { _ in pid })
    }

    // MARK: - It starts

    func testAGoneAgentIsStartedOnceAndTheCallerHearsFirst() {
        let starts = Counter(), heard = Counter()
        let outcome = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone), starts: starts), willStart: { heard.bump() })
        XCTAssertEqual(outcome, .started(how: .resumed, pane: pane, pid: 4242, cwd: here))
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(heard.count, 1)
        XCTAssertFalse(ResumeGuard.isInFlight(id()), "the reservation ends with the call")
    }

    func testAStartThatNeverRegistersSaysSo() {
        let outcome = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone), starts: Counter(), pid: nil))
        XCTAssertEqual(outcome, .started(how: .resumed, pane: pane, pid: nil, cwd: here))
        XCTAssertEqual(outcome.word, "started_unregistered")
    }

    /// Ruled 14 Nov: the Codex path, in place of "not a Claude Code session".
    func testAHarnessWithNoRegistryIsAttachedNotRefused() {
        let starts = Counter()
        let outcome = AgentStart.ensureRunning(
            sessionId: id(), unasked: true,
            witness: witness(row(id(), .unknown, harness: codex), starts: starts))
        XCTAssertEqual(outcome, .started(how: .attached, pane: nil, pid: 4242, cwd: here))
        XCTAssertEqual(starts.count, 1)
    }

    func testARunningCodexThisAppLostIsAdopted() {
        let outcome = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .unknown, harness: codex), starts: Counter(),
                             attach: .success(.alreadyLive), adopt: pane))
        XCTAssertEqual(outcome, .started(how: .adopted, pane: pane, pid: 4242, cwd: here))
    }

    // MARK: - It starts nothing

    /// The 21 Sep race, and the hole the reply's first version had: the
    /// tap's reservation is in `intents`, which the guard's claim never reads.
    func testASecondCallerWhileADoorHoldsTheIdStartsNothing() {
        let starts = Counter(), heard = Counter()
        XCTAssertTrue(ResumeGuard.beginIntent(id()))
        defer { ResumeGuard.endIntent(id()) }
        let outcome = AgentStart.ensureRunning(
            sessionId: id(), unasked: true,
            witness: witness(row(id(), .gone), starts: starts), willStart: { heard.bump() })
        XCTAssertEqual(outcome, .joined)
        XCTAssertEqual(starts.count, 0)
        XCTAssertEqual(heard.count, 0)
        XCTAssertTrue(ResumeGuard.isInFlight(id()), "the first door's reservation is untouched")
    }

    func testALiveAgentStartsNothing() {
        let starts = Counter()
        XCTAssertEqual(AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .live, revivable: false), starts: starts)), .running)
        XCTAssertEqual(starts.count, 0)
    }

    /// A registry that could not be read is not an empty machine.
    func testAnUnreadableRegistryStartsNothing() {
        let starts = Counter()
        guard case .unknown = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .unknown, revivable: false), starts: starts))
        else { return XCTFail("unknown liveness must not start a process") }
        XCTAssertEqual(starts.count, 0)
    }

    /// One decision on the launch record, for every caller and both harnesses.
    func testAProcessThisAppLaunchedIsRunningWhateverTheRegistrySays() {
        let starts = Counter()
        for harness in [claude, codex] {
            XCTAssertEqual(AgentStart.ensureRunning(
                sessionId: id(), unasked: false,
                witness: witness(row(id(), .gone, harness: harness), owns: true, starts: starts)),
                .running)
        }
        XCTAssertEqual(starts.count, 0)
    }

    func testNoTranscriptAndNoDirectoryAreRefusedWithoutAStart() {
        let starts = Counter()
        XCTAssertEqual(AgentStart.ensureRunning(
            sessionId: id(), unasked: false, witness: witness(nil, starts: starts)),
            .refused(.notOnDisk, cwd: nil))
        guard case .refused(.directoryGone, _) = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone, revivable: false), starts: starts))
        else { return XCTFail("no directory to land in must refuse") }
        XCTAssertEqual(starts.count, 0)
    }

    /// Ruled 14 Nov: a failed process scan is "unknown", never a refusal.
    func testAnUnreadableProcessTableIsUnknownNotARefusal() {
        let unreadable = ScriptError(message: "the process table could not be read",
                                     worthRetrying: false, scanUnreadable: true)
        guard case .unknown = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone), starts: Counter(), resume: .failure(unreadable)))
        else { return XCTFail("an unreadable scan must not become a refusal") }
    }

    /// 10 Dec 2026: the saved login of an agent's account could not be
    /// verified. Four taps and one reply each got a failed launch, and the
    /// tap answered with a command for the clipboard. The account's sentence
    /// is the answer, for both ways of starting and for the reply.
    func testAnAccountThatRefusesIsItsOwnRefusalWithTheAccountsSentence() {
        let sentence = "Could not verify the saved login. Reconnect this account before launching."
        let refused = ScriptError(message: sentence, worthRetrying: false, accountRefused: true)
        let resumed = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone), starts: Counter(), resume: .failure(refused)))
        XCTAssertEqual(resumed, .refused(.account(reason: sentence, harness: claude), cwd: here))
        XCTAssertEqual(resumed.reason, sentence)
        guard case .refused(let said) = resumed.forReply else {
            return XCTFail("the reply is refused with the reason")
        }
        XCTAssertEqual(said, sentence, "the reply's card says the account's sentence")

        let other = id() + "-attached"
        let attached = AgentStart.ensureRunning(
            sessionId: other, unasked: false,
            witness: witness(row(other, .gone, harness: codex), starts: Counter(),
                             attach: .failure(refused)))
        XCTAssertEqual(attached, .refused(.account(reason: sentence, harness: codex), cwd: here))
    }

    /// 15 Dec 2026: an account that is signed out. The one refusal a terminal
    /// repairs, so it is not `.account`: it names the account, and a reply
    /// is told which door signs in.
    func testASignedOutAccountIsItsOwnRefusalThatNamesTheAccountAndTheDoor() {
        let refused = ScriptError(message: "Account 2 is signed out.", worthRetrying: false,
                                  accountRefused: true, signedOutAccount: "Account 2",
                                  signedOutEmail: "a@example.test")
        let outcome = AgentStart.ensureRunning(
            sessionId: id(), unasked: true,
            witness: witness(row(id(), .gone), starts: Counter(), resume: .failure(refused)))
        XCTAssertEqual(outcome, .refused(.signedOut(account: "Account 2", email: "a@example.test",
                                                    harness: claude), cwd: here))
        XCTAssertEqual(outcome.word, "refused")
        XCTAssertEqual(outcome.reason, "Account 2 is signed out")
        guard case .refused(let said) = outcome.forReply else {
            return XCTFail("a reply to a signed-out agent keeps its words")
        }
        XCTAssertTrue(said.hasPrefix("Account 2 is signed out."))
        XCTAssertTrue(said.contains("Go to Agent"), "it names the door")
        XCTAssertTrue(said.contains("a@example.test"), "and the address it was signed in as")
        XCTAssertEqual(AgentStart.signedOutSentence(account: "Account 2", email: nil),
                       "Account 2 is signed out. Go to Agent opens its terminal and starts the sign-in.")
    }

    /// Every door asks the launcher to refuse a signed-out account. Only a
    /// caller that says so starts one, because only that caller opens the
    /// terminal where the person signs in.
    func testOnlyTheDoorThatAsksStartsASignedOutAccount() {
        let signedOutStarts = Counter()
        _ = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone), starts: Counter(), startsSignedOut: signedOutStarts))
        XCTAssertEqual(signedOutStarts.count, 0, "a tap does not start a signed-out account")

        let other = id() + "-go-to-agent"
        let outcome = AgentStart.ensureRunning(
            sessionId: other, unasked: false, whenSignedOut: .startsForSignIn,
            witness: witness(row(other, .gone), starts: Counter(), startsSignedOut: signedOutStarts))
        XCTAssertEqual(signedOutStarts.count, 1)
        XCTAssertEqual(outcome, .started(how: .resumed, pane: pane, pid: 4242, cwd: here))
    }

    /// A launch that failed for another reason is still a failed launch.
    func testALaunchThatFailsForAnotherReasonIsNotAnAccountRefusal() {
        let failed = ScriptError(message: "tmux exited 1", worthRetrying: true)
        XCTAssertEqual(AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone), starts: Counter(), resume: .failure(failed))),
            .refused(.failed(message: "tmux exited 1", worthRetrying: true, harness: claude),
                     cwd: here))
    }

    func testTheGuardSaysWhichCaseAnEmptyHolderListIs() {
        XCTAssertTrue(ResumeGuard.Verdict.alreadyResuming([]) == .alreadyResuming([]))
        XCTAssertFalse(ResumeGuard.Verdict.inFlight == .alreadyResuming([]))
    }

    func testAProcessHoldingTheIdIsNamedAndNothingElseStarts() {
        let holder = ResumeGuard.Holder(pid: 31293, command: "claude --resume x")
        let held = ScriptError(message: "already running", worthRetrying: false,
                               alreadyRunning: [holder])
        XCTAssertEqual(AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone), starts: Counter(), resume: .failure(held))),
            .heldBy([holder], cwd: here))
    }

    /// 11 Sep: a pane on a question was adopted as resumed, and the next
    /// dictation was typed into the menu.
    func testAPaneOnAQuestionIsNeverAdopted() {
        let outcome = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .unknown, harness: codex), starts: Counter(),
                             attach: .success(.stoppedOnPrompt(says: "Update?", screen: "1. Update now",
                                                               pane: pane)),
                             adopt: pane))
        XCTAssertEqual(outcome, .waitingOnQuestion(says: "Update?", screen: "1. Update now", pane: pane))
    }

    // MARK: - A start nobody tapped for

    /// Measured 12 Nov: a hand-started agent has no id in its command line.
    func testAnUnaskedStartStopsBesideAProcessNothingAccountsFor() {
        let starts = Counter(), heard = Counter()
        let stranger = ResumeGuard.Holder(pid: 777, command: "claude")
        XCTAssertEqual(AgentStart.ensureRunning(
            sessionId: id(), unasked: true,
            witness: witness(row(id(), .gone), stranger: stranger, starts: starts),
            willStart: { heard.bump() }),
            .heldBy([stranger], cwd: here))
        XCTAssertEqual(starts.count, 0)
        XCTAssertEqual(heard.count, 0)
    }

    func testATapIsNotHeldToThat() {
        let starts = Counter()
        let stranger = ResumeGuard.Holder(pid: 777, command: "claude")
        guard case .started = AgentStart.ensureRunning(
            sessionId: id(), unasked: false,
            witness: witness(row(id(), .gone), stranger: stranger, starts: starts))
        else { return XCTFail("a person's tap starts it") }
        XCTAssertEqual(starts.count, 1)
    }

    // MARK: - What a reply hears

    func testAReplyGoesOnAsBeforeWheneverThereIsNoProof() {
        for outcome: AgentStart.Outcome in [
            .running, .unknown("x"), .heldBy([], cwd: "/"), .refused(.notOnDisk, cwd: nil),
            .refused(.liveElsewhere, cwd: "/"),
        ] {
            guard case .notGone = outcome.forReply
            else { return XCTFail("\(outcome) must not stop or start a reply") }
        }
        XCTAssertEqual(AgentStart.Outcome.joined.forReply, .started(nil, registered: false))
        XCTAssertEqual(AgentStart.Outcome.refused(.directoryGone, cwd: nil).forReply,
                       .refused("its directory is gone"))
        // A process in the way is named on the card, never a silent refusal.
        let holder = ResumeGuard.Holder(pid: 777, command: "claude --dangerously-skip-permissions")
        XCTAssertEqual(AgentStart.Outcome.heldBy([holder], cwd: "/").forReply,
                       .refused("claude (pid 777) is already running there, and this app did not start it"))
    }

    // MARK: - The directory guard's pure halves

    func testOnlyAProcessWhoseCommandIsTheHarnessCounts() {
        let ps = """
          101 claude
          102 /opt/homebrew/bin/claude --resume abc
          103 grep claude /Users/x/.claude/projects/a.jsonl
          104 /bin/zsh /Users/x/.claude/shell-snapshots/snapshot-zsh-1.sh
          105 codex resume abc
        """
        XCTAssertEqual(UnregisteredProcess.harnessProcesses(psOutput: ps, harness: claude).map(\.pid),
                       [101, 102])
        XCTAssertEqual(UnregisteredProcess.harnessProcesses(psOutput: ps, harness: codex).map(\.pid),
                       [105])
    }

    func testTheDirectoryIsReadFromLsofFieldOutput() {
        let lsof = "p101\nfcwd\nn/tmp/a\np102\nfcwd\nn/tmp/b\n"
        XCTAssertEqual(UnregisteredProcess.pids(lsofOutput: lsof, in: "/tmp/b"), [102])
    }
}
