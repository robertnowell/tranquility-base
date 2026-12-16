import AppKit
import Foundation

/// Spawn a fresh Claude session in a detached tmux pane (ruled 21 Aug — see
/// `launch()` below; `launchTerminal`, the Terminal.app path this replaced,
/// is deleted, not kept as a second one).
///
/// The dispatch loop is reactive by construction — sessions announce, the user
/// answers. This is the proactive half (ruled 05 Aug): "sometimes I want to
/// kick off an investigation." v1 is deliberately choiceless: always `claude`,
/// always `--dangerously-skip-permissions`, always the home directory. The two
/// knobs worth a UI (directory, agent command) arrive with the grid's
/// new-session affordance; adding options before the habit exists is furniture.
///
/// Lives in Core so `tbase new` and the app's menu item are the same code
/// path. `resume` (reviving a dead session) is routed through `resumeTmux`
/// (22 Aug) — see its own doc comment for why the Terminal.app/Automation
/// path it used until then is gone, not merely bypassed.
/// A harness and the command that starts it, resolved together.
///
/// These were two independently-defaulted parameters — `command:` defaulting
/// to the app-wide DEFAULT LAUNCHER setting, `adapter:` hardcoded to
/// `ClaudeCodeAdapter()` — on `launchTmux`, `resumeTmux`, `resume` and
/// `manualRevival`. Any caller that passed neither got the default harness's
/// BINARY with Claude Code's FLAGS, and the two only agreed while the default
/// launcher happened to be Claude Code.
///
/// It stopped agreeing the day the setting was changed to Codex. GO TO AGENT
/// ended a live Claude Code session and tried to resume it as
/// `codex --dangerously-bypass-approvals-and-sandbox --resume <id>` — Codex's
/// binary, Claude Code's flag spelling, rejected outright — so the pane died
/// in a second, and the rescue command copied to the clipboard was the same
/// impossible string. One session ended, nothing restarted, and the offered
/// remedy could not run.
///
/// Fixing the two call sites would have left the footgun loaded for the next
/// one; there were seven more signatures carrying the same pair. So the pair
/// is gone: one harness id in, both values out, and disagreement is no longer
/// something a caller can express.
public struct HarnessLaunch: Sendable {
    public let adapter: any HarnessAdapter
    public let command: String
    public let account: SavedAccount?
    public let resolutionError: String?

    /// Both halves from one id — the only way to build one, unless a caller
    /// genuinely needs a command the settings do not hold (see below).
    public init(harness: String) {
        self.account = SavedAccountStore.shared.account(harness)
        let backend = SavedAccountStore.shared.backend(harness)
        self.adapter = KnownHarnesses.adapter(for: backend)
        self.command = AgentDefaults.load(for: harness)
        self.resolutionError = KnownHarnesses.all.contains { $0.id == backend }
            ? nil : "The saved launch account is unavailable. Select or reconnect it first."
    }

    /// An explicit pair, for a caller that genuinely needs a command the
    /// settings do not hold. Still built from an adapter, so the flags and the
    /// binary still come from the same harness.
    ///
    /// It used to name `attemptCodexResume` as that caller, "which needs
    /// `codex` without the settings' flags". That is no longer true and was
    /// the bug: a resumed Codex agent launched WITHOUT the flags a fresh one
    /// gets, so `--dangerously-bypass-hook-trust` never reached it and every
    /// resume stopped on a hooks-review menu. Resume takes the configured
    /// command now, like everything else. Nothing in the app uses this
    /// initializer today; it stays for a caller that can justify itself.
    public init(adapter: any HarnessAdapter, command: String, account: SavedAccount? = nil, resolutionError: String? = nil) {
        self.account = account
        self.resolutionError = resolutionError
        self.adapter = adapter
        self.command = command
    }

    /// The Settings default, for a NEW agent, which by definition has no
    /// session of its own to take a harness from.
    public static var settingsDefault: HarnessLaunch {
        HarnessLaunch(harness: AgentDefaults.defaultTarget)
    }

    /// The harness an EXISTING session belongs to, from disk.
    ///
    /// Codex records every session as a rollout file named after its id, so
    /// the presence of one is positive evidence and its absence is positive
    /// evidence the other way — the same disk fact `revive` already leans on
    /// when `SessionDiscovery` comes up empty. Deliberately not the Settings
    /// default: what a NEW agent would be has nothing to do with what THIS
    /// session is, and confusing the two is what ended a live session.
    public static func forExistingSession(_ sessionId: String, accounts: SavedAccountStore = .shared, bindings: SessionAccountStore = .shared) -> HarnessLaunch {
        guard accounts.isReadable, bindings.isReadable else {
            return HarnessLaunch(adapter: ClaudeCodeAdapter(), command: "", resolutionError: "Saved account provenance is unreadable. Repair it before resuming.")
        }
        let roots = accounts.roots.filter {
            TranscriptArchive.transcriptPath(forSessionId: sessionId, projects: $0.appendingPathComponent("projects")) != nil
                || SessionRegistry.entry(forSessionId: sessionId, in: $0.appendingPathComponent("sessions")) != nil
        }
        if roots.count > 1 {
            return HarnessLaunch(adapter: ClaudeCodeAdapter(), command: "", resolutionError: "More than one account contains this conversation. Resolve its origin before resuming.")
        }
        if let binding = bindings.binding(sessionId) {
            if binding.targetID == ClaudeCodeAdapter().id { return HarnessLaunch(harness: binding.targetID) }
            if let account = accounts.account(binding.targetID), account.root.path == binding.configDirectory {
                return HarnessLaunch(adapter: ClaudeCodeAdapter(), command: account.command, account: account)
            }
            return HarnessLaunch(adapter: ClaudeCodeAdapter(), command: "", resolutionError: "This session’s saved account is missing or has moved. Reconnect it before resuming.")
        }
        if let root = roots.first, let target = accounts.targetID(root: root) {
            do { try bindings.bind(sessionId, targetID: target, root: root) }
            catch { return HarnessLaunch(adapter: ClaudeCodeAdapter(), command: "", resolutionError: error.localizedDescription) }
            if let account = accounts.account(target) {
                return HarnessLaunch(adapter: ClaudeCodeAdapter(), command: account.command, account: account)
            }
            return HarnessLaunch(harness: target)
        }
        let isCodex = CodexRollout.rolloutPath(forSessionId: sessionId) != nil
        return HarnessLaunch(harness: isCodex ? CodexAdapter().id : ClaudeCodeAdapter().id)
    }
}

public enum SessionLauncher {

    /// Same shape as Coordinator.trace / QueueStore.trace: Core stays silent
    /// unless a host wires the log in.
    public nonisolated(unsafe) static var trace: (@Sendable (String) -> Void)?

    /// Where a NEW agent starts. A setting since 15 Aug — see AgentDefaults.
    public static var defaultDirectory: String { AgentDefaults.directory() }
    /// The configured launch command, one setting for every path that starts an
    /// agent — see `AgentCommand`. Was a constant until 12 Aug, when revival
    /// became a second launch path and the two disagreed about permissions.
    public static var defaultCommand: String { AgentDefaults.load() }

    /// Opens a detached tmux pane in `directory` running `command`, and — by
    /// explicit ruling — clicks through Claude's own directory-trust prompt if
    /// it appears.
    ///
    /// Robert, 05 Aug, verbatim intent: "I authorize you to click through and
    /// start this. I told you to start the session. Start the session." The
    /// consent happened at the button press; the prompt is asking permission
    /// for the thing the user just commanded. The scope is surgical and stays
    /// that way: ONLY the pane this call just created (addressed by its unique
    /// tmux session name),
    /// ONLY the known trust prompt, ONLY within thirty seconds of launch. The
    /// dispatcher's rule — never type into unregistered sessions — is intact
    /// everywhere else; this pane is not "some session", it is our own launch.
    ///
    /// Blocks while watching for the prompt — ~4s in the common case (two
    /// settled polls), up to ~30s if the session never looks started; call
    /// off-main.
    /// Returns the new pane's full address, so delayed callers never have to
    /// rediscover identity through its recyclable tty.
    ///
    /// Nothing is activated or brought forward — the pane exists on the app's
    /// own tmux server with no window anywhere until someone asks for one
    /// (`tmux attach`). Starting an agent is a background act; the panel is
    /// the interface, and the whole point of the greeting is that you never
    /// have to look at the pane. `resume`, below, is the opposite by design:
    /// a revived session asks a question (summary or full context) that only
    /// you can answer, so it activates a Terminal window for that one turn.
    ///
    /// History, kept because it explains a shape still visible in the tmux
    /// path (one pane per agent, never a shared window someone else's reply
    /// could land in): before 21 Aug this opened a Terminal.app WINDOW, ruled
    /// 18 Aug because Terminal.app cannot script a new TAB (`do script …
    /// in window 1` types into that window's SELECTED tab, not a fresh one)
    /// and the only mechanism that works, ⌘T via System Events, needs
    /// Terminal frontmost — "that's brittle and is gonna break," scoped,
    /// costed, and refused. tmux has no such constraint (`new-session` always
    /// creates fresh), which is part of why the launch path moved there.
    @discardableResult
    public static func launch(
        directory: String = defaultDirectory,
        launch: HarnessLaunch = .settingsDefault,
        acceptTrustPrompt: Bool = true
    ) -> Result<TmuxPaneAddress, ScriptError> {
        // Ruled 21 Aug: no flags, no parallel launch paths. A launch is a
        // detached tmux session on the app's own server, full stop — the
        // opt-in this replaced (`tbase tmux on`, 19-21 Aug) is gone along
        // with the setting behind it, and `launchTerminal`, the Terminal.app
        // launch path it used to choose between, is deleted outright rather
        // than left as an unreachable second path. `resume` (below) still
        // opens a Terminal.app window for a REVIVED session — a separate,
        // not-yet-decided piece of this same cleanup; see its doc comment.
        launchTmux(directory: directory, launch: launch,
                   acceptTrustPrompt: acceptTrustPrompt)
    }

    /// What a start does when the saved account of the agent is signed out.
    ///
    /// Measured 15 Dec 2026 on Claude Code 2.1.347, with a profile whose
    /// status was `"loggedIn": false`: `--resume` drew the whole
    /// conversation, registered the process, and put "Not logged in · run
    /// /login" under the prompt. So a signed-out agent can start, and the
    /// place to sign in is its own terminal. Until that day every start
    /// refused it, Go to Agent included, and the person had no door at all.
    public enum SignedOutStart: Sendable, Equatable {
        /// Start nothing and say the account is signed out. For a start
        /// that opens no terminal: words sent to a signed-out agent are
        /// answered with "run /login" and nothing else.
        case refuses
        /// Start it signed out. Only for a person who asked for the
        /// terminal, which is where they sign in.
        case startsForSignIn
    }

