import Foundation

/// Bring a live session to the front — the addressing half of "go to
/// session".
///
/// An agent's terminal is a tmux pane, and a pane is reached through a tmux
/// client. This app keeps ONE Terminal window with one client in it (ruled 9
/// Dec 2026: "one window. Go to Agent changes that window to the agent that
/// you ask for"). So there is one question: is that window still alive?
///
///   1. **It is, and it shows this agent.** Raise it.
///   2. **It is, and it shows another agent.** `tmux switch-client` moves its
///      client to this agent's session, and then the window is raised.
///   3. **It is not.** Open a window with `tmux attach -d`, and write down
///      which window and which client it is (`TerminalViewer`).
///
/// Until that ruling each agent had a window of its own, raised by the id
/// recorded when it was opened, and the windows piled up: 9 on the machine
/// this was written on. Terminal has no script command for a new tab
/// (measured 18 Aug, and again 3 Dec 2026 with the setting that opens new
/// windows as tabs: three of three opened as windows).
///
/// **Whether the window is alive is tmux's answer, not Terminal's.** The
/// record holds the pid of the client, and `tmux list-clients` lists only
/// clients that are running. Terminal goes on answering for a closed window
/// (14 Sep), and its title names the command it first ran, which is the
/// first agent the window ever showed and not the one it shows now.
///
/// **There is no tty matching against Terminal here, and there must never be
/// again.** Terminal reports the tty of a tab whose shell has exited, and
/// macOS recycles tty device numbers, so a tty names several tabs at once and
/// only one of them is alive. Measured 13 Sep 2026: 61 Terminal windows on
/// one machine, `/dev/ttys045` claimed by five of them, four dead. The window
/// is found by the id recorded when this app opened it. A client's tty is
/// used in one place only, as the name tmux itself gives a client it lists.
///
/// The walk over every tab is what froze the app at 192 open tabs (issue
/// 14). Nothing here walks tabs.
public enum TerminalTabFocus {
    public enum Outcome: Equatable, Sendable {
        /// The tab is selected, its window raised, Terminal activated — or,
        /// for a tmux pane, a fresh window is now attached to it.
        case focused
        /// Terminal has no usable window under the id this app recorded.
        /// Internal to the focus path: it is the signal to forget the
        /// record and open a window, and opening one never returns it.
        case tabGone
        /// Terminal did not answer inside the deadline. The tab may well
        /// still exist — the honest message is "busy", not "gone".
        case timedOut(seconds: Int)
        case failed(String)
    }

    /// Pure mapping from the script result, separated so it is testable
    /// without Terminal.
    static func outcome(
        of result: Result<String, ScriptError>, timeout: TimeInterval
    ) -> Outcome {
        switch result {
        case .success(let out) where out.contains("notfound"): return .tabGone
        case .success: return .focused
        case .failure(let e) where e.timedOut: return .timedOut(seconds: Int(timeout))
        case .failure(let e): return .failed(Self.plainWords(for: e.message))
        }
    }

    /// AppleScript's own error text, translated into the one thing the reader
    /// can act on.
    ///
    /// `-1743` is macOS refusing to let this app send Apple events to
    /// Terminal — the Automation permission. It is a SETTING, not a fault:
    /// nothing is broken, nothing was lost, and there is exactly one action
    /// that fixes it. Surfacing the raw string instead ("41:537: execution
    /// error: Not authorized to send Apple events to Terminal. (-1743)")
    /// tells a person their app is broken in a language written for whoever
    /// wrote the app.
    ///
    /// Reported 26 Aug, and it is the reason GO TO AGENT stopped working at
    /// all: the permission was revoked deliberately while testing the
    /// first-run experience and never granted back. macOS does not re-prompt
    /// once denied, so nothing would ever have asked again.
    static func plainWords(for message: String) -> String {
        guard message.contains("-1743") || message.contains("Not authorized to send Apple events")
        else { return message }
        return "Tranquility Base isn't allowed to control Terminal, so it can't open the "
            + "agent's window. Grant it under Privacy & Security › Automation, then try again."
    }

