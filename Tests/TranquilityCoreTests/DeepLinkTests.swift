import XCTest
@testable import TranquilityCore

/// The app's only inbound surface from the open web.
///
/// Every case here is about which way it fails. A false NEGATIVE costs a
/// clipboard fallback or a card that says "nothing to open" — a shrug. A false
/// POSITIVE hands a string a stranger wrote to a shell, or opens a microphone
/// because a page asked. So the refusals are the tests; the happy path gets
/// one case and the refusals get eleven.
final class DeepLinkTests: XCTestCase {

    private func url(_ s: String) -> URL { URL(string: s)! }
    private let always: (String) -> Bool = { _ in true }
    private let never: (String) -> Bool = { _ in false }

    // MARK: - Parsing

    func testDiscussCarriesSessionAndRef() {
        XCTAssertEqual(
            DeepLink.parse(url("tranquilitybase://discuss?session=abc&ref=/tmp/p.html")),
            .discuss(session: "abc", ref: "/tmp/p.html"))
    }

    /// The rename must not strand pages already on disk.
    func testBothSchemesMeanTheSameThing() {
        XCTAssertEqual(DeepLink.parse(url("voicedispatch://discuss?session=abc")),
                       DeepLink.parse(url("tranquilitybase://discuss?session=abc")))
    }

    func testTheOtherActionsStillParse() {
        XCTAssertEqual(DeepLink.parse(url("tranquilitybase://hear?session=a")), .hear(session: "a"))
        XCTAssertEqual(DeepLink.parse(url("tranquilitybase://reply?session=a")), .reply(session: "a"))
        XCTAssertEqual(DeepLink.parse(url("tranquilitybase://show")), .show)
        XCTAssertEqual(DeepLink.parse(url("tranquilitybase://launch?cmd=x")), .unknown("launch"))
    }

    /// An empty value is the same as no value: `?session=` must not resolve to
    /// a session named "".
    /// The connect link means "begin" and nothing else.
    ///
    /// The rejected design had it carrying a token and a hub address, which is
    /// the app taking its credential and the address of its archive from
    /// whatever page fired the URL. A scheme is open to the whole web, so a
    /// link that CAN carry those is a link somebody else can aim. Parsing
    /// drops every parameter, so even a link that carries them hands the app
    /// nothing to act on.
    /// `new` is a verb with no object, like `connect`: the agent comes from
    /// Settings, never from the link.
    func testNewCarriesNothingAndParses() {
        XCTAssertEqual(DeepLink.parse(URL(string: "tbdev://new")!), .new)
        XCTAssertEqual(DeepLink.parse(URL(string: "tranquilitybase://new?agent=opencode&dir=/tmp")!), .new,
                       "parameters on the link are ignored, not honoured")
    }

    func testConnectCarriesNothing() {
        XCTAssertEqual(DeepLink.parse(URL(string: "tranquilitybase://connect")!), .connect)
        XCTAssertEqual(DeepLink.parse(URL(string:
            "tranquilitybase://connect?token=hq_stolen&base=https://evil.example.test&code=x")!),
            .connect)
        XCTAssertEqual(DeepLink.parse(URL(string: "voicedispatch://connect")!), .connect)
    }

    func testEmptyParametersAreAbsent() {
        XCTAssertEqual(DeepLink.parse(url("tranquilitybase://discuss?session=&ref=")),
                       .discuss(session: nil, ref: nil))
    }

    // MARK: - Discuss routing