    /// The saved account's word on a launch, before any pane exists. Nil
    /// lets the launch go on.
    ///
    /// Signed out is the one answer a terminal repairs, so it alone can be
    /// let through (`SignedOutStart`). A profile signed in as somebody else
    /// still refuses every door: that launch would run the agent under an
    /// identity the entry does not name.
    static func accountRefusal(
        _ account: SavedAccount, directory: String, whenSignedOut: SignedOutStart,
        identity: (SavedAccount, URL) throws -> SavedAccountIdentity = {
            try SavedAccountIdentity.read(account: $0, directory: $1)
        },
        store: SavedAccountStore = .shared,
        install: (SavedAccount) throws -> Void = { try $0.installIntegration() }
    ) -> ScriptError? {
        // Not worth a second tap: the account answers the same way until
        // somebody signs it in or reconnects it.
        func refused(_ error: Error, signedOut: String? = nil) -> ScriptError {
            ScriptError(message: error.localizedDescription, worthRetrying: false,
                        accountRefused: true, signedOutAccount: signedOut,
                        signedOutEmail: signedOut == nil ? nil : account.email)
        }
        do {
            let identity = try identity(account, URL(fileURLWithPath: directory))
            if account.email == nil {
                var identified = account
                identified.email = identity.email; identified.organization = identity.organization
                try store.save(identified)
            }
        } catch AccountConfigurationError.signedOut(let label) {
            guard whenSignedOut == .startsForSignIn else {
                return refused(AccountConfigurationError.signedOut(label), signedOut: label)
            }
            Self.trace?("newSession: \(label) is signed out; starting anyway, "
                + "because a person asked for the terminal and signs in there")
        } catch {
            return refused(error)
        }
        // The hooks, for a signed-out start too: the app must hear this
        // agent the moment it is signed in.
        do { try install(account) } catch { return refused(error) }
        return nil
    }

    /// The tmux launch path: a detached session on the app's own server, no
    /// window anywhere until someone asks for one (`tmux attach`). Validated
    /// live before it was written: registration as kind interactive, trust
    /// prompt answered through capture-pane, 100/100 exact-once deliveries
    /// (2026-08-19-tb-tmux-transport-validation and -delivery-protocol-proof).
    ///
    /// The command runs with an explicitly constructed environment — a
    /// GUI-launched app's env is minimal, tmux panes start login shells whose
    /// /etc/zprofile reorders PATH, and a reused server propagates almost
    /// nothing (the trap claude-squad hit as issue #278). Nothing here trusts
    /// inheritance. PATH is sourced from the adapter's own
    /// `pathCandidates` (23 Aug) — not a single generic list hand-copied
    /// here regardless of which harness is being launched, since different
    /// harnesses' install methods put a binary in different places.
    @discardableResult
    static func launchTmux(
        directory: String,
        launch: HarnessLaunch,
        acceptTrustPrompt: Bool,
        // True when this launch is a REVIVE (called through `resumeTmux`).
        // The only difference it makes: the trust watcher also answers the
        // resume-depth prompt, which a fresh launch never shows.
        resuming: Bool = false,
        // The session this pane is for, when the caller knows it (a resume
        // does; a fresh launch learns it when the harness registers). Known
        // here, the ledger is written at creation, which is the whole point
        // of a ledger.
        sessionId: String? = nil,
        ledger: any SessionOwnershipStore = FileSessionOwnershipStore.shared,
        whenSignedOut: SignedOutStart = .refuses
    ) -> Result<TmuxPaneAddress, ScriptError> {
        if let error = launch.resolutionError { return .failure(ScriptError(message: error)) }
        if let account = launch.account,
           let refusal = accountRefusal(account, directory: directory,
                                        whenSignedOut: whenSignedOut) {
            return .failure(refusal)
        }
        var command = launch.command
        if let account = launch.account {
            guard ["claude", AgentDefaults.fallback].contains(account.command),
                  command.hasPrefix(account.command), let binary = ClaudeAgentsCLI.resolveBinary() else {
                return .failure(ScriptError(message: "Saved accounts require the standard executable. Keep custom launch commands in the original launcher."))
            }
            command = account.scopedCommand(Self.shellQuoted(binary) + String(command.dropFirst("claude".count)))
        }
        let adapter = launch.adapter
        let name = "tb-" + String(UUID().uuidString.prefix(8)).lowercased()
        let path = adapter.pathCandidates.joined(separator: ":")

        // Answer the trust dialog by writing the record, not by pressing the
        // screen. Before the pane exists, so the dialog never renders and
        // there is nothing for `watchForTrustPrompt` to find, count rows on,
        // or get wrong. See `ClaudeTrust` for why this is the sanctioned
        // form of a consent TB was already giving, and for the race it
        // deliberately keeps narrow.
        //
        // Claude Code only: the key is that harness's, and Codex keeps its
        // own arrangements in ~/.codex. `trust` is a no-op when the folder is
        // already trusted, which is every launch after the first.
        if adapter.id == ClaudeCodeAdapter().id,
           ClaudeTrust.trust(directory: directory, at: launch.account?.trustFile) {
            Self.trace?("newSession: recorded trust for \(directory) in ~/.claude.json "
                + "before launching — user-commanded launch")
        }

        // `-P -F` prints the new pane's full address as part of THIS command's
        // own output, atomically with creation — not a separate query run
        // afterward. That second query used to be a `display-message` call
        // here, and it raced: measured live, 23 Aug, on a real machine
        // straight out of a reboot, the FIRST pane this socket directory
        // ever hosted answered `new-session` successfully and then
        // `display-message`, run immediately after, came back an empty
        // string (success, not a subprocess failure) for the exact same
        // pane. `-P -F` has nothing to race against — tmux cannot report a
        // pane's tty in the same breath that creates it without the tty
        // already existing — so this removes the failure mode at its root
        // instead of retrying around it.
        let pane: TmuxPaneAddress
        switch Tmux.run([
            "new-session", "-d", "-s", name, "-x", "220", "-y", "50",
            "-c", directory, "-P", "-F", "#{pane_id}\t#{session_name}\t#{pane_tty}",
            "-e", "PATH=\(path)",
            "-e", "LANG=en_US.UTF-8",
            // PATH is exported INSIDE the command, not only through `-e`.
            // Measured 24 Aug against tmux 3.7b, after four launches in six
            // minutes died within a second of being reported successful: a
            // pane inherits the tmux CLIENT's environment, and `-e` sets only
            // the SESSION environment, which the pane never reads. The
            // session env showed the right PATH the whole time; the pane saw
            // `/usr/bin:/bin:/usr/sbin:/sbin`, the app's own, and `claude` is
            // not on it. Every pane exited 127, `command not found: claude`.
            //
            // The app's PATH is exactly the variable here, which is why this
            // failure is invisible in development: launched by relaunch.sh
            // from a shell, the app inherits a developer's PATH and the pane
            // works by accident. Launched by Finder or launchd — a GUI app's
            // normal life — it inherits the four-entry system PATH and every
            // launch dies. The same build did both, seventeen minutes apart.
            //
            // `-e` stays: it is the correct record of the session's intended
            // environment and `tbase` reads it. It is simply not the thing
            // the pane obeys, so it cannot be the only place the fact lives.
            "/bin/zsh", "-c", Self.paneCommand(path: path, directory: directory, command: command),
            // `remain-on-exit` is armed in the SAME request that creates the
            // pane — a bare `;` in tmux's argv is its command separator, so
            // this runs inside the server before it answers, not in a later
            // subprocess. It used to be armed three `Tmux.run`s later, just
            // before `survivalFailure`, and a command that fails in the
            // first few milliseconds (a binary the CPU cannot run, 6 Sep;
            // `command not found`, 24 Aug) was dead and its session
            // destroyed before the arming ever reached the server. The
            // check then saw no pane at all and could only say "gone",
            // which is how a `Bad CPU type` exit was reported as a missing
            // tmux binary. Armed here, the dead pane stays, and the check
            // reads its exit status and its last line. Verified live on a
            // throwaway socket: an instantly-failing command lands as
            // `pane_dead=1`, status 1, with the spawn error on its screen.
            ";", "set", "-t", name, "remain-on-exit", "on",
        ], socket: Tmux.socketName, timeout: 10) {
        case .failure(let error):
            Self.trace?("newSession(tmux) FAILED: \(error.message)")
            return .failure(error)
        case .success(let printed):
            guard let launched = Self.launchedPane(from: printed, socket: Tmux.socketName) else {
                // Never measured, but the same guard the retry-based fix
                // had: a session with no addressable tty is worse than none
                // at all (TmuxOwnership.pane(forTty:) can never find it
                // again either), so it gets torn down rather than orphaned.
                Tmux.run(["kill-session", "-t", name], socket: Tmux.socketName)
                return .failure(ScriptError(
                    message: "tmux session \(name) reported no complete pane address — killed it"))
            }
            pane = launched
        }
        // Server posture, set AFTER new-session because a server only exists
        // once it hosts something — `set -s` against no server fails silently
        // and the default (exit-empty on) then takes the whole server down
        // with its last session, which is exactly what happened on the first
        // live termination test. Idempotent, so every launch re-asserts it.
        Tmux.run(["set", "-s", "exit-empty", "off"], socket: Tmux.socketName)
        Tmux.run(["set", "-t", name, "window-size", "manual"], socket: Tmux.socketName)
        Tmux.run(["set", "-t", name, "mouse", "on"], socket: Tmux.socketName)
        // Mouse on means a drag in the window is tmux's, not Terminal's: on
        // release tmux copies the selection into its own buffer, clears the
        // highlight, and pipes it to `copy-command`. With no command the text
        // reaches nothing, and Terminal.app has no OSC 52, so `set-clipboard`
        // never reaches the Mac clipboard either. Every drag looked like a
        // failed selection until this was set (21 Sep 2026).
        Tmux.run(["set", "-s", "copy-command", "pbcopy"], socket: Tmux.socketName)

        Self.trace?("newSession: launched `\(command)` in \(directory) "
            + "(tmux \(pane.sessionName), pane \(pane.paneId), tty \(pane.paneTty))")

        // A launch is not a launch until the pane is still there. Ruled 24
        // Aug: the panel spoke "RESUMED" over four corpses in six minutes,
        // because `new-session` printing a tty was the whole success test
        // and a pane that exits 127 prints one on its way out. The app
        // already knew — `pane(forTty:)` came back empty a second later and
        // the miss was logged as a note about the trust watcher having
        // nothing to watch. That query is promoted here from a watcher
        // precondition to the launch's success condition, which is what it
        // always was.
        //
        // `remain-on-exit` was armed by the `new-session` request itself so
        // a failure leaves its own reason behind rather than vanishing: the
        // 24 Aug diagnosis needed the dead pane's exit status and its one
        // line of stderr, and neither exists without it. It now stays armed
        // for the pane's whole life (see below the check).
        if let failure = Self.survivalFailure(session: pane.sessionName, tty: pane.paneTty) {
            Tmux.run(["kill-session", "-t", name], socket: Tmux.socketName)
            Self.trace?("newSession: \(name) died on launch — \(failure.reason)")
            return .failure(ScriptError(message: failure.reason,
                                        worthRetrying: failure.worthRetrying))
        }
        // Left ARMED for the pane's whole life (it was disarmed here until 10
        // Sep). A live pane is never a corpse, but a pane that dies LATER, from
        // a crash, `/exit`, an OTA update, or a mid-turn restart, now leaves
        // its screen and exit status behind for `ExitWatch` to read and
        // report: the same evidence a launch death already leaves, which until
        // now was thrown away the instant the launch succeeded. The cost is
        // that a corpse must be reaped, which `ExitWatch` does after reading
        // it, and that a DELIBERATE end must not look like a death nobody
        // asked for, which `disarmRemainOnExit` (called by the row-menu
        // Terminate before it signals) prevents by turning this back off so
        // the pane self-closes and leaves nothing to find.

        if acceptTrustPrompt {
            // A start of an agent that already exists opens no window (ruled
            // 2 Dec 2026: "only go to agent should open the terminal").
            watchForTrustPrompt(pane: pane, adapter: adapter, answerResumePrompt: resuming,
                                opensWindow: !resuming)
        }
        if let sessionId {
            Self.recordLaunch(sessionId: sessionId, pane: pane, adapter: adapter,
                              directory: directory, ledger: ledger)
        }
        return .success(pane)
    }

