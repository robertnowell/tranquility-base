import XCTest
@testable import TranquilityCore

/// 16 Dec 2026: Go to Agent on a signed-out account starts the sign-in
/// itself. The screens are the ones Claude Code 2.1.348 drew in a scratch
/// profile with no sign-in, copied from `tmux capture-pane -p`.
final class SignInStartTests: XCTestCase {
    private let rule = String(repeating: "─", count: 60)

    private var signedOutPrompt: String { """
        ❯ an earlier message of the person
          ⎿  An earlier answer

        \(rule)
        ❯\u{00A0}
        \(rule)
          ⏵⏵ bypass permissions on (shift+tab to cycle) · ← for agents        Not logged in · run /login
                                                                       ◐ medium · /effort
        """ }

    private let chooser = """
        ❯ /login
        ────────────────────────────────
          Login

          Claude Code can be used with your Claude subscription or billed based on API usage through your Console account.

          Select login method:

          ❯ 1. Claude account with subscription · Individual, Team, or Enterprise
            2. Anthropic Console account · API usage billing
            3. 3rd-party platform · Bedrock, Microsoft Foundry, Google Vertex AI

          esc to cancel
        """

    private let browser = """
        ❯ /login
        ────────────────────────────────
          Login

          Browser didn't open? Use the URL below to sign in (c to copy)

        https://claude.ai/oauth/authorize?code=true

          Paste code here if prompted
          >
          esc to cancel
        """

    func testEachMeasuredScreenIsRead() {
        XCTAssertEqual(SignInStart.read(signedOutPrompt), .prompt)
        XCTAssertEqual(SignInStart.read(chooser), .chooser(stepsToSubscription: 0))
        XCTAssertEqual(SignInStart.read(browser), .browser)
        XCTAssertEqual(SignInStart.read(""), .other)
    }

    /// The footer is the witness. A signed-in agent has the same prompt and
    /// no such footer, and an old "Please run /login" above it is history.
    func testASignedInAgentIsNotAPromptForSignIn() {
        let signedIn = signedOutPrompt.replacingOccurrences(of: "Not logged in · run /login", with: "")
        XCTAssertEqual(SignInStart.read(signedIn), .other)
        let history = "  ⎿  Login expired · Please run /login\n" + signedIn
        XCTAssertEqual(SignInStart.read(history), .other)
    }

    func testWordsInThePromptAreThePersons() {
        let draft = signedOutPrompt.replacingOccurrences(of: "❯\u{00A0}\n", with: "❯\u{00A0}half a thought\n")
        XCTAssertEqual(SignInStart.read(draft), .draft)
    }

    /// The real agent of 16 Dec, after it answered a message with "Login
    /// expired": its prompt held the harness's hint, drawn dim. The first key
    /// replaces a hint, so it is an empty prompt. The line is its own, with
    /// styling, from `capture-pane -e`.
    func testAHintInThePromptIsNotADraft() {
        let hinted = "\u{1B}[39m❯\u{00A0}\u{1B}[2mOnce fixed, resend your message\u{1B}[0m"
        let footer = "\u{1B}[39m  \u{1B}[38;5;211m⏵⏵ bypass permissions on\u{1B}[38;5;248m (shift+tab to cycle)"
            + "\u{1B}[39m          \u{1B}[38;5;211mNot logged in · run /login\u{1B}[39m"
        let line = "\u{1B}[38;5;244m\(rule)"
        let screen = ["∷ Login expired · Please run /login", line, hinted, line, footer].joined(separator: "\n")
        XCTAssertEqual(SignInStart.read(screen), .prompt)
        let typed = screen.replacingOccurrences(of: "\u{1B}[2mOnce fixed, resend your message\u{1B}[0m",
                                                with: "half a thought")
        XCTAssertEqual(SignInStart.read(typed), .draft)
        // The same hint in a pane that has the keyboard: the cursor is drawn
        // reversed over its first letter. Measured on 2.1.348.
        let focused = screen.replacingOccurrences(
            of: "\u{1B}[2mOnce fixed, resend your message\u{1B}[0m",
            with: "\u{1B}[7mO\u{1B}[0;2mnce fixed, resend your message\u{1B}[0m")
        XCTAssertEqual(SignInStart.read(focused), .prompt)
        // One typed letter under the cursor is a draft, and so is a draft
        // with the cursor in it.
        XCTAssertFalse(SignInStart.isHint("\u{1B}[7mx\u{1B}[0m"))
        XCTAssertFalse(SignInStart.isHint("ha\u{1B}[7ml\u{1B}[0mf"))
        // A short conversation leaves the bottom of a tall pane empty.
        XCTAssertEqual(SignInStart.read(screen + String(repeating: "\n", count: 30)), .prompt)
        // Without styling the hint cannot be told from a draft, so it is one.
        XCTAssertEqual(SignInStart.read(SignInStart.plain(screen)), .draft)
        XCTAssertEqual(SignInStart.plain("\u{1B}]8;id=1;https://a.test\u{1B}\\link\u{1B}]8;;\u{1B}\\"), "link")
    }