    /// The page's button is the grid row's tap (ruled 9 Sep). The row's own
    /// verb maps onto the deep link one for one, whatever the store says
    /// about completed turns.
    func testDiscussDoesWhatTheRowTapDoes() {
        for hasTurn in [true, false] {
            XCTAssertEqual(
                DeepLink.discussDestination(rowAction: .announce, lamp: .ready, hasCompletedTurn: hasTurn),
                .conversationCard)
            // Amber is the one lamp that goes straight to the agent (15 Sep).
            XCTAssertEqual(
                DeepLink.discussDestination(rowAction: .goToAgent, lamp: .fault, hasCompletedTurn: hasTurn),
                .agentTerminal)
            // Blue with a completed turn reads the card; with none, the terminal.
            XCTAssertEqual(
                DeepLink.discussDestination(rowAction: .goToAgent, lamp: .working, hasCompletedTurn: hasTurn),
                hasTurn ? .conversationCard : .agentTerminal)
            // A stopped turn is the one tap Discuss does not repeat (ruling 6,
            // 30 Nov 2026): it reads the card, or opens the terminal.
            XCTAssertEqual(
                DeepLink.discussDestination(rowAction: .continueTurn, lamp: .fault, hasCompletedTurn: hasTurn),
                hasTurn ? .conversationCard : .agentTerminal)
            // A row with no door refuses, whatever lamp it wears.
            for lamp: Lamp in [.ready, .working, .running, .fault] {
                XCTAssertEqual(
                    DeepLink.discussDestination(rowAction: RowActionNone.value, lamp: lamp,
                                                hasCompletedTurn: hasTurn),
                    .refused)
            }
        }
    }

    /// The 14 Sep incident: an alive, idle agent whose turn had been dismissed.
    /// Its row is quiet (`.running`), the grid's tap says GO TO AGENT, and
    /// Discuss opened a tmux pane three times. A quiet row with a completed
    /// turn reads the card; a quiet row with nothing recorded is still the
    /// terminal, because there is nothing to read.
    func testDiscussOnAQuietLiveRowReadsTheCard() {
        let row = SessionRow(id: "f8a08ca3-3bcf-45ba-b08b-00d441e0a62f", name: "Tranquility Base setup",
                             aux: "", lamp: .running)
        XCTAssertEqual(SessionRow.action(for: row), .announce)
        XCTAssertEqual(
            DeepLink.discussDestination(rowAction: SessionRow.action(for: row), lamp: row.lamp,
                                        hasCompletedTurn: true),
            .conversationCard)
        XCTAssertEqual(
            DeepLink.discussDestination(rowAction: SessionRow.action(for: row), lamp: row.lamp,
                                        hasCompletedTurn: false),
            .conversationCard)
    }

    /// The 9 Sep incident: a finished Codex agent, exited, directory still
    /// there. Its row was unlit and revivable, so Discuss revived it.
    ///
    /// Ruling 7, 30 Nov 2026: that row keeps its green lamp with no process,
    /// so Discuss reads its card as it does for any green row. The card's Go
    /// to Agent and a reply both start the process, so the card has its way
    /// back to the agent.
    func testDiscussOnAFinishedAgentWhoseProcessIsGoneReadsItsCard() {
        let row = SessionRow(id: "01a08325-f673-7a93-b788-cd6ea74317f4",
                             name: "Run Paseo", aux: "01a08325",
                             lamp: .ready, read: .opened, hasRecordedTurn: true)
        XCTAssertEqual(SessionRow.action(for: row), .announce)
        XCTAssertEqual(
            DeepLink.discussDestination(rowAction: SessionRow.action(for: row), lamp: row.lamp,
                                        hasCompletedTurn: true),
            .conversationCard)
        // The same agent with its lamp off is the same row to Discuss.
        let off = row.switchedOffCopy()
        XCTAssertEqual(
            DeepLink.discussDestination(rowAction: SessionRow.action(for: off), lamp: off.lamp,
                                        hasCompletedTurn: true),
            .conversationCard)
    }

    /// Ruling 6, 30 Nov 2026: Discuss on a stopped-turn row never continues
    /// it. The tap on that amber row continues the turn (ruling 4), and
    /// Discuss is not the tap. It reads the card when there is a turn to
    /// read, and opens the terminal when there is not.
    func testDiscussOnAStoppedTurnNeverContinuesIt() {
        let row = SessionRow(id: "2f418551-0000-4000-8000-000000000000",
                             name: "stopped by the restart", aux: "stopped mid-turn",
                             lamp: .fault, hasRecordedTurn: true,
                             fault: SessionRow.Fault(kind: .agentRestarted, reason: "stopped mid-turn"))
        XCTAssertEqual(SessionRow.action(for: row), .continueTurn)
        XCTAssertEqual(
            DeepLink.discussDestination(rowAction: SessionRow.action(for: row), lamp: row.lamp,
                                        hasCompletedTurn: true),
            .conversationCard)
        XCTAssertEqual(
            DeepLink.discussDestination(rowAction: SessionRow.action(for: row), lamp: row.lamp,
                                        hasCompletedTurn: false),
            .agentTerminal)
        // An ordinary amber is unchanged: the terminal, turn or no turn.
        let asking = SessionRow(id: "a", name: "a", aux: "needs input", lamp: .fault,
                                hasRecordedTurn: true)
        for hasTurn in [true, false] {
            XCTAssertEqual(
                DeepLink.discussDestination(rowAction: SessionRow.action(for: asking), lamp: asking.lamp,
                                            hasCompletedTurn: hasTurn),
                .agentTerminal)
        }
    }

