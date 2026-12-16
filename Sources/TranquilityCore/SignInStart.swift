import Foundation

/// Starting the sign-in of a signed-out Claude Code agent, in its own pane.
///
/// 16 Dec 2026. The day before, Go to Agent learned to start an agent of a
/// signed-out account and open its terminal, with a card that said "Type
/// /login there". The reader's report of the first real use: "in terminal it
/// doesn't show anything until you send a message ... if we can detect login
/// required, can we take user to login flow immediately?" The terminal does
/// say it, as eight words at the far right of the footer, and nobody reads a
/// footer. So the app types the command itself.
///
/// Measured on Claude Code 2.1.348, in a scratch profile with no sign-in:
/// the resumed agent's footer reads "Not logged in · run /login"; `/login`
/// and Enter draw "Select login method:" with "Claude account with
/// subscription" under the selection mark; Enter there asks the system to
/// open the browser and draws "Paste code here if prompted".
///
/// Every key is pressed against a screen that was just read. Nothing is
/// typed into a pane whose own screen does not say it is signed out, and
/// nothing is typed over words a person left in the prompt.
public enum SignInStart {

    /// What the pane shows, as far as the sign-in is concerned.
    public enum Screen: Equatable, Sendable {
        /// Signed out, with an empty prompt. `/login` can be typed.
        case prompt
        /// Signed out, with words in the prompt. They are the person's.
        case draft
        /// The choice of sign-in. `stepsToSubscription` is the rows from the
        /// selected one to the subscription sign-in, down positive, and nil
        /// when the screen has no such row or no selection mark.
        case chooser(stepsToSubscription: Int?)
        /// The harness asked for the browser and waits for it.
        case browser
        /// Anything else: still drawing, or not a signed-out agent.
        case other
    }

    /// How far the sign-in got.
    public enum Outcome: Equatable, Sendable {
        /// The browser was asked to open. The person signs in there.
        case browserOpened
        /// The pane already waited for the browser when it was read. No key
        /// was pressed, and no browser was asked for again.
        case alreadyAtBrowser
        /// `/login` ran and the choice of sign-in is on screen. The
        /// subscription row was not found, so the choice is the person's.
        case atChooser
        /// `/login` was typed and nothing this reads followed in time.
        case typed
        /// Nothing was typed. The words are why, for the log.
        case notStarted(String)

        /// Whether the pane is in a sign-in now, which is worth a card.
        public var isSigningIn: Bool {
            if case .notStarted = self { return false }
            return true
        }
    }

    public enum Key: Equatable, Sendable { case enter, up, down }

    static let signedOutMark = "Not logged in"
    static let chooserMark = "Select login method"
    static let subscriptionMark = "Claude account with subscription"
    static let browserMarks = ["Paste code here", "Browser didn't open", "Opening browser"]
    static let promptMark: Character = "❯"

    /// The styling a terminal carries: colour and weight (CSI) and links
    /// (OSC). `capture-pane -e` keeps it, and one reading needs it.
    static let styling = try! NSRegularExpression(
        pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)")
    static let blank = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{00A0}"))

    static func plain(_ styled: String) -> String {
        styling.stringByReplacingMatches(
            in: styled, range: NSRange(styled.startIndex..., in: styled), withTemplate: "")
    }

    /// Read one screen, with or without its styling. The dialogs first: the
    /// footer can outlive them.
    public static func read(_ styled: String) -> Screen {
        let screen = plain(styled)
        if browserMarks.contains(where: screen.contains) { return .browser }
        let lines = screen.components(separatedBy: "\n").map { $0.trimmingCharacters(in: blank) }
        if screen.contains(chooserMark) {
            // The rows are "1. …", "2. …", and the selected one has the mark
            // before its number.
            let rows = lines.compactMap { line -> (selected: Bool, text: String)? in
                var text = Substring(line)
                let selected = text.first == promptMark
                if selected { text = text.dropFirst().drop(while: { $0 == " " || $0 == "\u{00A0}" }) }
                guard let dot = text.firstIndex(of: "."), dot != text.startIndex,
                      text[..<dot].allSatisfy(\.isNumber) else { return nil }
                return (selected, String(text))
            }
            guard let selected = rows.firstIndex(where: \.selected),
                  let subscription = rows.firstIndex(where: { $0.text.contains(subscriptionMark) })
            else { return .chooser(stepsToSubscription: nil) }
            return .chooser(stepsToSubscription: subscription - selected)
        }
        // The footer is the harness's own statement, and it is live: it is
        // gone after a sign-in. A "Please run /login" in the conversation
        // above is history and proves nothing about now.
        // Blank rows first: a short conversation leaves the bottom of a tall
        // pane empty.
        guard lines.filter({ !$0.isEmpty }).suffix(8)
            .contains(where: { $0.contains(signedOutMark) && $0.contains("/login") })
        else { return .other }
        // The prompt is the last line under the mark. The conversation above
        // echoes each message of the person under the same mark.
        guard let prompt = styled.components(separatedBy: "\n")
            .last(where: { plain($0).trimmingCharacters(in: blank).first == promptMark }),
              let mark = prompt.firstIndex(of: promptMark) else { return .other }
        let after = prompt[prompt.index(after: mark)...].drop(while: { $0 == " " || $0 == "\u{00A0}" })
        if plain(String(after)).trimmingCharacters(in: blank).isEmpty { return .prompt }
        // A hint of the harness is drawn dim, and the first key replaces it.
        // The real agent of 16 Dec read "Once fixed, resend your message"
        // there, after it had answered a message with "Login expired". Words
        // a person typed are not dim. Without styling the two read the same,
        // and then they are the person's.
        return isHint(String(after)) ? .prompt : .draft
    }