    /// Write the pane down the moment it exists, for every harness.
    ///
    /// Until 15 Sep only Codex launches were recorded (`if isCodex`, in the
    /// app), because Claude Code's own registry was taken as good enough.
    /// It is not an address: it names a pane without its server. The pid is
    /// found by the session id in its argv; when the harness has not exec'd
    /// yet the record waits for `AgentLedger.locate`, which adopts from the
    /// registry against this same pane once the harness has written it.
    static func recordLaunch(sessionId: String, pane: TmuxPaneAddress, adapter: any HarnessAdapter,
                             directory: String, ledger: any SessionOwnershipStore) {
        guard let pid = ProcessProbe.pid(onTty: pane.paneTty, containing: sessionId) else {
            Self.trace?("newSession: \(sessionId.prefix(8)) is in \(pane.sessionName) "
                + "\(pane.paneId) but its pid is not on \(pane.paneTty) yet; the ledger "
                + "adopts it at first use")
            return
        }
        ledger.record(SessionOwnershipRecord(
            sessionId: sessionId, harness: adapter.id, pid: pid,
            paneId: pane.paneId, socketName: pane.socketName,
            sessionName: pane.sessionName, paneTty: pane.paneTty, cwd: directory))
        Self.trace?("newSession: ledger \(sessionId.prefix(8)) = \(pane.sessionName) "
            + "\(pane.paneId) pid \(pid)")
    }

    /// Resume any adaptable session in a fresh detached tmux pane — the one
    /// mechanism both harness-specific adoption strategies need underneath,
    /// whatever their policy differences: Claude Code's dual-live twin
    /// (spawn a TB-owned pane alongside a foreground process the user never
    /// asked TB to touch, original left running — 2026-08-21-tb-dual-live-
    /// harness-parity) and Codex's graceful-end-then-resume (spawn only
    /// AFTER the original process has exited, since Codex's app-server
    /// refuses a second writer with -32600). The policy — whether anything
    /// gets asked to end first, whose approval that needs — belongs to the
    /// caller, same division `resume` already draws for Terminal.app: this
    /// function is the mechanism, not the policy.
    ///
    /// Shares `launchTmux`'s server posture and trust-watching rather than
    /// re-deriving them; the only difference is the argv — `command` PLUS
    /// the adapter's own resume arguments, built through `resumeArguments`
    /// like `resume` and `SessionDiscovery.reviveCommand` already are, never
    /// a hand-built suffix (the exact duplication M2 collapsed — a second
    /// copy here would reopen it for the tmux leg specifically).
    ///
    /// An adapter returning `[]` is a programmer error, not a shape to
    /// render around, same reasoning `resume` uses: refuses loudly before
    /// any tmux call, rather than spawning a pane running a command with
    /// nothing to resume.
    @discardableResult
    public static func resumeTmux(
        sessionId: String,
        directory: String,
        launch: HarnessLaunch,
        acceptTrustPrompt: Bool = true,
        exemptFromGuard: Set<Int> = [],
        whenSignedOut: SignedOutStart = .refuses
    ) -> Result<TmuxPaneAddress, ScriptError> {
        let adapter = launch.adapter
        let command = launch.command
        let resumeArgs = adapter.resumeArguments(sessionId: sessionId)
        guard !resumeArgs.isEmpty else {
            Self.trace?("resumeTmux: \(adapter.id) adapter returned no resume arguments "
                + "for \(sessionId.prefix(8)) — refusing rather than spawning a pane with "
                + "nothing to resume")
            return .failure(ScriptError(message: "\(adapter.id) adapter: empty resume arguments"))
        }
        // Nothing has been spawned yet, and past this line something will be.
        // Every resume in the app funnels through here — GO TO AGENT, revive,
        // `tbase revive`, the ownership transfer — so this is the one place a
        // duplicate can be stopped once rather than at each door separately.
        // See `ResumeGuard` for what a second writer costs (a forked
        // transcript, one branch permanently unreachable), why the process
        // table answers it where the registry does not, and why the claim is
        // atomic rather than a bare scan.
        //
        // Held until this function returns: by then the watcher below has
        // blocked long enough that the new process is visible to any other
        // caller's scan, so releasing cannot reopen the race.
        let claim: ResumeGuard.Claim
        switch ResumeGuard.claim(sessionId: sessionId, exempt: exemptFromGuard) {
        case .success(let c):
            claim = c
        case .failure(let verdict):
            let why = ResumeGuard.refusal(sessionId: sessionId, verdict: verdict)
            Self.trace?("resumeTmux: \(why)")
            // Not worth retrying: the conflict is a live process, and pressing
            // the button again will find it again. The caller's job is to
            // navigate the reader to the session that already exists, not to
            // offer a loop — so the holders ride the error, which is the only
            // way the caller can find that session's pane.
            return .failure(ScriptError(message: why, worthRetrying: false,
                                        alreadyRunning: verdict.holders,
                                        duplicateResume: verdict == .inFlight,
                                        scanUnreadable: verdict == .alreadyResuming([])))
        }
        defer { claim.release() }
        // Quoted individually, same discipline as `directory` a few lines
        // into `launchTmux`: a resume argument reaches here from data (a
        // session id read out of a filename, or — for Codex — out of a
        // rollout's own JSON, which is not guaranteed shell-safe just
        // because it looks like a uuid), not from a constant, and it lands
        // in the same raw `/bin/zsh -c "..."` string `directory` does.
        if let error = launch.resolutionError { return .failure(ScriptError(message: error)) }
        let quotedArgs = resumeArgs.map(Self.shellQuoted)
        let fullCommand = ([command] + quotedArgs).joined(separator: " ")
        return launchTmux(directory: directory,
                          launch: HarnessLaunch(adapter: adapter, command: fullCommand, account: launch.account, resolutionError: launch.resolutionError),
                          acceptTrustPrompt: acceptTrustPrompt,
                          resuming: true,
                          sessionId: sessionId,
                          whenSignedOut: whenSignedOut)
    }

    /// Single-quote wrapping, the shell's own escape for "trust nothing
    /// inside this": embedded single quotes close the quote, insert an
    /// escaped literal one, and reopen it. The one implementation —
    /// `launchTmux`'s directory quoting used to be a second, identical copy
    /// of this exact expression; collapsed here rather than reintroduced
    /// for `resumeTmux`'s arguments. Not `private`: pinned directly by a
    /// test, the way a security-relevant string transform earns.
    /// The line a human can paste into their own terminal to bring this
    /// session back, when the app's own launcher cannot.
    ///
    /// The point is that it does NOT go through anything this app owns. It
    /// runs in the user's shell, with the user's PATH and the user's
    /// environment — which is exactly the axis the 24 Aug failure lived on,
    /// where every in-app launch died and this line would have worked all
    /// morning. Deliberately without the pane's PATH export: a human's shell
    /// already has one, and a command you are asked to trust should be short
    /// enough to read.
    public static func manualRevival(
        sessionId: String,
        directory: String,
        launch: HarnessLaunch
    ) -> String {
        let adapter = launch.adapter
        let command = launch.account?.scopedCommand(launch.command) ?? launch.command
        // Quote only what needs it. A human has to read this line and decide
        // whether to trust it before pasting it, and a line where every token
        // wears quotes — `codex 'resume' 'abc'` — reads like something is
        // being hidden. An argument made only of characters a shell treats as
        // ordinary is already literal, so quoting adds nothing but noise;
        // anything else keeps its quotes, which is where they matter.
        let plain = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/:@%+=-")
        let args = adapter.resumeArguments(sessionId: sessionId).map { arg in
            !arg.isEmpty && arg.unicodeScalars.allSatisfy(plain.contains) ? arg : shellQuoted(arg)
        }
        return (["cd \(shellQuoted(directory)) &&", command] + args).joined(separator: " ")
    }

    /// Decode the atomic `new-session -P -F` receipt. All three fields are
    /// required: accepting the old tty-only shape would immediately discard
    /// the durable identity this launch boundary exists to preserve.
    static func launchedPane(from output: String, socket: String?) -> TmuxPaneAddress? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = trimmed.split(separator: "\t", maxSplits: 2,
                                   omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3, fields.allSatisfy({ !$0.isEmpty }) else { return nil }
        return TmuxPaneAddress(socketName: socket, paneId: fields[0],
                               sessionName: fields[1], paneTty: fields[2])
    }

    /// What the pane's shell is actually asked to run. Pulled out of the argv
    /// so a test can pin it: the PATH export is the whole 24 Aug fix, and the
    /// argv it lives in cannot be asserted against without a tmux server.
    static func paneCommand(path: String, directory: String, command: String) -> String {
        "export PATH=\(shellQuoted(path)); cd \(shellQuoted(directory)) && "
            + "\(nativeArchPrefix)\(command)"
    }