    /// Only a name shaped the way `launchTmux` actually makes one (`tb-`
    /// plus an 8-char hex session-id prefix) is ever attached to — the same
    /// posture the tty filter used to take: refuse to script
    /// anything outside the character set of the thing being addressed,
    /// rather than trust a live server's own output.
    static let sessionNameCharset = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")

    /// Every dynamic piece goes through AppleScript's own `quoted form of`
    /// rather than manual Swift-side shell escaping — the same pattern
    /// `SessionLauncher.resume()`'s `cd … && …` build already uses. `binary`
    /// and `tmuxTmpDir` are internal facts (a resolved executable path, this
    /// app's own support directory), never attacker input; `sessionName` is
    /// the one value that comes from outside this process (a live tmux
    /// server's own listing), which is why it alone is character-filtered
    /// before any script is built.
    /// Resized before attaching, always — a human window, never left at
    /// whatever size the pane was created with. Launch panes are sized wide
    /// (220×50) for TB's own capture-pane reading, which is uncomfortable to
    /// read as a terminal window and — found live, 23 Aug — can hide the
    /// exact content a human was just sent here to read below the fold. That
    /// alone would just be an annoyance; what makes it a real bug is mouse
    /// mode (on for every TB-launched pane): scrolling to see the hidden
    /// content drops the pane into tmux's copy-mode, silently, and 1/2/Enter
    /// then navigate the frozen scrollback instead of reaching the live
    /// process — a real resume-depth prompt that looked completely
    /// unresponsive because of it. `window-size manual` means the pane never
    /// resizes on its own; this is the same `resize-window` any tmux tool
    /// that creates panes headlessly and expects a human to attach later
    /// already has to call — not new machinery, just calling it.
    static let humanAttachColumns = 120
    static let humanAttachRows = 40

    static func attachScript(
        binary: String, socket: String?, tmuxTmpDir: String, sessionName: String
    ) -> String? {
        guard isSessionName(sessionName) else { return nil }
        // Built once, reused for both tmux invocations below — same pattern
        // `SessionLauncher.resume()`'s own
        // `cd … && …` build already use: every dynamic piece goes through
        // AppleScript's `quoted form of`, never manual Swift-side escaping.
        func tmuxCommand(_ args: String) -> String {
            if let socket {
                return """
                    "env TMUX_TMPDIR=" & quoted form of "\(tmuxTmpDir)" \
                    & " " & quoted form of "\(binary)" & " -L " & quoted form of "\(socket)" \
                    & " \(args) -t " & quoted form of "\(sessionName)"
                    """
            }
            return """
                quoted form of "\(binary)" & " \(args) -t " & quoted form of "\(sessionName)"
                """
        }
        let resize = tmuxCommand("resize-window -x \(humanAttachColumns) -y \(humanAttachRows)")
        // `attach -d` rather than a bare attach, and this is the whole of the
        // "two windows onto the same pane" fix (found live 23 Aug, previously
        // handled by searching Terminal for the existing client's tty and
        // raising that instead). tmux already has the verb: -d detaches every
        // other client as this one attaches, so the old window's `tmux attach`
        // exits and the window goes with it. One flag, tmux's own semantics,
        // and no tty is consulted to get there.
        let attach = tmuxCommand("attach -d")
        // The window id comes back with the "ok", because we OPENED this
        // window and that is the only moment its identity is knowable without
        // guessing. It is MEASURED, never read off `window 1`: `do script`
        // makes a new window and leaves it frontmost, but Terminal has not
        // re-ordered its windows at the instant the next line runs, so
        // `window 1` is still whatever was frontmost BEFORE the attach — a
        // different agent's window. Probed live 17 Sep, twice: `window 1`
        // answered 1028 when the new window was 1235, then 1235 when it was
        // 1237. Off by exactly one attach, every time. That id went into
        // `TerminalWindows` and every later GO TO AGENT raised somebody else's
        // session with a green "focused" (four presses at 21:23, all to
        // window 725, which was showing tb-29124722 for a card naming
        // tb-2894d1e0).
        //
        // Two measurements, neither of which depends on ordering. `do script`
        // returns the tab it created, so the window whose selected tab IS
        // that tab is the one we opened. If Terminal will not answer that,
        // the window whose id is in the list after and was not in the list
        // before is the same fact from the other side. Wrapped in a try: an
        // id we fail to read costs a future reopen, never this attach — and
        // never a wrong window, because "" is not remembered.
        return """
            tell application "Terminal"
              set idsBefore to id of windows
              activate
              set newTab to do script \(resize) & " && " & \(attach)
              set wid to ""
              try
                set wid to (id of (first window whose selected tab is newTab)) as text
              end try
              if wid is "" then
                try
                  repeat with w in (id of windows)
                    if (contents of w) is not in idsBefore then
                      set wid to (contents of w) as text
                      exit repeat
                    end if
                  end repeat
                end try
              end if
              return "ok|" & wid
            end tell
            """
    }