    /// Whether styled text is a hint: every letter dim, but for the one cell
    /// the cursor sits on, which a focused pane draws reversed over the
    /// hint's first letter. At least one letter must be dim, so a draft of
    /// one letter under the cursor is still a draft.
    static func isHint(_ styled: String) -> Bool {
        var dim = false, reversed = false
        var dimLetters = 0, cursorCells = 0
        var rest = Substring(styled)
        while let character = rest.first {
            if character == "\u{1B}", rest.dropFirst().first == "[",
               let end = rest.dropFirst(2).firstIndex(where: { ("@"..."~").contains($0) }) {
                if rest[end] == "m" {
                    let codes = rest[rest.index(rest.startIndex, offsetBy: 2)..<end]
                        .split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
                    for code in codes.isEmpty ? [0] : codes {
                        switch code {
                        case 0: dim = false; reversed = false
                        case 2: dim = true
                        case 22: dim = false
                        case 7: reversed = true
                        case 27: reversed = false
                        default: break
                        }
                    }
                }
                rest = rest[rest.index(after: end)...]
                continue
            }
            rest = rest.dropFirst()
            if character == " " || character == "\u{00A0}" { continue }
            if reversed { cursorCells += 1 } else if dim { dimLetters += 1 } else { return false }
        }
        return dimLetters > 0 && cursorCells <= 1
    }

    /// Start the sign-in. `read` is the pane's screen now, nil when it could
    /// not be read. `settle` is how long a pane that says nothing useful is
    /// asked again before each step gives up: a pane that just started is
    /// still drawing, and a pane that has run for an hour is asked once.
    public static func begin(
        read screen: () -> String?,
        type: (String) -> Void,
        press: (Key) -> Void,
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        settle: TimeInterval = 15, step: TimeInterval = 8, every: TimeInterval = 0.5
    ) -> Outcome {
        func wait(_ limit: TimeInterval, for wanted: (Screen) -> Bool) -> Screen? {
            var waited: TimeInterval = 0
            while true {
                if let now = screen().map(Self.read), wanted(now) { return now }
                guard waited < limit else { return nil }
                pause(every); waited += every
            }
        }
        // 1. A screen that says signed out, or one already in the sign-in.
        guard let first = wait(settle, for: { $0 != .other }) else {
            return .notStarted("its screen does not say that it is signed out")
        }
        switch first {
        case .draft: return .notStarted("there are words in its prompt")
        case .browser: return .alreadyAtBrowser
        case .prompt:
            type("/login")
            // The command menu draws on the first key. Enter into a menu
            // that is still drawing picks nothing.
            pause(1)
            press(.enter)
        case .chooser, .other: break
        }
        // 2. The choice of sign-in.
        guard let second = wait(step, for: {
            if case .chooser = $0 { return true }
            return $0 == .browser
        }) else { return .typed }
        if second == .browser { return .browserOpened }
        guard case .chooser(let steps?) = second else { return .atChooser }
        for _ in 0..<abs(steps) { press(steps > 0 ? .down : .up) }
        press(.enter)
        // 3. The browser.
        return wait(step, for: { $0 == .browser }) == nil ? .atChooser : .browserOpened
    }

    /// The same, against a real pane.
    public static func begin(pane: TmuxPaneAddress, settle: TimeInterval = 15) -> Outcome {
        begin(
            read: {
                // With styling: it tells a hint in the prompt from a draft.
                guard case .success(let text) = Tmux.run(
                    ["capture-pane", "-p", "-e", "-t", pane.paneId],
                    socket: pane.socketName, timeout: 3) else { return nil }
                return text
            },
            type: { Tmux.run(["send-keys", "-t", pane.paneId, "-l", $0], socket: pane.socketName) },
            press: { key in
                let name: String
                switch key {
                case .enter: name = "Enter"
                case .up: name = "Up"
                case .down: name = "Down"
                }
                Tmux.run(["send-keys", "-t", pane.paneId, name], socket: pane.socketName)
            },
            settle: settle)
    }

    /// The card after Go to Agent on a signed-out account. `terminal` names the
    /// terminal: "I opened X's terminal", or the pane when no window opened.
    public static func card(account: String, email: String?, terminal: String,
                            outcome: Outcome) -> String {
        let who = email.map { " as \($0)" } ?? ""
        let head = "\(account) is signed out. \(terminal)"
        switch outcome {
        case .browserOpened:
            return "\(head) and started the sign-in. Sign in\(who) in your browser."
        case .alreadyAtBrowser:
            return "\(head), which shows the sign-in link. Open that link and sign in\(who)."
        case .atChooser:
            return "\(head) at the sign-in choice. Pick the kind of account there, then sign in\(who)."
        case .typed:
            return "\(head) and typed /login. Finish the sign-in there\(who)."
        case .notStarted:
            return "\(head). Type /login there to sign in\(who)."
        }
    }
}