    /// The selection is walked to the subscription row, wherever a later
    /// version puts either. A chooser with no such row is left alone.
    func testTheChooserIsMeasuredFromItsOwnRows() {
        let moved = chooser
            .replacingOccurrences(of: "❯ 1. Claude", with: "  1. Claude")
            .replacingOccurrences(of: "  2. Anthropic", with: "❯ 2. Anthropic")
        XCTAssertEqual(SignInStart.read(moved), .chooser(stepsToSubscription: -1))
        let renamed = chooser.replacingOccurrences(of: "Claude account with subscription", with: "Something new")
        XCTAssertEqual(SignInStart.read(renamed), .chooser(stepsToSubscription: nil))
    }

    /// A pane played from a script of screens. Each key moves it on.
    private final class Pane {
        var screens: [String]
        var typed: [String] = []
        var pressed: [SignInStart.Key] = []
        var advanceOn: (Pane) -> Bool = { _ in true }
        init(_ screens: [String]) { self.screens = screens }
        func key() { if screens.count > 1, advanceOn(self) { screens.removeFirst() } }
        func begin(settle: TimeInterval = 2) -> SignInStart.Outcome {
            SignInStart.begin(
                read: { self.screens.first },
                type: { self.typed.append($0) },
                press: { self.pressed.append($0); if $0 == .enter { self.key() } },
                pause: { _ in }, settle: settle, step: 2, every: 0.5)
        }
    }

    func testASignedOutAgentIsTakenToTheBrowserWithNoKeyFromThePerson() {
        let pane = Pane([signedOutPrompt, chooser, browser])
        XCTAssertEqual(pane.begin(), .browserOpened)
        XCTAssertEqual(pane.typed, ["/login"])
        XCTAssertEqual(pane.pressed, [.enter, .enter])
    }

    func testTheSelectionIsMovedBeforeItIsConfirmed() {
        let moved = chooser
            .replacingOccurrences(of: "❯ 1. Claude", with: "  1. Claude")
            .replacingOccurrences(of: "  3. 3rd-party", with: "❯ 3. 3rd-party")
        let pane = Pane([signedOutPrompt, moved, browser])
        XCTAssertEqual(pane.begin(), .browserOpened)
        XCTAssertEqual(pane.pressed, [.enter, .up, .up, .enter])
    }

    func testNothingIsTypedIntoAPaneThatDoesNotSayItIsSignedOut() {
        let signedIn = Pane([signedOutPrompt.replacingOccurrences(of: "Not logged in · run /login", with: "")])
        guard case .notStarted = signedIn.begin(settle: 0) else { return XCTFail("it typed into a signed-in agent") }
        XCTAssertTrue(signedIn.typed.isEmpty && signedIn.pressed.isEmpty)

        let draft = Pane([signedOutPrompt.replacingOccurrences(of: "❯\u{00A0}\n", with: "❯ mine\n")])
        guard case .notStarted = draft.begin() else { return XCTFail("it typed over a draft") }
        XCTAssertTrue(draft.typed.isEmpty && draft.pressed.isEmpty)
    }

    func testAChooserItCannotReadIsLeftForThePerson() {
        let renamed = chooser.replacingOccurrences(of: "Claude account with subscription", with: "Something new")
        let pane = Pane([signedOutPrompt, renamed])
        XCTAssertEqual(pane.begin(), .atChooser)
        XCTAssertEqual(pane.pressed, [.enter], "only the Enter that ran /login")
    }

    func testAPaneAlreadyInASignInIsNotAskedTwice() {
        let waiting = Pane([browser])
        XCTAssertEqual(waiting.begin(), .alreadyAtBrowser)
        XCTAssertTrue(waiting.typed.isEmpty && waiting.pressed.isEmpty)

        let choosing = Pane([chooser, browser])
        XCTAssertEqual(choosing.begin(), .browserOpened)
        XCTAssertTrue(choosing.typed.isEmpty)
        XCTAssertEqual(choosing.pressed, [.enter])
    }

    func testACommandThatDrawsNothingIsReportedAsTyped() {
        let pane = Pane([signedOutPrompt])
        XCTAssertEqual(pane.begin(), .typed)
        XCTAssertEqual(pane.typed, ["/login"])
    }

    func testTheCardNamesTheAddressAndWhatIsLeftToDo() {
        let opened = "I opened Heavy metals page's terminal"
        XCTAssertEqual(
            SignInStart.card(account: "Account 2", email: "a@example.test", terminal: opened, outcome: .browserOpened),
            "Account 2 is signed out. I opened Heavy metals page's terminal and started the sign-in. "
                + "Sign in as a@example.test in your browser.")
        XCTAssertEqual(
            SignInStart.card(account: "Account 2", email: nil, terminal: opened, outcome: .notStarted("why")),
            "Account 2 is signed out. I opened Heavy metals page's terminal. Type /login there to sign in.")
        for outcome in [SignInStart.Outcome.atChooser, .typed, .alreadyAtBrowser] {
            XCTAssertTrue(SignInStart.card(account: "Account 2", email: "a@example.test",
                                           terminal: opened, outcome: outcome).contains("a@example.test"))
        }
    }
}
