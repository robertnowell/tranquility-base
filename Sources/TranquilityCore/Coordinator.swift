import Foundation

/// The loop. Everything else in this package is a part; this is the assembly.
///
/// Deliberately UI-free so it can be driven from `tbase` and from tests exactly as
/// the app drives it — the integration path and the tested path are the same code.
public struct Coordinator: Sendable {
    public let store: QueueStore
    public let summarizer: SummarizerChain
    /// Stable producing-installation identity, explicitly supplied by managed
    /// composition. Nil keeps legacy intake unchanged; never generate per launch.
    public let localSummaryOriginId: UUID?
    public let speech: SpeechChain
    public let gate: InterruptGate
    /// The one dispatch transport (single-transport cut, 23 Aug — the
    /// `TerminalAppTransport` fallback this property once chose between with
    /// is deleted, not scheduled for deletion; a `resumeTwin` failure now
    /// refuses cleanly in `dispatch` below instead of rerouting through it).
    public let tmuxTransport: any DispatchTransport

    /// Answering an agent that runs somewhere else, or nil on a machine with
    /// no provider configured.
    ///
    /// A SECOND TRANSPORT, chosen before the local pipeline starts rather than
    /// inside it. That pipeline resolves a live process, a pane and a
    /// transcript path, and a remote agent has none of the three; threading
    /// "unless it is remote" through each step would be four guards that have
    /// to agree, which is the shape `HarnessAdapter`'s own header warns about.
    /// One branch, at the top, where the question is asked once.
    public let remoteTransport: (any DispatchTransport)?
    /// Whether an id belongs to a provider rather than to a process on this
    /// Mac. Injected rather than asked of a global, so a test decides.
    public let isRemote: @Sendable (String) -> Bool

    /// TRANSFERS ownership of a hand-started session dispatch resolved no
    /// tmux pane for — the mechanism `dispatch` reaches for BEFORE falling
    /// to `transport`, added 22 Aug alongside `SessionLauncher.resume`'s own
    /// move off AppleScript (same docs/log/architecture-program.md entry). Named for
    /// what it did until 23 Aug — spin up a "dual-live twin" beside the
    /// hand-started process — a design retired the same day it was found to
    /// leave every reply after the first routed to a tmux pane nobody was
    /// watching, with no way back to the terminal the human actually had
    /// open (sessionId f37aaddd). The default implementation now ends the
    /// hand-started process first and confirms it is gone before resuming
    /// under tmux, so there is exactly one live process per session,
    /// afterward, always tmux-owned. Injected exactly like `agents`/
    /// `transport`, not called as a bare static function: real subprocess
    /// spawns (and, now, real terminations) have no place running
    /// unannounced inside a test's `dispatch()` call, the same reasoning
    /// `recovery`'s own doc comment gives for not defaulting network calls
    /// implicitly. `nil` means the transfer failed (the hand-started process
    /// refused to end, or the tmux resume itself failed) or wasn't
    /// attempted; the caller falls back to `transport` exactly as it did
    /// before this existed.
    /// Carries the HARNESS, because a transfer ends the session before it
    /// resumes it and the wrong harness ends an agent it cannot bring back.
    /// It used to take only an id and a directory, so the resume fell back to
    /// the Settings default launcher — which on 26 Aug was Codex, and killed
    /// a Claude Code session trying to reopen it as `codex --resume`.
    public let resumeTwin: @Sendable (_ sessionId: String, _ directory: String,
                                      _ harness: String) -> TmuxPaneAddress?

    /// Starts the process of an agent that has none, when a reply is bound
    /// for it (`AgentStart`, ruled 11 Nov 2026). `nil` means the reply path
    /// never starts anything and refuses as it always did, which is what
    /// every test gets unless it asks: like `resumeTwin`, a real subprocess
    /// has no place running unannounced inside a test's `dispatch()`. The
    /// app passes `AgentStart.forReply` behind its own off switch.
    public let startGone: (@Sendable (_ sessionId: String) -> AgentStart.ForReply)?
    /// Which lamps are on (`LampSwitch.lit`), or nil when no first day is
    /// recorded. With an answer, `waiting()` keeps the owed turns of agents
    /// whose lamp is on and never asks whether a process exists (ruling 7,
    /// 30 Nov 2026). Without one it keeps the rule it had: only agents with
    /// a process. `nil` by default, so a test that does not ask gets the old
    /// rule and reads no file of this machine.
    public let lamps: (@Sendable () -> (on: Set<String>, since: Date)?)?
    /// How long the input box of a process started for a reply has to come
    /// up before the reply gives up. The wait for the process to register is
    /// the start function's alone (`AgentStart.registrationWait`).
    public let startSettle: TimeInterval

