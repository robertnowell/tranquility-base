import Foundation

/// What a page is allowed to ask this app to do, and on what terms.
///
/// A deep link is the one control surface this app exposes to the open web:
/// ANY page in a browser can fire one, and the only thing standing in front of
/// it is the browser's own "open Tranquility Base?" sheet. So the rules are
/// stricter here than anywhere else in the app, and they are HERE — in Core,
/// as pure functions over strings — rather than inside the AppKit handler,
/// because the handler needs a window server and cannot be tested, while this
/// is the part that has to be right.
///
/// Two standing rules, and everything below enforces one of them:
///
/// 1. **No deep link may record, send, or type.** Speaking and raising a panel
///    are safe: you can hear what happened and you can see who asked. Opening a
///    microphone from a URL is a page deciding you had something to say, and the
///    browser's consent sheet is consent to open an app, not consent to be
///    recorded. `discuss` does exactly what a tap on that agent's grid row
///    does (ruled 9 Sep): a green row is read aloud, a live row opens its
///    terminal, a dead row is revived. None of those record, send, or type.
///    `reply` ARMS: it puts the target in front of you and waits for a
///    gesture you make yourself (ruled 11 Aug). Neither ever opens the
///    microphone.
/// 2. **A page's strings never reach a shell.** The invitation builds a command
///    out of the subject the page names, which arrives from the URL. It is
///    interpolated through AppleScript INTO a shell, so two quoting layers have
///    to hold at once. `subject(from:exists:)` refuses anything that could make
///    either of them slip.
///
/// A subject is one of exactly two things, and the difference is where the page
/// came from. A LOCAL page names a file, and that file must already exist on
/// this disk — which alone kills the injection class, since an attacker's
/// string has to name something you already have. A HOSTED page cannot name a
/// local file (it lives on someone else's machine, and its own footer has been
/// stripped of any path by the publisher), so it names its own https URL. That
/// cannot be checked for existence, so it is constrained by shape instead:
/// https only, no credentials, no forbidden characters, and a length cap.
public enum DeepLink {

    /// Where "Discuss with agent" can honestly land.
    ///
    /// The page's button is the grid row's tap, reached from a different
    /// surface (ruled 9 Sep). The 7 Sep rule before it routed on "has a
    /// completed turn" before it ever read liveness, so a report whose agent
    /// had finished and exited opened a card with no way back to the agent:
    /// no GO TO AGENT (no pid), no revive (the card has no such door), and a
    /// reply that failed after the readiness grace. Tapping the same row in
    /// the grid revived it. Two verbs for one intent, and the page's was the
    /// one that could not finish the job.
    ///
    /// So the row decides. `SessionRow.action(for:)` is the grid's own rule,
    /// and this maps its answer onto the deep link's outcomes one for one:
    /// green announces, amber opens the terminal, and a remote row with no
    /// door refuses out loud, exactly as the grid's tap does. A row never
    /// says whether a process exists (ruling 6, 30 Nov 2026): the act starts
    /// one. A session with no row at all (out of the scan window, headless,
    /// or never on this Mac) keeps the 7 Sep fallback: a recorded turn is
    /// still a card worth reading, and nothing recorded is the invitation.
    public enum DiscussDestination: Equatable {
        case conversationCard
        case agentTerminal
        /// The agent's own page, for one that has no pane of ours.
        case agentPage(URL)
        /// The agent's own program on this Mac, for one that has no pane of ours.
        case agentShell(String, directory: String)
        /// The agent's own pane on this app's tmux socket.
        case agentPane(String)
        case refused
        case invitation
    }

    /// Amended 14 Sep: a QUIET live row with a completed turn opens the card.
    /// The 9 Sep amendment was measured on a dead agent and its sentence
    /// ("every other live lamp opens the terminal") rewrote the quiet-alive
    /// case with it. Measured 14 Sep 16:15 on `gary-first-run.html`: the
    /// agent was alive and idle, its turn had been dismissed, and three
    /// clicks on Discuss each focused a tmux pane instead of reading the
    /// turn. The card has GO TO AGENT, so nothing is lost by landing there;
    /// working and fault still open the terminal, because there is no
    /// finished turn to read (working) or the terminal is where the fault
    /// is (amber). `lamp` is the row's own; nil when there is no row.
    public static func discussDestination(rowAction: SessionRow.RowAction?,
                                          lamp: Lamp?,
                                          hasCompletedTurn: Bool) -> DiscussDestination {
        switch rowAction {
        case .announce:  return .conversationCard
        // Ruled 15 Sep: only amber goes straight to the agent. Any other
        // live row with a completed turn reads the card, which carries GO TO
        // AGENT; with nothing recorded, the terminal is all there is.
        case .goToAgent: return lamp != .fault && hasCompletedTurn ? .conversationCard : .agentTerminal
        // Discuss on a remote agent opens where the agent lives. Same
        // destination in meaning as a terminal, different door, and the enum
        // says which so no caller has to ask what kind of agent it was.
        case .openPage(let url): return .agentPage(url)
        case .openShell(let command, let directory): return .agentShell(command, directory: directory)
        case .attachPane(let name): return .agentPane(name)
        // A turn that a restart stopped (ruling 4). Discuss is not the tap:
        // it must not continue the turn by itself. It opens what there is to
        // read, or the agent, and Go to Agent starts the process.
        case .continueTurn: return hasCompletedTurn ? .conversationCard : .agentTerminal
        case .none?:     return .refused
        case nil:        return hasCompletedTurn ? .conversationCard : .invitation
        }
    }