    /// `arch -arm64 `, or nothing.
    ///
    /// Measured 25 Aug, from inside a pane TB had launched: `arch` answered
    /// `i386` and `uname -m` answered `x86_64` on an Apple Silicon Mac. The
    /// pane was running under Rosetta, and so was the agent in it, and so was
    /// everything that agent then built. `preflight.sh` inside such a pane
    /// fails on the XCTest bundle with "incompatible architecture (have
    /// 'arm64', need 'x86_64')" — a failure it already has a named check for,
    /// which means this has bitten before and was read as a local mystery.
    ///
    /// The cause is inherited, not chosen: this machine's Homebrew lives in
    /// /usr/local and is the INTEL one (`brew config` reports macOS
    /// `26.5.1-x86_64`, `Rosetta 2: true`, and an 18-core "westmere" — that
    /// is Rosetta describing an M-series chip). `tmux` came from there, the
    /// tmux SERVER is therefore x86_64, and every pane it forks inherits the
    /// translation. Nothing in TB ever asked for Intel: `Tmux.locateBinary`
    /// prefers /opt/homebrew/bin/tmux, the Apple Silicon path, and only falls
    /// back to /usr/local because on this machine the first does not exist.
    ///
    /// So the correction belongs at the point where TB starts the AGENT,
    /// which is the process whose architecture actually matters and the one
    /// thing here TB owns. `arch -arm64` re-execs it natively no matter what
    /// the server is, and on an already-native pane it is a pass-through.
    /// Verified live before it was written: the composed command runs
    /// `claude --version` natively out of a translated shell, and a nested
    /// shell under it reports `arm64`.
    ///
    /// Compile-time, on the app's own architecture, because that is the one
    /// question with a certain answer here — an app built for arm64 is
    /// running on a Mac that has it. A missing `/usr/bin/arch` would be a
    /// broken macOS install, but it costs one stat to not bet on that, and a
    /// wrong bet here is a pane that cannot start at all.
    ///
    /// `-x86_64` AFTER `-arm64`, since 6 Sep. `arch` tries the listed
    /// architectures in order and runs the first one the binary actually
    /// has, so a harness that ships only an Intel slice still starts —
    /// translated, which is what it would have been anyway — instead of
    /// dying on `posix_spawnp: Bad CPU type in executable`. That is exactly
    /// what the Codex standalone package on this machine is (`file
    /// ~/.local/bin/codex`: "Mach-O 64-bit executable x86_64", installed 4
    /// Sep): three Codex launches in one minute died on that line while
    /// every Claude launch beside them worked, and the pane died so fast the
    /// card could only say the session "was gone". A prefix that insists on
    /// one architecture is a bet on how every harness was packaged; this one
    /// only says which to PREFER. Verified live before it was written:
    /// `arch -arm64 -x86_64 codex --version` answers, and the same prefix on
    /// a fat binary still lands on arm64 (`uname -m` under it: arm64).
    static var nativeArchPrefix: String {
        #if arch(arm64)
        FileManager.default.isExecutableFile(atPath: "/usr/bin/arch") ? "arch -arm64 -x86_64 " : ""
        #else
        ""
        #endif
    }

    /// The line a human runs to see a failed launch fail in front of them.
    /// Same discipline as `manualRevival`: no PATH export, no `arch`, short
    /// enough to read before trusting. `command` is already the shell-ready
    /// string the pane was handed.
    public static func manualLaunch(directory: String, command: String) -> String {
        "cd \(shellQuoted(directory)) && \(command)"
    }