    public let enrolment: EnrolmentRegistry
    public let agents: ClaudeAgentsReading
    /// The only source of Codex liveness `waiting()` has — Codex never
    /// appears in `agents` at all, ever, not even after it registers (that
    /// registry is `claude agents --json`, harness-specific by construction).
    /// Found live, 26 Aug, chasing a fresh Codex launch whose greeting card
    /// vanished within five seconds: `SessionSweep` read the freshly-
    /// launched session as permanently "gone" the instant `waiting()` first
    /// polled it, because `live` was built from `agents` alone. A record
    /// written at launch (`AppDelegate+Sessions.swift`, once registration
    /// resolves an id) makes this answerable — see `SessionOwnershipRecord`'s
    /// own doc comment: "the fact Claude Code's own `agents --json` gives
    /// for free and no other harness does."
    public let ownership: any SessionOwnershipStore
    /// Extracted from `Coordinator` into its own injectable type (23 Aug,
    /// Coordinator-split rider) — see `SessionSweep`'s own doc comment for
    /// why. `.shared` by default, matching the old static state's behavior:
    /// one sweep memory per process, however many `Coordinator` values get
    /// constructed around the same store.
    public let sweep: SessionSweep
    /// Injected rather than defaulted at the call site, so tests can run the whole
    /// loop without touching the network. Left implicit, the coordinator's own tests
    /// were quietly uploading silence to a paid transcription API.
    public let recovery: RecoveryChain
    /// Files staged by drag-and-drop to ride the next voice reply (the drop
    /// tray). A reference alongside a value-type Coordinator, like
    /// PreparedSummaries — the panel reads chips synchronously in render().
    public let attachments: AttachmentStore

    /// How long after speaking a session stays the reply target. Long enough to
    /// think, short enough that a reply can't land somewhere you've forgotten about.
    public let replyWindow: TimeInterval

    /// How long a dispatch waits for a session that is not in
    /// `claude agents --json` yet. A brand-new agent can register, bind, and
    /// then briefly drop out again before it has taken any input; without this
    /// the reply was refused and the user was told to try again by hand.
    /// Zero in tests that assert the refusal itself.
    public let readinessGrace: TimeInterval

    public init(
        store: QueueStore,
        summarizer: SummarizerChain = SummarizerChain(),
        localSummaryOriginId: UUID? = nil,
        speech: SpeechChain = SpeechChain(),
        gate: InterruptGate = InterruptGate(),
        tmuxTransport: any DispatchTransport = TmuxTransport(),
        remoteTransport: (any DispatchTransport)? = nil,
        isRemote: @escaping @Sendable (String) -> Bool = { _ in false },
        enrolment: EnrolmentRegistry = EnrolmentRegistry(),
        agents: ClaudeAgentsReading = ClaudeAgentsCLI(),
        ownership: any SessionOwnershipStore = FileSessionOwnershipStore.shared,
        sweep: SessionSweep = .shared,
        recovery: RecoveryChain = RecoveryChain(),
        attachments: AttachmentStore = AttachmentStore(),
        replyWindow: TimeInterval = 15 * 60,
        readinessGrace: TimeInterval = 12,
        startGone: (@Sendable (_ sessionId: String) -> AgentStart.ForReply)? = nil,
        lamps: (@Sendable () -> (on: Set<String>, since: Date)?)? = nil,
        startSettle: TimeInterval = 20,
        resumeTwin: @escaping @Sendable (_ sessionId: String, _ directory: String,
                                         _ harness: String) -> TmuxPaneAddress?
            = { sessionId, directory, harness in
                // Ownership TRANSFER, not a parallel twin (reversed 23 Aug,
                // on the operator's direct correction) — the shared
                // mechanism, `SessionLauncher.OwnershipTransfer.toTmux`, also
                // used by GO TO AGENT for the same reason: no parallel
                // human+tmux session, ever, on ANY interaction with a
                // hand-started session, not just its first dispatch. See
                // that function's own doc comment for the "dual-live is
                // safe" premise this reverses and why.
                SessionLauncher.OwnershipTransfer.toTmux(
                    sessionId: sessionId,
                    launch: HarnessLaunch.forExistingSession(sessionId),
                    directory: directory)?.pane
            }
    ) {
        self.store = store
        self.prepared = PreparedSummaries()
        self.summarizer = summarizer
        self.localSummaryOriginId = localSummaryOriginId
        self.speech = speech
        self.gate = gate
        self.tmuxTransport = tmuxTransport
        self.remoteTransport = remoteTransport
        self.isRemote = isRemote
        self.enrolment = enrolment
        self.agents = agents
        self.ownership = ownership
        self.sweep = sweep
        self.recovery = recovery
        self.attachments = attachments
        self.replyWindow = replyWindow
        self.readinessGrace = readinessGrace
        self.startGone = startGone
        self.lamps = lamps
        self.startSettle = startSettle
        self.resumeTwin = resumeTwin
    }

    // MARK: - Intake

    /// Set by the app. Routing decisions are logged because the one failure that
    /// cannot be undone — words typed into a session you were not talking to —
    /// otherwise leaves no evidence at all.
    public nonisolated(unsafe) static var trace: (@Sendable (String) -> Void)?