    public enum Action: Equatable {
        /// The action a generated page carries: put me in front of the agent
        /// that wrote this. `ref` is the page itself.
        case discuss(session: String?, ref: String?)
        /// The agent's own page: everything it has done, and everything it has
        /// made. `ref` rides along so a session this Mac has never seen still
        /// gets the invitation rather than silence.
        case home(session: String?, ref: String?)
        case hear(session: String?)
        case reply(session: String?)
        /// The manager's two speak-only verbs (19 Sep). `rung` reads one rung of
        /// the session's stored ladder in the session's own voice; `say` speaks
        /// a short text in that voice. Both obey rule 1: they speak, and nothing
        /// else. The text is spoken, never typed and never shelled; it is capped
        /// and sanitized on the way to the synthesizer like any spoken line.
        case rung(session: String?, kind: String?)
        case say(session: String?, text: String?)
        /// Mute: stop whatever is being spoken. The one verb that makes the app
        /// quieter, so it needs no argument and can do no harm.
        case mute
        case show
        /// "Start a session", the same verb as the panel's button and the
        /// status menu's item, with the agent Settings has selected. Carries
        /// no parameters for the reason `connect` gives: a link that could
        /// name an agent or a directory would be the app taking a launch
        /// target from whatever page opened it. It exists because the button
        /// and the menu are the only two doors to a launch, and neither is
        /// reachable from a script, a drill or the hub without synthetic input,
        /// which collides with a live dictation (ruled 11 Sep).
        case new
        /// "Start connecting this Mac to the hub."
        ///
        /// It carries NO parameters, and that is the design rather than an
        /// omission. The obvious shape for this verb was a token and a hub
        /// address in the link, which would have been the app taking both its
        /// credential and the address of its archive from whatever page
        /// happened to fire the URL. A scheme is open to the entire web and
        /// cannot be owned (LaunchServices picks among every app that claims
        /// it), so that link is a pointer somebody else gets to aim.
        ///
        /// This one means only "begin". The app supplies its own code and its
        /// own host, and the hand-back happens over HTTPS between the app and
        /// the hub, where no page can reach it. See `HubPairing`.
        case connect
        /// "Show this hub page in the Hub window" (29 Sep 2026, hf-o8t.4):
        /// how `hq-open` reaches the app instead of the browser. Any page can
        /// fire it, so the address is only ever a hub address: HubWindow.show
        /// refuses anything else, and a refused one opens nothing.
        case hub(URL?)
        case unknown(String)
    }

    /// The scheme is deliberately not inspected. `tranquilitybase` is the app's
    /// name and `voicedispatch` is what it used to be called; both are
    /// registered, both mean the same thing, and a page written a month ago
    /// must not stop working because the app was renamed.
    public static func parse(_ url: URL) -> Action {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        func value(_ name: String) -> String? {
            let raw = items?.first(where: { $0.name == name })?.value
            return (raw?.isEmpty ?? true) ? nil : raw
        }
        switch url.host ?? "" {
        case "discuss": return .discuss(session: value("session"), ref: value("ref"))
        case "home":    return .home(session: value("session"), ref: value("ref"))
        case "hear":    return .hear(session: value("session"))
        case "rung":    return .rung(session: value("session"), kind: value("kind"))
        case "mute":    return .mute
        case "say":     return .say(session: value("session"),
                                    text: value("text").map { String($0.prefix(sayLimit)) })
        case "reply":   return .reply(session: value("session"))
        case "show":    return .show
        case "connect": return .connect
        case "hub":     return .hub(value("url").flatMap(URL.init(string:)))
        case "new":     return .new
        case let other: return .unknown(other)
        }
    }

    /// The longest text `say` will carry. A manager line is thirty words; this
    /// is room for a whole rung and nothing like a document.
    public static let sayLimit = 600

    /// Characters that cannot appear in an artifact path the invitation is
    /// willing to build a command from.
    ///
    /// The quote pair is the obvious one: the path lands inside single quotes
    /// in a shell command, which itself lands inside a double-quoted AppleScript
    /// literal. A backslash is AppleScript's own escape and would corrupt the
    /// literal before the shell ever sees it. A backtick and a dollar are
    /// inert inside single quotes today — and are refused anyway, because the
    /// cost of refusing is one clipboard fallback and the cost of being wrong
    /// is a command someone else wrote.
    static let forbidden: Set<Character> = ["'", "\"", "\\", "`", "$"]