    /// No row at all keeps the 7 Sep fallback: a recorded turn is still a
    /// card worth reading; nothing recorded is the invitation.
    func testDiscussWithoutARowFallsBackOnTheStore() {
        XCTAssertEqual(
            DeepLink.discussDestination(rowAction: nil, lamp: nil, hasCompletedTurn: true),
            .conversationCard)
        XCTAssertEqual(
            DeepLink.discussDestination(rowAction: nil, lamp: nil, hasCompletedTurn: false),
            .invitation)
    }

    /// `RowAction.none` is a real case and Swift's `Optional.none` is a
    /// different one; spelled out so the test cannot silently pass nil.
    private enum RowActionNone {
        static let value: SessionRow.RowAction? = .some(SessionRow.RowAction.none)
    }

    // MARK: - The artifact, which is where a shell is downstream

    func testAnExistingAbsolutePathSurvives() {
        XCTAssertEqual(DeepLink.subject(from: "/tmp/plan.html", exists: always),
                       .file("/tmp/plan.html"))
    }

    /// The load-bearing check: a page can write any string into a URL, but it
    /// cannot put a file on your disk.
    func testAPathThatIsNotOnDiskIsRefused() {
        XCTAssertNil(DeepLink.subject(from: "/tmp/nope.html", exists: never))
    }

    func testQuotesAndEscapesAreRefusedEvenWhenTheFileExists() {
        for hostile in ["/tmp/a';rm -rf ~;'.html",
                        "/tmp/a\".html",
                        "/tmp/a\\.html",
                        "/tmp/`whoami`.html",
                        "/tmp/$HOME.html"] {
            XCTAssertNil(DeepLink.subject(from: hostile, exists: always),
                         "accepted \(hostile)")
        }
    }

    /// The only forbidden character that can arrive invisibly, and the one that
    /// would end the command and start another.
    func testANewlineIsRefused() {
        XCTAssertNil(DeepLink.subject(from: "/tmp/a\nrm -rf ~\n.html", exists: always))
    }

    /// The app's working directory is wherever it was launched from, which is
    /// not where the page lives — a relative path names something else.
    func testRelativePathsAreRefused() {
        XCTAssertNil(DeepLink.subject(from: "../../etc/passwd", exists: always))
        XCTAssertNil(DeepLink.subject(from: "plan.html", exists: always))
    }

    func testTildeExpandsAgainstHome() {
        XCTAssertEqual(
            DeepLink.subject(from: "~/Documents/p.html", home: "/Users/x", exists: always),
            .file("/Users/x/Documents/p.html"))
    }

    func testNothingNamedIsRefused() {
        XCTAssertNil(DeepLink.subject(from: nil, exists: always))
        XCTAssertNil(DeepLink.subject(from: "", exists: always))
    }

    /// A space is ordinary in a macOS path and must NOT be refused — the
    /// negative case for the refusal rules above. It is safe because the whole
    /// prompt is single-quoted.
    func testAnOrdinaryPathWithSpacesIsAccepted() {
        XCTAssertEqual(
            DeepLink.subject(from: "/Users/x/Deep Research/plan.html", exists: always),
            .file("/Users/x/Deep Research/plan.html"))
        let prompt = DeepLink.openingPrompt(for: .file("/Users/x/Deep Research/plan.html"))
        XCTAssertNotNil(DeepLink.openingCommand(base: "claude", prompt: prompt))
    }

    // MARK: - The command