    /// Raise the window this app opened, by Terminal's own id.
    ///
    /// No tty, no tab walk, no search. Either the id still names a usable
    /// window or it does not, and "notfound" is a fact rather than a
    /// near-miss.
    ///
    /// **`exists` alone is not that fact.** Measured against the real
    /// Terminal, 14 Sep: a window that has been CLOSED goes on answering
    /// `exists window id N` with true, as an object reporting `tabs = 0` and
    /// `visible = false`. A window with no tabs has nothing to show, so the
    /// tab count is the honest test. `visible` would also reject a minimised
    /// window, which is somebody's real terminal.
    ///
    /// **Which agent the window shows is not asked here.** From 17 Sep to 9
    /// Dec 2026 this script also required the window's name to carry the
    /// agent's tmux session, because the name was the only evidence that the
    /// recorded id was the right window. One window now shows every agent in
    /// turn, and its name keeps the first. The evidence moved to tmux: the
    /// caller raises only after `tmux list-clients` has listed the client
    /// that was recorded with this id (`plan`).
    static func raiseScript(windowId: Int) -> String {
        """
            tell application "Terminal"
              if (exists window id \(windowId)) then
                if (count of tabs of window id \(windowId)) > 0 then
                  set index of window id \(windowId) to 1
                  activate
                  return "ok"
                end if
              end if
              return "notfound"
            end tell
            """
    }