    /// Set once by the app, at launch. A message that began with a handoff
    /// has just reached its agent: that agent is a continuation, this is the
    /// first moment its id and its instruction are known together, and it is
    /// the moment it gets a name of its own (see `AgentNamer`).
    ///
    /// Here rather than at the app's send sites because there are four of
    /// those (spoken, confirmed, typed, the manager's) and one of this: every
    /// local send passes through `dispatch`.
    public nonisolated(unsafe) static var onContinuationSent:
        (@Sendable (_ sessionId: String, _ continuation: AgentHandoff.Continuation) -> Void)?

    /// Includes ordinary first messages to native forks and provider clones,
    /// which carry no pasted handoff to identify them.
    public nonisolated(unsafe) static var onMessageSent:
        (@Sendable (_ sessionId: String, _ message: String) -> Void)?

    static func noteContinuation(_ message: String, sessionId: String) {
        onMessageSent?(sessionId, message)
        guard let hook = onContinuationSent,
              let continuation = AgentHandoff.continuation(in: message) else { return }
        hook(sessionId, continuation)
    }

    @discardableResult
    public func intake() throws -> SpoolDrainer.DrainResult {
        let result = try SpoolDrainer(store: store, summaryOriginId: localSummaryOriginId).drain()
        if !result.completed.isEmpty { Self.onTurnsCompleted?(result.completed) }
        return result
    }

    /// Every caller of `intake` files turns, and several discard the result,
    /// so `turn_completed` is raised here rather than at one call site. Set
    /// once by the app; nil in tests, so no test writes telemetry state.
    nonisolated(unsafe) public static var onTurnsCompleted: (@Sendable ([(session: String, harness: String)]) -> Void)?

    /// Summaries computed in memory, ahead of being asked for.
    ///
    /// Summarizing on demand meant every single use began with a wait for a model
    /// call — the whole point is to hear a session while your attention is
    /// elsewhere, and a four-second pause after you press is the tax that makes
    /// you stop pressing. Only the newest turn per session is prepared, which is
    /// also the only one that can be announced, so nothing is paid for twice.
    /// An actor because `Coordinator` is a value type and preparation happens on a
    /// background task while announcement may read it from another.
    actor PreparedSummaries {
        /// Keyed by session, VALID only for one specific latest event.
        ///
        /// Keying by session alone played a stale summary aloud: one prepared for
        /// the Cloudflare-token turn survived while the session moved two turns on,
        /// and the announcement spoke about work the user had already answered. A
        /// summary is a summary OF an event, so the event id is part of its
        /// identity — a mismatch discards rather than serves.
        private var bySession: [String: (latestId: Int64, summary: Summary)] = [:]
        func has(_ id: String, latest: Int64) -> Bool { bySession[id]?.latestId == latest }
        func put(_ summary: Summary, for id: String, latest: Int64) {
            // A pending/free floor is observable, but not a permanent cache hit:
            // the next preparation must GET the same durable operation again.
            guard summary.managedFailure == nil, summary.provider != "none" else { return }
            guard bySession[id].map({ $0.latestId <= latest }) ?? true else { return }
            bySession[id] = (latest, summary)
        }
        /// Read WITHOUT consuming — for warming the audio of something already
        /// prepared. `take` is the announcement path and must stay destructive;
        /// this one must not be, or a prefetch would eat the summary it is
        /// trying to make faster.
        func peek(_ id: String, latest: Int64) -> Summary? {
            guard let entry = bySession[id], entry.latestId == latest else { return nil }
            return entry.summary
        }
        /// Removing on read keeps a summary from being spoken twice.
        func take(_ id: String, latest: Int64) -> Summary? {
            guard let entry = bySession.removeValue(forKey: id),
                  entry.latestId == latest else { return nil }
            return entry.summary
        }

        /// The text sweep (`prepareWaitingText`) runs one at a time. The beat
        /// fires every five seconds and a sweep over six rows can outlast it;
        /// two sweeps would pay for the same summary twice.
        private var sweeping = false
        func beginSweep() -> Bool {
            guard !sweeping else { return false }
            sweeping = true
            return true
        }
        func endSweep() { sweeping = false }

        /// When the sweep last tried each event. A summary that fails is not
        /// cached (`put` refuses it), so without this a provider outage would
        /// cost one model call per waiting row on every beat.
        private var sweptAt: [Int64: Date] = [:]
        func shouldSweep(_ latest: Int64, now: Date, retryAfter: TimeInterval = 60) -> Bool {
            if let last = sweptAt[latest], now.timeIntervalSince(last) < retryAfter { return false }
            sweptAt[latest] = now
            return true
        }
    }

    let prepared: PreparedSummaries
    let managedPreparations = ManagedPreparations()

    /// Share overlapping prepare/announce work, including its receipt. A caller
    /// abandoning audio must not cancel paid work another caller is awaiting.
    actor ManagedPreparations {
        private var pending: [Int64: Task<Summary, Never>] = [:]
        func value(for event: Int64, build: @escaping @Sendable () async -> Summary) async -> Summary {
            if let task = pending[event] { return await task.value }
            let task = Task { await build() }
            pending[event] = task
            let result = await task.value
            pending[event] = nil
            return result
        }
    }
}