    /// Why the pane this launch just made is not running, or nil when it is.
    ///
    /// Two questions, because a pane can fail in two shapes and they read
    /// differently to whoever gets the message: a pane that is GONE never
    /// reached the inventory (the session collapsed with it), and a pane that
    /// is DEAD is still addressable and can say what killed it. The second is
    /// the one that carried `command not found: claude`, and it only exists
    /// because `remain-on-exit` is armed around this check.
    ///
    /// Polls rather than asking once: the failing case measured at under a
    /// second, but a healthy claude takes a beat to draw, and a check that
    /// raced would turn a working launch into a reported failure — strictly
    /// worse than the bug it replaces. Three looks over ~600ms, and a pane
    /// still present at the end is a launch. Blocks; `launchTmux` already
    /// documents itself as an off-main call.
    static func survivalFailure(session name: String, tty: String)
        -> (reason: String, worthRetrying: Bool)? {
        var lastSeen: (dead: Bool, status: String)?
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.3) }
            guard case .success(let out) = Tmux.run(
                ["list-panes", "-t", name, "-F", "#{pane_dead}\t#{pane_dead_status}"],
                socket: Tmux.socketName, timeout: 3),
                let line = out.split(separator: "\n").first
            else { lastSeen = nil; continue }
            let parts = line.split(separator: "\t", maxSplits: 1,
                                   omittingEmptySubsequences: false).map(String.init)
            // The flag has to BE a flag. Alive is read off a rendered
            // `pane_dead`, never inferred from the absence of a "1".
            //
            // This read `parts.first == "1"` for dead, which on any line that
            // failed to render — the 27 Aug locale bug turned every TAB into
            // `_`, so every line was one field — is false for a DEAD pane
            // just as surely as for a live one. The check written to catch
            // "the pane exited instantly and printed a tty on its way out"
            // would have waved that pane through.
            //
            // Field COUNT cannot be the test, though, and assuming it could
            // cost a working launcher for ten minutes: a live pane's
            // `pane_dead_status` is empty, so tmux emits "0\t" and
            // `PipeBuffer.text` trims the trailing TAB away with the
            // newline. One field is what a healthy row looks like here. So
            // the check is on the flag's VALUE, which a mangled row fails
            // ("0_%1" is neither "0" nor "1") and a trimmed row passes.
            guard let flag = parts.first, flag == "0" || flag == "1" else {
                lastSeen = nil; continue
            }
            lastSeen = (dead: flag == "1", status: parts.count > 1 ? parts[1] : "")
            if lastSeen?.dead == false { return nil }
            break
        }
        guard let seen = lastSeen else {
            // tmux never delivered a pane we could address. Nothing was
            // observed to refuse anything, so a second attempt is a fair ask.
            // Said plainly as "no exit status": with `remain-on-exit` armed
            // at creation this shape should no longer be reachable by a
            // command that merely fails fast, so when it IS reached the
            // honest report is that nothing was observed — not a guess at a
            // culprit (the old text named a missing tmux binary, over a pane
            // tmux had demonstrably created).
            return ("tmux session \(name) (tty \(tty)) was gone within a second of "
                + "launching and left no exit status behind", true)
        }
        let reason = Self.lastLine(ofPane: name)
        let status = seen.status.isEmpty ? "unknown" : seen.status
        // The command ran and exited on its own terms. Same command, same
        // environment, same status — retrying is a loop, not a repair.
        return ("the launched command exited immediately (status \(status))"
            + (reason.isEmpty ? "" : ": \(reason)"), false)
    }

    /// The last thing a dead pane printed — the whole point of arming
    /// `remain-on-exit`. Empty when there is nothing to read, which is a
    /// worse message but never a wrong one.
    private static func lastLine(ofPane name: String) -> String {
        guard case .success(let out) = Tmux.run(
            ["capture-pane", "-p", "-J", "-S", "-", "-t", name],
            socket: Tmux.socketName, timeout: 3)
        else { return "" }
        return out.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { !$0.isEmpty && !$0.hasPrefix("Pane is dead") }) ?? ""
    }

    /// A dead pane's exit status and last line, or `nil` when the session is
    /// gone or its pane is still alive. The corpse only exists because
    /// `remain-on-exit` stays armed for the pane's whole life; a session torn
    /// down deliberately disarms it first (`disarmRemainOnExit`) and so returns
    /// `nil` here, which is exactly how `ExitWatch` tells a spontaneous death
    /// from a Terminate the user asked for. Blocks on tmux; call it off-main.
    public static func postMortem(session name: String)
        -> (status: String, tail: String)? {
        guard case .success(let out) = Tmux.run(
            ["list-panes", "-t", name, "-F", "#{pane_dead}\t#{pane_dead_status}"],
            socket: Tmux.socketName, timeout: 3),
            let line = out.split(separator: "\n").first
        else { return nil }   // session gone: reaped, or was never a tmux pane.
        let parts = line.split(separator: "\t", maxSplits: 1,
                               omittingEmptySubsequences: false).map(String.init)
        // Same flag discipline as `survivalFailure`: alive is read off a
        // rendered `pane_dead`, and only "1" is dead. A mangled row ("0_%1")
        // is neither and reads as still-alive, which is the safe default (no
        // report, no reap) for a line we cannot trust.
        guard let flag = parts.first, flag == "1" else { return nil }
        let status = (parts.count > 1 && !parts[1].isEmpty) ? parts[1] : "unknown"
        return (status: status, tail: Self.lastLine(ofPane: name))
    }

    /// Turn `remain-on-exit` OFF for a session about to be ended on purpose,
    /// so its pane closes with the process and the session vanishes instead of
    /// lingering as a corpse. Idempotent, and a harmless no-op if the session
    /// is already gone. This is the whole of the double-report guard: a
    /// deliberately ended agent leaves nothing for `ExitWatch` to find, so it
    /// is never reported as a death nobody asked for. Blocks on tmux; call it
    /// off-main.
    public static func disarmRemainOnExit(session name: String) {
        Tmux.run(["set", "-t", name, "remain-on-exit", "off"], socket: Tmux.socketName)
    }

    public static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Ends a hand-started (non-tmux) process and resumes it fresh under
    /// tmux — ONE mechanism, shared by every interaction that used to leave
    /// a hand-started session dual-live: `Coordinator.dispatch`'s own
    /// `resumeTwin` (typing into it) and, as of 23 Aug, GO TO AGENT
    /// (bringing it forward). Ruled 23 Aug, blunt and explicit: no parallel
    /// human+tmux session, ever — every interaction with a hand-started
    /// session transfers it, unconditionally, not just the first dispatch.
    ///
    /// `directory` is resolved from the live session's own `cwd` when the
    /// caller does not already have it in hand (`Coordinator.dispatch`
    /// does, from its own `live` lookup; GO TO AGENT does not, and asking
    /// it to re-derive one would duplicate the exact lookup this function
    /// already has to make to find the pid to end).
    public enum OwnershipTransfer {

        /// What a transfer actually did — and specifically whether it ENDED
        /// the hand-started process before whatever went wrong.
        ///
        /// Ruled 24 Aug, on a transfer that killed a live session and then
        /// told its owner "Nothing was closed." Every failure used to return
        /// nil, so the one message written for the case where nothing had
        /// happened yet was also the message for the case where the process
        /// was already dead. That is not a wording problem: the sentence sent
        /// the reader to look for a session in a terminal that no longer had
        /// one, and it is the difference between "try again" and "your work
        /// is in the transcript, revive it".
        public enum Outcome: Sendable {
            /// Under tmux, addressable, with a fresh pid.
            case moved(pane: TmuxPaneAddress, pid: Int)
            /// Nothing was signalled and nothing was ended. The session is
            /// wherever it was, still running.
            case refused(String)
            /// The hand-started process was ended cleanly and the resumed
            /// pane did not come up. The conversation is intact on disk and
            /// revivable; the process is not coming back on its own.
            case endedButNotRestarted(String, worthRetrying: Bool, manualRevival: String)

            public var moved: (pane: TmuxPaneAddress, pid: Int)? {
                if case .moved(let pane, let pid) = self { return (pane, pid) }
                return nil
            }
        }

        /// The transfer, with its outcome stated rather than collapsed to nil.
        /// `launch` is REQUIRED, and has no default on purpose. A transfer
        /// ends a live session before it resumes it, so getting the harness
        /// wrong here does not fail harmlessly — it kills an agent and cannot
        /// bring it back. A caller must say which harness it is acting on;
        /// there is no sensible guess, and the guess this used to make (the
        /// Settings default) is what ended a Claude Code session and tried to
        /// resume it with Codex on 26 Aug.
        public static func attempt(
            sessionId: String,
            launch: HarnessLaunch,
            directory: String? = nil,
            agents: any ClaudeAgentsReading = ClaudeAgentsCLI()
        ) -> Outcome {
            if let error = launch.resolutionError { return .refused(error) }
            let live = (agents.sessions() ?? []).first(where: { $0.sessionId == sessionId })
            guard let resolvedDirectory = directory ?? live?.cwd else {
                let why = "no directory to resume into — neither the caller nor a live lookup "
                    + "supplied one"
                SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) \(why)")
                return .refused(why)
            }
            if let account = launch.account {
                do { _ = try SavedAccountIdentity.read(account: account, directory: URL(fileURLWithPath: resolvedDirectory)) }
                catch { return .refused(error.localizedDescription) }
            }
            // The last gate before something irreversible, and the one that
            // was missing on 27 Aug.
            //
            // `TmuxOwnership.Ownership` was built to separate "no server has
            // this tty" (a fact) from "a server could not be asked" (not
            // one), on the stated rule that the second is never grounds for
            // anything destructive. It had no caller: every consumer reached
            // it through `pane(forTty:)`, which collapses both to nil, so the
            // rule could not fire for anybody and the distinction survived
            // only in a log line. This is the caller.
            //
            // It goes HERE rather than at the classification site because
            // this is the function that kills. A caller deciding
            // "hand-started" from a nil pane is making a reasonable
            // inference; this line is where that inference stops being
            // cheap, so this is where it gets checked against the stronger
            // answer.
            //
            // 15 Sep: the check is the ledger's whole answer, not the tty's.
            // A transfer is for a session in NO tmux. One that is in a pane
            // this app cannot see (a TEST build's server, a second install)
            // is `.elsewhere`, and ending it moves a live agent behind a
            // wall its owner cannot reach, which is exactly what happened
            // that morning. Only `.unhosted` may proceed.
            switch AgentLedger.locate(sessionId: sessionId, pid: live?.pid, harness: launch.adapter.id) {
            case .unhosted:
                break
            case .here(let pane, let pid):
                let why = "already in \(pane.sessionName) \(pane.paneId) (pid \(pid)); nothing to transfer"
                SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) \(why)")
                return .refused(why)
            case .elsewhere(let where_):
                let why = "\(where_): refusing to end a session another instance owns"
                SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) \(why)")
                return .refused(why)
            case .unknown(let why):
                let refusal = "tmux could not answer where this session is (\(why)): refusing to end a "
                    + "session on an unanswered question"
                SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) \(refusal)")
                return .refused(refusal)
            case .gone:
                // No live process: a plain first resume. `live` is nil or
                // stale, and the resume below handles both.
                break
            }
            // Ask the guard BEFORE ending anything.
            //
            // `resumeTmux` runs it too, but by then this function has already
            // killed the live process — and a guard that refuses at that
            // point leaves the reader with a session that was ended and not
            // restarted, which is precisely the 24 Aug failure `Outcome`
            // exists to describe. The order matters more than the check: a
            // refusal has to arrive while there is still something to refuse.
            //
            // The pid about to be ended is exempted, because it is the
            // session being transferred, not a competing writer. Anything
            // ELSE holding this id is a second writer that this transfer
            // cannot resolve — most likely an orphan from before the rollback
            // below existed — and ending a live session to hand its id to a
            // process we would then refuse to start is strictly worse than
            // doing nothing.
            let preflightExempt = Set([live?.pid].compactMap { $0 })
            if case .alreadyResuming(let holders) = ResumeGuard.check(
                sessionId: sessionId, exempt: preflightExempt) {
                let why = ResumeGuard.refusal(sessionId: sessionId, holders: holders)
                SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) \(why) — "
                    + "nothing was ended")
                return .refused(why)
            }
            // Positive evidence of death before resuming, per `resume`'s own
            // requirement — a session already gone (no `live`) needs no
            // ending, it is simply the first-ever resume for this id.
            var ended = false
            // The pid this transfer ends, exempted from the resume guard
            // below: `ps` can still list it for a moment after
            // `SessionTermination.end` has confirmed it gone, and without
            // the exemption the guard would refuse to restart the very
            // session this call just closed.
            var endedPid: Set<Int> = []
            if let live {
                let outcome = SessionTermination.end(
                    pid: live.pid, named: sessionId, expectedTty: ProcessProbe.tty(of: live.pid),
                    expectedCommand: launch.adapter.processCommandFragment)
                guard outcome.isGone else {
                    let why = "refused to end its hand-started process (\(outcome))"
                    SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) \(why) — "
                        + "not resuming under tmux")
                    return .refused(why)
                }
                ended = true
                endedPid.insert(live.pid)
            }
            // Past this line the old process is gone, so every remaining
            // failure is `endedButNotRestarted` — the caller must not be
            // told nothing happened.
            //
            // `spawnedTty` is the rollback. Every failure below this point
            // happens AFTER `resumeTmux` has already started a harness, and
            // until 27 Aug each of them returned without ending it — so the
            // card said "that session was closed and couldn't be reopened
            // here" while the process it had just created went on running and
            // writing to the transcript, owned by nobody.
            //
            // That is the whole duplicate mechanism, in the app's own log:
            //
            //     goTo: e73e8975 is hand-started - transferring to tmux
            //     transfer: the resumed pane (/dev/ttys042) is not on any
            //               live tmux server
            //     goTo: transfer ended but did not restart e73e8975
            //
            // The spawn SUCCEEDED; recognising the pane it had just made is
            // what failed (the 27 Aug locale bug made every pane lookup
            // miss). The reader, told it had failed, pressed the button
            // again — and each press left another live writer behind. Three
            // accumulated on one session id in twenty-four seconds.
            //
            // So a transfer that cannot verify its own pane now takes back
            // what it started. A failure has to be a rollback, or it is a
            // leak wearing a failure's message.
            var spawnedTty: String?
            func failed(_ why: String, worthRetrying: Bool = true) -> Outcome {
                SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) \(why)")
                if let tty = spawnedTty {
                    // Addressed by the session id, not a binary name, for the
                    // same reason the guard is: it is the one token certain
                    // to be in a resume argv, whichever harness this is.
                    if let stray = ProcessProbe.pid(onTty: tty, containing: sessionId) {
                        let outcome = SessionTermination.end(
                            pid: stray, named: "\(sessionId) (orphaned by a failed transfer)",
                            expectedTty: tty,
                            expectedCommand: launch.adapter.processCommandFragment)
                        SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) rolled back the "
                            + "process it had started on \(tty) (pid \(stray)): \(outcome)")
                    } else {
                        SessionLauncher.trace?("transfer: \(sessionId.prefix(8)) found nothing "
                            + "left to roll back on \(tty)")
                    }
                }
                guard ended else { return .refused(why) }
                // The process is gone and this app could not bring it back, so
                // the only recovery worth offering is the one that does not run
                // through this app at all.
                return .endedButNotRestarted(
                    why, worthRetrying: worthRetrying,
                    manualRevival: SessionLauncher.manualRevival(
                        sessionId: sessionId, directory: resolvedDirectory, launch: launch))
            }
            let resumed = resumeTmux(sessionId: sessionId, directory: resolvedDirectory,
                                     launch: launch, exemptFromGuard: endedPid)
            guard case .success(let pane) = resumed else {
                guard case .failure(let error) = resumed else {
                    return failed("could not start a tmux pane to resume into")
                }
                return failed("could not start a tmux pane to resume into — \(error.message)",
                              worthRetrying: error.worthRetrying)
            }
            spawnedTty = pane.paneTty
            guard let pid = (agents.sessions() ?? []).first(where: { $0.sessionId == sessionId })?.pid
            else { return failed("resumed under tmux but hasn't reappeared in agents --json yet") }
            return .moved(pane: pane, pid: pid)
        }

        /// The optional-shaped answer, for the two callers that route the
        /// same way whatever went wrong (`Coordinator.dispatch`'s resumeTwin
        /// and `tbase dispatch`, which both fall through to their own
        /// no-pane refusal).
        public static func toTmux(
            sessionId: String,
            launch: HarnessLaunch,
            directory: String? = nil,
            agents: any ClaudeAgentsReading = ClaudeAgentsCLI()
        ) -> (pane: TmuxPaneAddress, pid: Int)? {
            attempt(sessionId: sessionId, launch: launch,
                    directory: directory, agents: agents).moved
        }
    }

    /// What actually happened when TB tried to bring a Codex session under
    /// its control via `attemptCodexResume`. `resumeTmux` alone only
    /// confirms a PANE came up — not whether the resume itself succeeded,
    /// since a losing `codex resume <id>` does not exit immediately
    /// (`CodexAdapter.resumeConflictNeedle`'s doc comment has the measured
    /// detail); "the pane exists" is not evidence of anything here.
    public enum CodexResumeOutcome: Sendable, Equatable {
        /// The resume succeeded; TB now owns this session's pid, on the
        /// same footing as any session it launched itself.
        case attached(tty: String)
        /// Codex's own single-writer lock refused a second writer. The
        /// session is live somewhere TB does not control — resolved design
        /// (2026-08-22-tb-codex-hand-started-adoption): TB signals nothing
        /// to it, the caller asks the human to end it in their own
        /// terminal, then retries.
        ///
        /// **Only ever returned on evidence**: Codex's own conflict text on
        /// the screen, or a live holder the `ResumeGuard` actually found. A
        /// resume that merely died fast is `.exitedWithoutResuming` — see
        /// its doc comment for what that distinction cost.
        case alreadyLive
        /// The resume came up and STOPPED on a screen TB will never press
        /// through (`CodexAdapter.neverAutoAcceptNeedles`: the hooks-review
        /// consent, the update chooser). The process is alive, the pane is
        /// TB's, and the session is not resumed: it is waiting for a human.
        ///
        /// A first-class answer since 11 Sep, when it was a `.failure` and
        /// the caller could not tell it from a launch that never started.
        /// Measured that morning: `revive()` treated any non-attached answer
        /// as "already running somewhere, adopt it", adopted the process
        /// sitting on the update chooser, said "✓ RESUMED", and the next
        /// dictation was typed into the menu. Its Return chose "1. Update
        /// now", the installer ran, and the session died with the words in
        /// it. A pane waiting on a question is not a session to adopt, and
        /// this case is how the caller knows.
        ///
        /// `says` is the written sentence for the human (never lifted from
        /// the screen); `screen` is the pane's meaningful tail, the evidence.
        case stoppedOnPrompt(says: String, screen: String, pane: TmuxPaneAddress)
        /// The resume process ended on its own and nothing said the session
        /// was live elsewhere. `lastScreen` is the last non-empty capture of
        /// its pane, which is normally Codex's own error, verbatim.
        ///
        /// This case exists because it used to be spelled `.alreadyLive`.
        /// Phase one's rule was "the pane died inside the grace window", and
        /// EVERY reason a resume can die fast — a sub-agent id, a deleted
        /// rollout, a flag the installed Codex no longer takes, a schema
        /// migration — arrived at the user as "it's already running
        /// somewhere I don't control. End it in that terminal." On 1 Sep
        /// that sentence was returned three times in three minutes about
        /// three sub-agent threads, while Codex had been printing the
        /// reason on the pane the whole time:
        ///
        ///     thread/resume failed: cannot resume an unloaded multi-agent
        ///     v2 sub-agent through its parent; resume the parent first
        ///
        /// Nobody read it, because nothing captured it. The screen is now
        /// captured on every death-check tick, so the pane's own words
        /// outlive the pane (CLAUDE.md's standing rule that a refusal names
        /// its reason; commit c2afa11, "'I don't know' is not spelled
        /// 'idle'").
        case exitedWithoutResuming(lastScreen: String?)
    }

    /// Pure half of `attemptCodexResume`'s poll loop, testable against
    /// captured screens without a live tmux pane — the same split
    /// `TmuxTransport.classifyPromptLine` already keeps between reading a
    /// screen and deciding what it means.
    enum CodexResumePoll: Equatable {
        case alreadyLive
        case attached
        case inconclusive
    }

    /// The one sentence worth repeating out of a whole captured pane.
    ///
    /// A pane is 50 lines of banner, box-drawing and blank space around one
    /// line that says what went wrong. Handing the whole capture to a
    /// receipt or a log line buries the sentence that matters; handing over
    /// the FIRST line hands over the Codex logo. So: the last line
    /// mentioning a failure, whitespace collapsed, capped at a length a
    /// human reads rather than scrolls.
    ///
    /// Pure and total. An unrecognisable screen returns its last non-empty
    /// line rather than nothing — half an answer beats a confident silence,
    /// which is the whole point of the case this serves.
    public static func pointOfFailure(in screen: String, limit: Int = 220) -> String {
        let lines = screen
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let needles = ["error", "failed", "cannot", "refus", "denied", "not found", "no such"]
        let interesting = lines.filter { line in
            let lower = line.lowercased()
            return needles.contains { lower.contains($0) }
        }
        // The whole failure, not its first line: Codex wraps one error across
        // several, and the actionable half ("resume the parent first") is
        // never on the first of them.
        let chosen = interesting.isEmpty
            ? Array(lines.suffix(1))
            : interesting
        let joined = chosen.joined(separator: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        guard joined.count > limit else { return joined }
        return joined.prefix(limit).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The screen this launcher must never press through, if the pane is on
    /// one. Pure, so the verdict can be pinned against a captured screen:
    /// the 11 Sep chooser is in the tests verbatim.
    public static func blockingPrompt(on screen: String, spec: TrustPromptSpec)
        -> TrustPromptSpec.RecognizedPrompt? {
        spec.neverAutoAcceptNeedles.first { screen.contains($0.needle) }
    }

    static func classifyCodexResumeScreen(_ text: String, settledNeedle: String?) -> CodexResumePoll {
        if text.contains(CodexAdapter.resumeConflictNeedle) { return .alreadyLive }
        if let settledNeedle, text.contains(settledNeedle) { return .attached }
        return .inconclusive
    }

    /// Attempts to bring a Codex session under TB's control, and reads
    /// Codex's OWN answer rather than trusting the spawn alone — the
    /// resolved design in full: no pid is ever guessed at, TB simply tries
    /// the resume and reports whichever of the two real outcomes actually
    /// happens.
    ///
    /// Two real bugs, both caught only by running this against a genuinely
    /// live conflicting session (22 Aug), not by reasoning about the
    /// measured error text alone:
    ///
    /// 1. `command` must be passed explicitly as `"codex"`. `resumeTmux`'s
    ///    own default is `defaultCommand` (`AgentDefaults.load()`), a
    ///    Claude-Code-specific, user-configurable setting — leaving it off
    ///    launches `claude resume <id>`, not `codex resume <id>`. The first
    ///    run of this function hit Claude Code's own directory-trust prompt
    ///    instead of Codex's resume-conflict screen, because that is
    ///    genuinely what it ran.
    ///
    /// 2. A losing `codex resume <id>` does NOT keep its error visible for
    ///    several seconds. Timed precisely (0.25s samples): the process,
    ///    and with it the only window in its tmux session, is gone within
    ///    under a second — confirmed twice. An earlier pass through this
    ///    same investigation concluded the opposite ("stays open for
    ///    several seconds") from a manual capture that turned out to have
    ///    its own trailing `sleep` propping the pane open after codex had
    ///    already exited — an artifact of the measuring harness, not real
    ///    Codex behavior, and wrong to have generalized from. Polling
    ///    screen text on a ~1s interval, as the first version of this
    ///    function did, reliably missed the whole window: it would not
    ///    even take its first sample until after the pane was already gone.
    ///    The reliable signal is therefore PANE SURVIVAL through a short
    ///    grace window, checked tightly (`deathCheckInterval`/
    ///    `deathCheckCount`, ~3s by default) — not matched screen text,
    ///    which is kept only as a defense-in-depth bonus in phase two below
    ///    for whatever fraction of cases it happens to still be visible in.
    ///
    /// `resumeTmux` is called with `acceptTrustPrompt: false`: its usual
    /// path (`watchForTrustPrompt`) has no needle for a resume-conflict
    /// screen and would burn its own ~30s budget waiting for something
    /// that, per the above, is gone in under a second — consuming the one
    /// window this function needs before its own polling even starts. This
    /// function's phase two covers trust needles itself instead.
    ///
    /// Neither phase reaching a conclusive answer within its budget is
    /// reported as a failure, never silently read as success — the same
    /// "typing fails CLOSED" doctrine `DispatchTransport` already applies
    /// to injecting into a session TB cannot verify.
    ///
    /// Blocks up to `(deathCheckInterval * deathCheckCount) +
    /// (settlePollInterval * settleMaxPolls)` seconds (~23s by default);
    /// call off-main, same contract `resume` already carries.
    /// The launch a RESUME uses: the configured command for that harness,
    /// which is exactly what a fresh launch of it gets.
    ///
    /// Named rather than inlined so a test can hold it. The regression it
    /// guards is invisible from outside the process, which is why it survived
    /// two days unnoticed: a bare `codex` resumes perfectly well right up
    /// until a flag the fresh path carries starts mattering, and then it stops
    /// on a menu nobody is watching and reports only that it never settled.
    public static func resumeLaunch(for adapter: any HarnessAdapter) -> HarnessLaunch {
        HarnessLaunch(harness: adapter.id)
    }

    /// A session that is ALREADY RUNNING is not a failed revive. It is one we
    /// lost track of, and the fix is to take it back rather than report a
    /// dead end.
    ///
    /// How TB loses one: a revive launches the pane, something downstream
    /// fails to confirm registration, and no ownership record is written. The
    /// process is fine and running; TB simply has no address for it. The row
    /// then still offers "revive", and the next click is refused by the
    /// guard that exists to stop a second writer forking the transcript. Both
    /// halves are behaving correctly and the user is stuck (31 Aug: pid 46356
    /// alive for thirteen minutes while the record still named a pid that
    /// died the day before).
    ///
    /// Everything needed is already known at the point of refusal: the guard
    /// found the live pid, and `Tmux.pane(forPid:)` turns it into an address.
    /// Returns the pane it adopted, or nil when there is nothing to adopt.
    @discardableResult
    public static func adoptRunningCodex(
        sessionId: String,
        cwd: String?,
        ownership: any SessionOwnershipStore = FileSessionOwnershipStore.shared
    ) -> TmuxPaneAddress? {
        let holders = ResumeGuard.check(sessionId: sessionId).holders
        guard let holder = holders.first else { return nil }
        // By pid first, because that is the process the guard actually saw;
        // by session id second, for a holder whose pane runs it under a shell.
        guard let pane = TmuxOwnership.pane(forPid: holder.pid)
                ?? TmuxOwnership.pane(forSessionId: sessionId, pid: holder.pid)
        else { return nil }
        ownership.record(SessionOwnershipRecord(
            sessionId: sessionId, harness: CodexAdapter().id, pid: holder.pid,
            paneId: pane.paneId, socketName: pane.socketName,
            sessionName: pane.sessionName, paneTty: pane.paneTty, cwd: cwd))
        return pane
    }

    @discardableResult
    public static func attemptCodexResume(
        sessionId: String,
        directory: String,
        adapter: CodexAdapter = CodexAdapter(),
        deathCheckInterval: TimeInterval = 0.25,
        deathCheckCount: Int = 12,
        settlePollInterval: TimeInterval = 1.0,
        settleMaxPolls: Int = 20,
        ownership: any SessionOwnershipStore = FileSessionOwnershipStore.shared
    ) -> Result<CodexResumeOutcome, ScriptError> {
        // The CONFIGURED command, not a bare binary. Robert's 12 Aug ruling is
        // that "any new or revived session gets launched under the same
        // parameters", and AgentDefaults says the same in its own words:
        // resume is not a second setting. This line was the one place that
        // ruling did not hold, and on 28 Aug it started costing something.
        //
        // `--dangerously-bypass-hook-trust` landed in `codexFallback` that day,
        // because Codex will not run a hook whose config it has not had
        // reviewed and does not say so when it declines. A FRESH launch got the
        // flag. A resume got `codex resume <id>`, hit "Hooks need review", and
        // sat on a menu nobody was watching until the settle poll gave up.
        //
        // The bare binary came from 26 Aug (a7c390b), where the failing command
        // was `codex --dangerously-bypass-approvals-and-sandbox --resume <id>`.
        // That was the ARGUMENT FORM, not the flags: Codex wants a `resume`
        // subcommand and was handed Claude Code's `--resume`. The adapter's
        // `resumeArguments` fixes that at the source now, so the caution this
        // line encoded is spent, while its cost is not.
        switch resumeTmux(sessionId: sessionId, directory: directory,
                          launch: resumeLaunch(for: adapter),
                          acceptTrustPrompt: false) {
        case .failure(let error):
            return .failure(error)
        case .success(let pane):
            /// What a fast death MEANS, decided on evidence rather than on
            /// the death itself. Codex's conflict text is the first-class
            /// answer; a holder the guard can actually see is the second;
            /// everything else is honestly unknown and carries the screen.
            func verdictForDeath(_ lastScreen: String?, _ how: String)
                -> Result<CodexResumeOutcome, ScriptError> {
                if let lastScreen, lastScreen.contains(CodexAdapter.resumeConflictNeedle) {
                    Self.trace?("attemptCodexResume: \(sessionId.prefix(8)) \(how) — "
                        + "already live elsewhere (conflict text on the last screen)")
                    return .success(.alreadyLive)
                }
                if let holder = ResumeGuard.check(sessionId: sessionId).holders.first {
                    Self.trace?("attemptCodexResume: \(sessionId.prefix(8)) \(how) — already "
                        + "live elsewhere (pid \(holder.pid) holds it)")
                    return .success(.alreadyLive)
                }
                Self.trace?("attemptCodexResume: \(sessionId.prefix(8)) \(how) and nothing "
                    + "says it is live elsewhere. Its last screen said: "
                    + (lastScreen.map { "\"\(Self.pointOfFailure(in: $0))\"" }
                        ?? "nothing we managed to capture"))
                return .success(.exitedWithoutResuming(lastScreen: lastScreen))
            }

            // Phase one: does the pane survive the grace window at all?
            //
            // The screen is captured on EVERY tick, not read once at the end:
            // by the time `has-session` fails the pane is gone and with it
            // everything Codex printed. Keeping the last non-empty capture is
            // what makes a fast death able to say why it happened.
            var lastScreen: String?
            for _ in 0..<deathCheckCount {
                usleep(UInt32(deathCheckInterval * 1_000_000))
                if case .success(let text) = Tmux.run(
                    ["capture-pane", "-p", "-t", pane.stableTarget],
                    socket: pane.socketName, timeout: 2),
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lastScreen = text
                }
                if case .failure = Tmux.run(["has-session", "-t", pane.sessionName],
                                            socket: pane.socketName, timeout: 2) {
                    return verdictForDeath(lastScreen, "exited within "
                        + "\(deathCheckInterval * Double(deathCheckCount))s")
                }
            }

            // Phase two: survived the grace window — wait for it to
            // actually settle (or handle a trust prompt on the way).
            let spec = adapter.trustPrompt
            for _ in 0..<settleMaxPolls {
                usleep(UInt32(settlePollInterval * 1_000_000))
                guard case .success(let text) = Tmux.run(
                    ["capture-pane", "-p", "-t", pane.stableTarget],
                    socket: pane.socketName, timeout: 3)
                else {
                    // Exited late, past the fast-death window checked above.
                    // It still gets asked for evidence rather than assumed:
                    // "an ordinary interactive resume does not exit on its
                    // own" is a reason to look, not a verdict.
                    return verdictForDeath(lastScreen, "exited during settle-wait")
                }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lastScreen = text
                }
                // NAME THE SCREEN, not the category. "needs a human choice"
                // told you a class; the pane in front of you is a fact, and the
                // difference is an hour of diagnosis. The 29 Aug hang reported
                // only that it never settled, which sent the first reading of it
                // to a load hypothesis that was wrong twice over.
                if let spec, let blocking = Self.blockingPrompt(on: text, spec: spec) {
                    // The needle names the screen for the log; the written
                    // sentence is what a person gets. Same split as the launch
                    // watcher, and this is the fourth call site that had it
                    // backwards: a resume that stops on Codex's hooks-review
                    // dialog is the SAME dialog a launch stops on, so it must
                    // not be described in a different, worse way.
                    //
                    // A SUCCESS with a name, not a failure. The pane is up and
                    // it is ours; what it is not is resumed. Returned as
                    // `.failure` until 11 Sep, which read to the caller as
                    // "not attached, so adopt whatever is running", and what
                    // was running was the update chooser.
                    let tail = TrustPromptWatcher.meaningfulTail(text)
                    Self.trace?("attemptCodexResume: \(sessionId.prefix(8)) stopped on "
                        + "\"\(blocking.needle)\" and only you can answer it; standing down. "
                        + "Its screen says: " + tail)
                    return .success(.stoppedOnPrompt(says: blocking.says, screen: tail, pane: pane))
                }
                switch Self.classifyCodexResumeScreen(text, settledNeedle: spec?.settledBannerNeedle) {
                case .alreadyLive:
                    Self.trace?("attemptCodexResume: \(sessionId.prefix(8)) already live elsewhere "
                        + "(conflict text matched)")
                    return .success(.alreadyLive)
                case .attached:
                    // The real agent pid, not tmux's own `#{pane_pid}` —
                    // see `ProcessProbe.pid(onTty:containing:)`'s doc
                    // comment for why the two can differ and why a needle
                    // match, not a prefix match, is what finds it correctly.
                    // A miss (nil) records nothing, on purpose: a record
                    // whose pid this function does not actually trust is
                    // exactly what `verifiedCurrent` exists to refuse later
                    // anyway, so there is no point writing one now.
                    if let pid = ProcessProbe.pid(onTty: pane.paneTty, containing: sessionId) {
                        ownership.record(SessionOwnershipRecord(
                            sessionId: sessionId, harness: adapter.id, pid: pid,
                            paneId: pane.paneId, socketName: pane.socketName,
                            sessionName: pane.sessionName, paneTty: pane.paneTty,
                            cwd: directory))
                    } else {
                        Self.trace?("attemptCodexResume: \(sessionId.prefix(8)) attached but "
                            + "its real pid could not be found on \(pane.paneTty) — pane recorded, "
                            + "pid-based liveness checks on this record will fail closed")
                    }
                    Self.trace?("attemptCodexResume: \(sessionId.prefix(8)) attached")
                    return .success(.attached(tty: pane.paneTty))
                case .inconclusive:
                    if let spec, spec.promptNeedles.contains(where: { text.contains($0) }) {
                        Tmux.run(["send-keys", "-t", pane.stableTarget, "Enter"],
                                 socket: pane.socketName)
                        Self.trace?("attemptCodexResume: \(sessionId.prefix(8)) accepted the "
                            + "trust prompt on resume")
                    }
                    continue
                }
            }
            let waited = Int(settlePollInterval * Double(settleMaxPolls))
            return .failure(ScriptError(message: "attemptCodexResume: \(sessionId.prefix(8)) "
                + "survived the death check but never settled within \(waited)s"))
        }
    }

    /// Bring a session that has exited back, in its own directory.
    ///
    /// Ruled 11 Aug: an agent does not stop existing when its process ends, and
    /// its history should be reachable rather than merely readable. `--resume`
    /// is the whole mechanism — Claude Code keeps the conversation under the
    /// same id and appends to the same transcript, verified across 30 days of
    /// this machine's archive (no two transcripts share a message uuid), so the
    /// row that comes back is the row that left rather than a copy of it.
    ///
    /// The caller must have positive evidence the session is GONE. Resuming one
    /// that is still running leaves the original process alive and adds a
    /// second live entry under the same id, which crashed the app twice (06 Aug
    /// 14:35, 07 Aug 17:39, the second eighteen seconds after a resume). The
    /// guard lives at the call site because that is where liveness is known;
    /// this function is the mechanism, not the policy.
    ///
    /// Accepts the directory-trust prompt, exactly as `launch` does.
    ///
    /// Routed through `resumeTmux` (22 Aug), not the AppleScript/Terminal.app
    /// path this used until today. That path existed for one real reason,
    /// stated once and worth keeping: a resume of a long session offers
    /// "resume from summary" or "resume full session as-is," the full option
    /// "will consume a substantial portion of your usage limits," and a
    /// revived session sitting on that question with no visible window would
    /// be a lamp lying about being ready. Two things closed that gap without
    /// needing a visible window at all: `WaitingAt.resumePrompt` (ruled 19
    /// Aug) already surfaces this exact dialog in the grid's own lamp state,
    /// read from `claude agents --json` — which reports it identically
    /// whether the process sits in Terminal.app or a tmux pane — so the
    /// human is never left staring at a false-green row. And `TerminalTabFocus`
    /// (fixed 22 Aug, same day) is now a working "go look at it" door for a
    /// tmux pane specifically, where none existed before. Terminal.app's
    /// `activate` was this function's only way to guarantee visibility before
    /// today; it no longer is the only way, so it is no longer the right way.
    ///
    /// Blocks up to ~30s while watching; call off-main.
    @discardableResult
    public static func resume(
        sessionId: String,
        directory: String,
        launch: HarnessLaunch,
        acceptTrustPrompt: Bool = true,
        whenSignedOut: SignedOutStart = .refuses
    ) -> Result<TmuxPaneAddress, ScriptError> {
        // The tty travels back out, where it used to be dropped here.
        //
        // A caller that cannot name the pane cannot ask it anything, and the
        // revive path's "launched but never registered" branch spent its whole
        // life logging an absence for exactly that reason — the address of the
        // thing that could have explained it was discarded one frame up. Same
        // shape `launchTmux` and `resumeTmux` already return.
        switch resumeTmux(sessionId: sessionId, directory: directory, launch: launch,
                          acceptTrustPrompt: acceptTrustPrompt, whenSignedOut: whenSignedOut) {
        case .success(let pane):
            return .success(pane)
        case .failure(let error):
            Self.trace?("revive FAILED for \(sessionId.prefix(8)): \(error.message)")
            return .failure(error)
        }
    }

    /// What a pane is actually showing, asked directly, for the moment a
    /// launch did not land the way it was supposed to.
    ///
    /// "A process is alive on the tty" is not the same fact as "the agent
    /// started", and conflating them is what shipped on 26 Aug: a Codex pane
    /// frozen on an update prompt has a perfectly healthy `codex` process in
    /// it, so the liveness probe said yes and the panel announced a launch
    /// over a menu. The harness's own banner is the narrower, truer question,
    /// and the adapter has always known how to ask it.
    public enum PaneState: Sendable, Equatable {
        /// The harness's banner is up: this TUI started, and whatever it is
        /// waiting for, it is waiting the way it is supposed to.
        case started
        /// Something else is on screen — an update prompt, an auth screen, a
        /// picker nobody has named yet. Carries the text, because the whole
        /// lesson of 27 Aug is that this is the part worth keeping.
        case stopped(screen: String)
        /// No resolvable pane, or nothing readable in it.
        case unknown
    }

    /// Whatever the pane is showing, with no verdict attached.
    ///
    /// `paneState` answers "did this start?", and for Claude Code it always
    /// answers yes, because `settledBannerNeedle` is the word "Claude" and
    /// every dialog that harness draws contains it — the theme picker's code
    /// sample says `Hello, Claude!`, the sign-in screen says "Claude account",
    /// the trust dialog says "Claude Code may read files in this folder".
    /// Reproduced 3 Sep against claude 2.1.260 on a first-run profile.
    ///
    /// So the launch path stopped asking. It reports what it SAW rather than
    /// what it concluded, and the conclusion comes from registration, which
    /// is a fact rather than a reading. This is the same rule the give-up
    /// branch in `TrustPromptWatcher` already states about itself: a line
    /// naming only its expectation is unfalsifiable.
    /// Read the pane a launch actually created, without resolving its tty
    /// again. A delayed registration callback may run after that tty has been
    /// recycled; the stable session target then fails closed instead of
    /// returning the next agent's screen.
    public static func paneTail(pane: TmuxPaneAddress) -> String {
        guard case .success(let text) = Tmux.run(
            ["capture-pane", "-p", "-t", pane.stableTarget],
            socket: pane.socketName, timeout: 3)
        else { return "" }
        return TrustPromptWatcher.meaningfulTail(text)
    }

    /// What a pane is asking, for a card that has to say it.
    ///
    /// `says` is the adapter's own written sentence for a screen it
    /// recognises (`RecognizedPrompt.says`, "the sentence is written, never
    /// lifted"); nil for a screen nobody named. `tail` is the evidence
    /// either way, the bottom of the pane as `paneTail` reads it.
    ///
    /// One capture, recognised on the WHOLE screen. `paneTail` alone could
    /// not do this: a needle sits on a dialog's headline, and the external
    /// imports dialog is ten lines tall, so the six-line tail never carried
    /// its headline and no needle could match it (21 Sep).
    public static func paneQuestion(pane: TmuxPaneAddress,
                                    adapter: any HarnessAdapter) -> (says: String?, tail: String) {
        guard case .success(let text) = Tmux.run(
            ["capture-pane", "-p", "-t", pane.stableTarget],
            socket: pane.socketName, timeout: 3)
        else { return (nil, "") }
        let says = adapter.trustPrompt.flatMap {
            TrustPromptWatcher.recognisedQuestion(on: text, spec: $0)
        }
        return (says, TrustPromptWatcher.questionTail(text))
    }

    public static func paneState(pane: TmuxPaneAddress,
                                 adapter: any HarnessAdapter) -> PaneState {
        guard let spec = adapter.trustPrompt,
              case .success(let text) = Tmux.run(
                ["capture-pane", "-p", "-t", pane.stableTarget],
                socket: pane.socketName, timeout: 3)
        else { return .unknown }
        return classifyPaneScreen(text, spec: spec)
    }

    /// Pure half of `paneState`, the same read-it/decide-it split
    /// `classifyCodexResumeScreen` and `TmuxTransport.classifyPromptLine`
    /// already keep — so the decision is testable against captured screens
    /// (including the real Codex update prompt) with no live pane.
    static func classifyPaneScreen(_ text: String, spec: TrustPromptSpec) -> PaneState {
        if spec.neverSettledNeedles.contains(where: { text.contains($0) }) {
            return .stopped(screen: TrustPromptWatcher.meaningfulTail(text))
        }
        if text.contains(spec.settledBannerNeedle) { return .started }
        if let noPrompt = spec.startedWithNoPromptNeedle, text.contains(noPrompt) { return .started }
        return .stopped(screen: TrustPromptWatcher.meaningfulTail(text))
    }

    /// Put a real window on a pane — the same door `onNeedsHuman` opens, and
    /// the same one Go to Agent uses, lifted out of the trust watcher's
    /// closure so a caller that is not a watcher can open it too.
    ///
    /// A launch is detached because a launch that is WORKING needs no window
    /// ("starting an agent is a background act", `launch`'s own comment). The
    /// instant it stops needing that description, the reason evaporates:
    /// detached while it is progressing, attached the moment it is not.
    /// Open only the tmux session captured at launch. If it has exited, its
    /// unique name no longer resolves and no unrelated pane is opened.
    @discardableResult
    public static func showPane(pane: TmuxPaneAddress, why: String) -> Bool {
        guard case .success = Tmux.run(
                ["has-session", "-t", pane.stableTarget],
                socket: pane.socketName, timeout: 2)
        else {
            Self.trace?("showPane: \(pane.sessionName) on \(pane.paneTty) — \(why), "
                + "but no window could be opened for it")
            return false
        }
        // Through `showSync` rather than a hand-built script, so this uses
        // the one window GO TO AGENT uses and does not open a second.
        let opened = TerminalTabFocus.showSync(pane: pane)
        guard opened == .focused else {
            Self.trace?("showPane: \(pane.sessionName) on \(pane.paneTty) — \(why), "
                + "but opening a window failed: \(opened)")
            return false
        }
        Self.trace?("showPane: opened \(pane.sessionName) on \(pane.paneTty) — \(why)")
        return true
    }


    /// Watch a just-launched pane; if the harness's trust prompt renders,
    /// press Return once and STOP. The single press and immediate return
    /// are load-bearing (ruled 12 Aug, PR #34, against the AppleScript
    /// predecessor this collapsed from — 23 Aug): on a resume, the screen
    /// after trust offers "resume from summary / full", and the full
    /// option is a usage-limit spend that stays with the user. Answering
    /// once and leaving is what keeps this watcher safe on both the launch
    /// and revive paths.
    ///
    /// Measured on a real revive (12 Aug, session bd28a0a1, 753k tokens, so
    /// the stakes were live, not hypothetical):
    /// - Registration and the first transcript append happen BEFORE the
    ///   resume-choice prompt is answered, so a revived session reads LIVE in
    ///   `claude agents --json` while it is actually blocked on that
    ///   question. The trust prompt is the opposite: nothing registers until
    ///   it is answered. Liveness is not evidence the pane needs no attention.
    /// - A second Return on the resume prompt would pick "summary
    ///   (recommended)", the cheap option — wrong owner, not catastrophe.
    ///   The early return in `TrustPromptWatcher.watch` is what keeps that
    ///   press from happening.
    ///
    /// The needle wording itself has rotted before and will again: "Do you
    /// trust" was the pre-2.1 Claude Code prompt; v2.1.x renders "Quick
    /// safety check: … ❯ 1. Yes, I trust this folder" — matched on "trust
    /// this folder", with the old needle kept for older CLIs. The
    /// started-sentinel was `? for shortcuts` (also gone); it is now the
    /// banner word "Claude" — capital C, so the lowercase `claude` in the
    /// echoed launch command cannot satisfy it. Two consecutive sightings,
    /// because a single read can catch the pane mid-boot.
    ///
    /// Verified live 19 Aug against a real tmux pane: the v2.1 "trust this
    /// folder" screen read cleanly through capture-pane and a single
    /// send-keys Enter accepted it, with registration correctly absent
    /// until it did. Before 23 Aug this loop had a second implementation
    /// (the old watcher's own AppleScript read/press over a
    /// Terminal.app tab, one hand-copied 40-line pair for the transport
    /// that no longer exists) — deleted, not merely superseded, once the
    /// Terminal-tab overload stopped being reachable through anything
    /// but this one.
    /// `onNeedsHuman` is the panel's half of the same event, added 27 Aug.
    /// Opening the window is necessary and was never sufficient: a launch you
    /// walked away from puts a window somewhere behind whatever you are
    /// actually looking at, and the panel — the one surface this app promises
    /// you can watch instead of a terminal — went on showing a spinner. The
    /// window is the place to ANSWER; the card is the place to find out there
    /// is something to answer. Optional, so `tbase` and the tests keep the
    /// window-only behaviour they had.
    public static func watchForTrustPrompt(
        pane: TmuxPaneAddress, adapter: any HarnessAdapter = ClaudeCodeAdapter(),
        answerResumePrompt: Bool = false,
        opensWindow: Bool = true,
        onNeedsHuman: (@Sendable (String) -> Void)? = nil
    ) {
        guard let spec = adapter.trustPrompt else { return }
        TrustPromptWatcher.watch(
            spec: spec,
            read: {
                guard case .success(let text) = Tmux.run(
                    ["capture-pane", "-p", "-t", pane.stableTarget],
                    socket: pane.socketName, timeout: 3) else { return nil }
                return text
            },
            press: { steps in
                // Walk the selection onto the accepting row before confirming.
                // One send-keys per press rather than one call with N keys:
                // tmux delivers them as a burst either way, but a TUI that
                // drops a repeat under load loses one row of travel here and
                // the whole keystroke sequence there.
                for _ in 0..<abs(steps) {
                    Tmux.run(["send-keys", "-t", pane.stableTarget,
                              steps > 0 ? "Down" : "Up"],
                             socket: pane.socketName)
                }
                Tmux.run(["send-keys", "-t", pane.stableTarget, "Enter"],
                         socket: pane.socketName)
            },
            trace: Self.trace, label: pane.sessionName,
            answerResumePrompt: answerResumePrompt,
            onNeedsHuman: { question in
                // The panel first, the window second — on purpose. Opening a
                // window is an AppleScript round trip that can take a second
                // and can fail outright (Automation permission, no Terminal);
                // saying WHAT the pane is asking costs nothing and must not
                // queue behind it, least of all on the path where the window
                // never opens.
                onNeedsHuman?(question)
                // The same door Go to Agent uses, called automatically
                // rather than waiting for a click: a screen that genuinely
                // needs the human's own decision is not "resumed" until
                // they can see it (ruled 23 Aug — see the needle's own
                // comment on `ClaudeCodeAdapter.trustPrompt`).
                //
                // Not for a start of an agent that already exists (ruled 2 Dec
                // 2026: "i would like to not open the terminal window when
                // reviving an agent, only go to agent should open the
                // terminal"). Measured that day in app.log: 14 of 33 watches
                // ended on "a screen this launcher does not know", and for a
                // resumed agent that screen is its own finished turn. The row
                // wears the lamp of an agent that waits, and Go to Agent
                // opens the pane.
                guard opensWindow else {
                    Self.trace?("newSession: \(pane.sessionName) was left with no window; "
                        + "a start opens none, and Go to Agent opens it")
                    return
                }
                let opened = TerminalTabFocus.showSync(pane: pane)
                if opened != .focused {
                    Self.trace?("newSession: \(pane.sessionName) needed a human — opening a "
                        + "window failed: \(opened)")
                }
            })
    }
}