    /// Only a name shaped the way `launchTmux` makes one is ever put in a
    /// script — the same filter `attachScript` applies, in one place.
    static func isSessionName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64
            && name.unicodeScalars.allSatisfy { sessionNameCharset.contains($0) }
    }

    /// The window id an attach reported, or nil when it did not say.
    static func windowId(fromAttach result: String) -> Int? {
        guard let bar = result.firstIndex(of: "|") else { return nil }
        return Int(result[result.index(after: bar)...]
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - The one window

    /// A tmux client, as its server lists it. Only running clients are
    /// listed, which is why this and not Terminal says whether the window is
    /// alive.
    struct Client: Equatable, Sendable {
        let pid: Int
        /// tmux's own name for the client. Passed back to tmux and nowhere
        /// else.
        let tty: String
        let session: String
    }

    static let clientFormat = "#{client_pid}\t#{client_tty}\t#{client_session}"

    /// Decode `tmux list-clients -F clientFormat`. A line that does not hold
    /// the three fields is left out: half a client is not a client.
    static func clients(from listing: String) -> [Client] {
        listing.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, let pid = Int(fields[0]),
                  !fields[1].isEmpty, !fields[2].isEmpty else { return nil }
            return Client(pid: pid, tty: String(fields[1]), session: String(fields[2]))
        }
    }

    /// The clients on a server right now. Empty when tmux does not answer or
    /// the server has none: both mean no window of ours can be reused, and
    /// opening one is always right.
    static func clients(socket: String?) -> [Client] {
        guard case .success(let listing) = Tmux.run(
            ["list-clients", "-F", clientFormat], socket: socket, timeout: 3)
        else { return [] }
        return clients(from: listing)
    }

    /// What it takes to show a session, decided from two facts: the window
    /// this app recorded and the clients the server lists.
    enum Plan: Equatable {
        /// The recorded window is alive. Move its client to the session
        /// first when it shows another one (`switchClient` is the client's
        /// tmux name), detach every other client that shows the session,
        /// then raise the window.
        case reuse(windowId: Int, switchClient: String?, detach: [String])
        /// No recorded window is alive. Open one.
        case open
    }

    static func plan(for session: String, viewer: TerminalViewer.Record?,
                     clients: [Client]) -> Plan {
        // Alive means listed, by the pid written down when the window was
        // opened. A record whose client is gone is a closed window.
        guard let viewer, let ours = clients.first(where: { $0.pid == viewer.clientPid })
        else { return .open }
        // A second view onto one pane is never left behind: `attach -d` kept
        // that true while every agent had its own window, and a window from
        // that time can still be open on this session.
        let others = clients.filter { $0.session == session && $0.pid != ours.pid }.map(\.tty)
        return .reuse(windowId: viewer.windowId,
                      switchClient: ours.session == session ? nil : ours.tty,
                      detach: others)
    }

    /// The tmux half of showing a session in the window that is already
    /// open. Returns the window to raise, or nil when a window must be
    /// opened instead.
    private static func reuseWindow(for pane: TmuxPaneAddress) -> Int? {
        let viewer = TerminalViewer.current().flatMap { $0.socket == pane.socketName ? $0 : nil }
        guard case .reuse(let windowId, let switchClient, let detach) = plan(
            for: pane.sessionName, viewer: viewer, clients: clients(socket: pane.socketName))
        else { return nil }
        if let client = switchClient {
            // The same resize an attach does first, for the same reason: the
            // pane was made wide for this app's own reading, and
            // `window-size manual` means nothing else resizes it.
            Tmux.run(["resize-window", "-x", "\(humanAttachColumns)", "-y", "\(humanAttachRows)",
                      "-t", pane.sessionName], socket: pane.socketName)
            guard case .success = Tmux.run(
                ["switch-client", "-c", client, "-t", pane.sessionName], socket: pane.socketName)
            else { return nil }
        }
        for other in detach {
            Tmux.run(["detach-client", "-t", other], socket: pane.socketName)
        }
        return windowId
    }

    /// Write down the window that was just opened and the client in it.
    ///
    /// `attach -d` detached every other client of the session, so the one
    /// client the server lists on it is the one in the new window. It takes
    /// Terminal a moment to start the shell and run the attach, so this
    /// looks a few times. With no client found nothing is recorded, and the
    /// next call opens a window again, which is right every time.
    private static func recordOpened(windowId: Int, pane: TmuxPaneAddress) {
        for _ in 0..<15 {
            if let client = clients(socket: pane.socketName)
                .first(where: { $0.session == pane.sessionName }) {
                TerminalViewer.remember(TerminalViewer.Record(
                    windowId: windowId, clientPid: client.pid, socket: pane.socketName))
                return
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// The script that opens a window on this pane, or the refusal to
    /// build one.
    private enum Opening {
        case script(String)
        case refused(Outcome)
    }

    private static func opening(for pane: TmuxPaneAddress) -> Opening {
        guard let binary = Tmux.resolveBinary() else {
            return .refused(.failed("tmux binary not found"))
        }
        guard let script = attachScript(
            binary: binary, socket: pane.socketName,
            tmuxTmpDir: Tmux.socketDirectory.path, sessionName: pane.sessionName)
        else {
            return .refused(.failed("refused to script an unexpected tmux session name: "
                + "\(pane.sessionName)"))
        }
        return .script(script)
    }

    /// Show this pane in the one window: raise it, move it to this agent, or
    /// open it.
    ///
    /// The single place a window is opened, so the launcher's two callers (a
    /// pane that needs a human, `showPane`) use the same window GO TO AGENT
    /// does.
    ///
    /// Never call from the main actor: tmux and the Apple event both block.
    @discardableResult
    public static func show(pane: TmuxPaneAddress, timeout: TimeInterval = 5) async -> Outcome {
        if let windowId = await Task.detached(operation: { reuseWindow(for: pane) }).value {
            let raised = outcome(
                of: await AppleScript.run(script: raiseScript(windowId: windowId), timeout: timeout),
                timeout: timeout)
            // `.tabGone`: tmux listed the client and Terminal has no such
            // window. The record is wrong, so it goes, and a fresh window is
            // the same answer as never having had one.
            if raised != .tabGone { return raised }
            TerminalViewer.forget()
        }
        let script: String
        switch opening(for: pane) {
        case .script(let built): script = built
        case .refused(let refusal): return refusal
        }
        let result = await AppleScript.run(script: script, timeout: timeout)
        if case .success(let out) = result, let id = windowId(fromAttach: out) {
            await Task.detached { recordOpened(windowId: id, pane: pane) }.value
        }
        return outcome(of: result, timeout: timeout)
    }

    /// The same, run synchronously, for callers already off the main actor
    /// and not in an async context: the launcher's trust-prompt watcher and
    /// `showPane`.
    @discardableResult
    public static func showSync(pane: TmuxPaneAddress) -> Outcome {
        if let windowId = reuseWindow(for: pane) {
            let raised = outcome(of: AppleScript.run(script: raiseScript(windowId: windowId)),
                                 timeout: 5)
            if raised != .tabGone { return raised }
            TerminalViewer.forget()
        }
        let script: String
        switch opening(for: pane) {
        case .script(let built): script = built
        case .refused(let refusal): return refusal
        }
        let result = AppleScript.run(script: script)
        if case .success(let out) = result, let id = windowId(fromAttach: out) {
            recordOpened(windowId: id, pane: pane)
        }
        return outcome(of: result, timeout: 5)
    }

    /// The same door for a pane addressed by NAME, on this app's socket: an
    /// OpenCode agent's screen.
    public static func focus(tmuxSession name: String, timeout: TimeInterval = 5) async -> Outcome {
        await show(pane: TmuxPaneAddress(socketName: Tmux.socketName, paneId: "",
                                         sessionName: name, paneTty: ""),
                   timeout: timeout)
    }

    /// Never call from the main actor: tmux and the one Apple event block
    /// for up to `timeout` when Terminal is busy, and a main-thread block
    /// past ~1 s trips the event-tap watchdog and silently kills the hotkeys.
    ///
    /// `tty` survives in the signature only as the caller's way of naming a
    /// pane it already holds. Nothing is matched against Terminal by it.
    public static func focus(tty: String, sessionId: String? = nil,
                             timeout: TimeInterval = 5) async -> Outcome {
        // Ask the session's own registry entry for its pane before inferring
        // one from a tty. A tty is two stale hops away from the truth (`ps`
        // for the pid, the server's inventory for the pane) and Claude Code
        // writes the pane down itself — see `TmuxOwnership.pane(forSessionId:pid:)`.
        let resolved = sessionId.flatMap { TmuxOwnership.pane(forSessionId: $0, pid: nil) }
        guard let pane = resolved ?? TmuxOwnership.pane(forTty: tty) else {
            // No live tmux server owns this. There is no identity to address
            // and nothing to attach to. Callers reach this only for a session
            // that was never moved under tmux; `AppDelegate.goToSession`
            // transfers one before it ever calls in.
            return .failed("no tmux pane owns \(tty), so there is no window to open")
        }
        return await show(pane: pane, timeout: timeout)
    }
}