    /// What a page is about: a file on this disk, or the page's own address.
    public enum Subject: Equatable {
        /// An absolute path that exists on this Mac. The local case.
        case file(String)
        /// An https URL. The hosted case — a page someone else published, whose
        /// footer carries no session and no path because the publisher removed
        /// them. A fresh agent can still read it, which is the whole point.
        case page(String)

        /// What the invitation calls it.
        public var name: String {
            switch self {
            case .file(let path): return (path as NSString).lastPathComponent
            case .page(let url):
                return URL(string: url)?.host.map { host in
                    let tail = URL(string: url)?.lastPathComponent ?? ""
                    return tail.isEmpty || tail == "/" ? host : "\(host)/\(tail)"
                } ?? url
            }
        }

        /// Where a session about it should start. A hosted page belongs to no
        /// directory here, so it opens where a new agent opens: the app's folder
        /// (`AgentDefaults.fallbackDirectory`). It was home until 14 Sep 2026,
        /// the same home that met a new Mac with a cascade of permission
        /// dialogs; the same ruling covers both doors.
        public var directory: String {
            switch self {
            case .file(let path): return (path as NSString).deletingLastPathComponent
            case .page: return AgentDefaults.fallbackDirectory
            }
        }

        public var reference: String {
            switch self { case .file(let s): return s; case .page(let s): return s }
        }
    }

    /// The longest URL the invitation will carry. Well past any real page URL,
    /// and short enough that a command line cannot be padded out with one.
    static let maxURLLength = 2048

    /// The subject a page names — or nil, which is a complete answer.
    ///
    /// `exists` is injected so this stays a pure function under test. In the app
    /// it is `FileManager.fileExists`, and for the local case it is the
    /// load-bearing check: a page can put any string in a URL, but it cannot put
    /// a file on your disk.
    public static func subject(from ref: String?,
                               home: String = NSHomeDirectory(),
                               exists: (String) -> Bool) -> Subject? {
        guard let ref, !ref.isEmpty, ref.count <= maxURLLength else { return nil }
        // Control characters first: a newline would end the shell command and
        // begin another one, and it is the only forbidden character that can
        // arrive invisibly.
        guard !ref.contains(where: { $0.unicodeScalars.contains { CharacterSet
            .controlCharacters.contains($0) } }) else { return nil }
        guard !ref.contains(where: { forbidden.contains($0) }) else { return nil }

        if ref.lowercased().hasPrefix("https://") {
            // Shape, since existence cannot be checked. A host is required —
            // "https:///etc" names nothing — and credentials are refused
            // outright: a URL carrying a password is not something to put in a
            // card, a command line, or the clipboard.
            guard let url = URL(string: ref), let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil else { return nil }
            return .page(ref)
        }
        // Anything else that looks like a scheme is refused by name rather than
        // by omission: http (plaintext), file, javascript, data — a page gets
        // to name a local path or its own secure address, and nothing else.
        guard !ref.contains("://") else { return nil }

        let path = ref.hasPrefix("~") ? home + String(ref.dropFirst()) : ref
        // Relative paths have no meaning here: the app's working directory is
        // wherever it was launched from, which is not where the page lives.
        guard path.hasPrefix("/"), exists(path) else { return nil }
        return .file(path)
    }

    /// What the new session opens holding. Built from a path that has already
    /// passed `artifact(from:exists:)`; passing anything else is a programming
    /// error, so this asserts rather than sanitizing twice.
    public static func openingPrompt(for subject: Subject,
                                     hubHost: String? = HubApp.baseURL?.host) -> String {
        // A hub page is behind a sign-in, so "read this URL" on its own sends
        // the agent to a 401 and the session opens by reporting that it could
        // not read the thing it was started for. The Mac holds the credential
        // already; `tbase read` is how it reaches it without the token
        // passing through this prompt. Named only for the hub's own host,
        // because for any other page a plain fetch is the right instruction
        // and naming a local command would be noise.
        let how: String
        if case .page(let url) = subject, let hubHost, !hubHost.isEmpty,
           URL(string: url)?.host?.lowercased() == hubHost.lowercased() {
            // No backticks, and nothing else from `forbidden`. This string is
            // single-quoted into a shell inside a double-quoted AppleScript
            // literal, and openingCommand refuses the whole prompt if one
            // appears: the session would still open, silently blank, with the
            // prompt only on the clipboard. A quoting slip here does not fail
            // loudly, it degrades.
            how = "Run: tbase read \(url)  (the page is behind a sign-in, and "
                + "that is how this Mac reads it.) Then: "
        } else {
            how = "Read \(subject.reference) — "
        }
        return how + "I want to talk about it. "
            + "Start by telling me what it is and where it stands."
    }

    /// The launch command, single-quoted for the shell. Nil is not a failure:
    /// it means the session should start blank with the prompt on the
    /// clipboard, which is a small loss next to a window of shell errors being
    /// the first thing a new user sees.
    public static func openingCommand(base: String, prompt: String) -> String? {
        guard !prompt.contains(where: { forbidden.contains($0) }) else { return nil }
        return "\(base) '\(prompt)'"
    }
}