    func testTheCommandQuotesTheWholePrompt() {
        let prompt = DeepLink.openingPrompt(for: .file("/tmp/plan.html"))
        let command = DeepLink.openingCommand(base: "claude --x", prompt: prompt)
        XCTAssertEqual(command, "claude --x '\(prompt)'")
        XCTAssertTrue(command!.contains("/tmp/plan.html"))
    }

    /// Belt to the artifact check's braces: even if a hostile string reached
    /// the prompt by some other route, no command is built from it.
    func testNoCommandIsBuiltFromAHostilePrompt() {
        XCTAssertNil(DeepLink.openingCommand(base: "claude", prompt: "go '; rm -rf ~; '"))
    }

    // MARK: - The hosted case

    /// A page someone else published names its own address, because its footer
    /// has been stripped of any local path. This is the whole public loop.
    func testAHostedPageNamesItsOwnURL() {
        XCTAssertEqual(
            DeepLink.subject(from: "https://hq-rendition.vercel.app/2026-08-10-plan/",
                             exists: never),
            .page("https://hq-rendition.vercel.app/2026-08-10-plan/"))
    }

    /// A URL cannot be checked for existence, so it is constrained by shape.
    func testOnlyHttpsAndOnlyWithAHost() {
        for bad in ["http://example.com/p",           // plaintext
                    "https://",                        // no host
                    "file:///etc/passwd",
                    "javascript:alert(1)",
                    "data:text/html,<script>",
                    "ftp://example.com/x"] {
            XCTAssertNil(DeepLink.subject(from: bad, exists: always), "accepted \(bad)")
        }
    }

    /// A URL carrying a password does not belong in a card, a command line, or
    /// the clipboard — and the invitation puts it in all three.
    func testCredentialsInAURLAreRefused() {
        XCTAssertNil(DeepLink.subject(from: "https://user:pw@example.com/p", exists: never))
    }

    func testAnAbsurdlyLongURLIsRefused() {
        let long = "https://example.com/" + String(repeating: "a", count: 4000)
        XCTAssertNil(DeepLink.subject(from: long, exists: never))
    }

    /// The hosted case opens where a new agent opens: the page belongs to no
    /// directory here, and home is not the answer (14 Sep 2026).
    func testAHostedPageStartsInTheWorkspace() {
        let subject = DeepLink.subject(from: "https://example.com/a/plan/", exists: never)
        XCTAssertEqual(subject?.directory, AgentDefaults.fallbackDirectory)
        XCTAssertNotEqual(subject?.directory, NSHomeDirectory())
        XCTAssertEqual(subject?.name, "example.com/plan")
    }

    func testTheHostedCommandIsStillQuoted() {
        let prompt = DeepLink.openingPrompt(for: .page("https://example.com/p/"))
        let command = DeepLink.openingCommand(base: "claude", prompt: prompt)
        XCTAssertEqual(command, "claude '\(prompt)'")
    }

    // MARK: - The manager's speak-only verbs (19 Sep)

    func testRungCarriesSessionAndKind() {
        XCTAssertEqual(
            DeepLink.parse(url("tranquilitybase://rung?session=abc&kind=solution")),
            .rung(session: "abc", kind: "solution"))
        XCTAssertEqual(DeepLink.parse(url("tranquilitybase://rung")), .rung(session: nil, kind: nil))
    }

    func testSayCarriesTextAndCapsIt() {
        XCTAssertEqual(
            DeepLink.parse(url("tranquilitybase://say?session=abc&text=Tests%20are%20green")),
            .say(session: "abc", text: "Tests are green"))
        let long = String(repeating: "a", count: DeepLink.sayLimit + 50)
        guard case let .say(_, text) = DeepLink.parse(url("tranquilitybase://say?session=abc&text=\(long)"))
        else { return XCTFail("expected say") }
        XCTAssertEqual(text?.count, DeepLink.sayLimit)
    }

    func testMuteParsesAndCarriesNothing() {
        XCTAssertEqual(DeepLink.parse(url("tranquilitybase://mute")), .mute)
        XCTAssertEqual(DeepLink.parse(url("tranquilitybase://mute?session=abc")), .mute)
    }
}
