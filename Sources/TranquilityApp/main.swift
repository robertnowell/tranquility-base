import AppKit
import CoreServices
import CryptoKit
import Foundation
import TranquilityCore

/// Menu-bar-only app (`LSUIElement`). No dock icon, no main window.
///
/// This is the shell the loop lives in: it owns the hotkey tap, the microphone, and
/// the permission state that neither can work without. Everything it coordinates —
/// the queue, the summarizer, dispatch — is in TranquilityCore and is exercised by
/// `tbase` without any of this.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var accountsWindow: AccountsWindow?
    var accountRefreshInProgress = false
    var accountActivationObserver: NSObjectProtocol?


    /// Every voice with a checkmark, across BOTH rosters.
    ///
    /// The settings pane draws its ticks from a single array, so it needs the
    /// union — while the STORAGE stays two files, which is what stops a system id
    /// being dialled up as a cloud voice.
    static func checkedVoices() -> [String] {
        VoiceRoster.load() + VoiceRoster.loadSystem()
    }

    var statusItem: NSStatusItem!
    var hotkey: HotkeyMonitor!
    let recorder = Recorder()
    var store: QueueStore?
    /// One row per message, kept on disk and appended to. A new file name,
    /// because the index it replaced has a different shape under the old one.
    let pastAgentSearch = SessionKeywordIndex(cacheURL:
        QueueStore.supportDirectory.appendingPathComponent("session-index.sqlite"))
    var pastAgentPreparation: Task<Void, Never>?
    var pastAgentIndexing: Task<Void, Never>?
    var pastAgentIndexKicked = Date.distantPast
    var pastAgentIndexedAt: Date?
    var pastAgentIndexProgress: (done: Int, total: Int)?
    var coordinator: Coordinator?
    var managedCredits: ManagedCreditSession?
    /// The voice and the transcript, bought on the account. Held so the
    /// transcription session can be ended when the microphone closes.
    var managedAudio: ManagedAudio?
    private var creditIdentityObserver: NSObjectProtocol?
    /// The providers this build can drive, kept so New Agent can start one.
    /// The same instance the coordinator and the poller share, by the rule at
    /// its construction: a reply must never reach a provider the grid is not
    /// showing, and neither must a launch.
    var providerRegistry: AgentProviderRegistry?
    /// Agents running somewhere else, kept current off the main thread.
    ///
    /// Nil on a machine with no provider configured, which is most of them:
    /// the registry is empty, so nothing is started and nothing is drawn.
    var agents: AgentPoller?
    /// Held for the process lifetime. Prod and Dev have different bundle ids,
    /// so LaunchServices cannot arbitrate their shared hotkey and microphone.
    var appOwnership: AppOwnershipLock?
    /// Deep links can arrive before launch finishes, and (because Prod and Dev
    /// have different bundle ids) can arrive in a second process that is about
    /// to lose the shared ownership lock. The loser forwards its queued URLs to
    /// the owner; only the owner drains and acts on them.
    var pendingDeepLinks: [URL] = []
    var deepLinksReady = false
    static let forwardedDeepLink = Notification.Name(
        "com.robertnowell.tranquilitybase.forwarded-deep-link")
    var permissionTimer: Timer?
    var intakeTimer: Timer?
    /// The intake beat, callable out of turn (a remote turn landing).
    var intakeBeat: (@Sendable () -> Void)?
    /// One beat at a time, and a limit on the wait for the next announcement
    /// (issue 833: 8,519 beats queued behind one wait and froze the app).
    let beatGate = BeatGate()
    let preparation = BoundedWork()
    /// The longest a beat waits for the next announcement before it paints.
    /// A summary may take 45 s and a voice clip 20 s, so 60 s is past every
    /// wait that is going to end well.
    static let prepareLimitDefault: Duration = .seconds(60)
    var prepareLimit: Duration = AppDelegate.prepareLimitDefault
    /// The `beatPileUp` drill holds the preparation open through this.
    var prepareForDrill: (@Sendable () async -> Void)?
    /// Grid passes since launch. A count, so a drill reads its own delta.
    var gridPasses = 0
    var inFlightTimer: Timer?
    var utteranceWasInFlight = false
    let onboarding = OnboardingWindow()
    let utterancePlayer = UtterancePlayer()
    let hud = StatusHUD()
    var speakLaunchGreeting: @Sendable (String, String?) async -> Void = { text, voice in
        await GreetingCache.speak(text, voiceId: voice)
    }

    /// Self-update. Lazy because its closures read `hud` and `store`, which are
    /// properties of the object being initialised.
    lazy var updates = Updates(
        panelState: { [weak self] in self?.hud.state ?? .hidden },
        // The delivery window, not the database. This used to ask
        // `unsentReplyCount()`, which counts every row the queue ever left
        // in ready, dispatching or dispatched_unconfirmed, and on 7 Sep that
        // was 129 rows going back weeks: the 0.3.1106 release build found
        // 0.3.1110 two seconds after launch, downloaded it, and then
        // postponed the install every ten seconds for ever, "utterances in
        // flight". No update had ever installed on this machine, and the
        // same would hold for any user after their first unconfirmed reply.
        // `DeliveryInFlight` is what the lamp trusts: a reply is in flight
        // from its capture's close until it lands or its ceiling expires.
        inFlightUtterances: { [weak self] in
            self?.delivering.inFlightSessions().count ?? 0
        },
        log: { Permissions.log($0) })

    var lastStatusLine = "starting…"

    /// A wedge has been shown; the recovery notice is owed when it clears.

    var audioWedgeNoticed = false
    var isBusy = false

    /// The menu-bar badge's waiting count, sampled OFF the main thread.
    ///
    /// `Coordinator.waitingCount()` reaches `ClaudeAgentsCLI.sessions()`, which
    /// runs `claude agents --json` as a child process with an 8-second deadline.
    /// `updateTitle()` called it inline, `refresh()` calls `updateTitle()`, and
    /// the permission timer calls `refresh()` every 1.5 seconds — so the main
    /// thread went into a subprocess wait on a repeating timer. The 6-second
    /// result cache hid it most ticks and hid it completely on a fast machine
    /// with a warm CLI; on the first external user's Mac the crash report caught
    /// thread 0 mid-wait, three frames deep in `Subprocess.run` (incident
    /// 51344D00, 25 Aug).
    ///
    /// That is rule 9 exactly — "anything whose cost a human would feel as a
    /// frozen frame runs detached and hops back for the UI half" — and the
    /// deadline that was added when this last bit (audit R5) bounded how long
    /// the freeze lasts without moving which thread freezes.
    ///
    /// So the badge reads a number and never a process. `refreshWaitingSnapshot`
    /// samples off-main and repaints only on change. The count starts at 0 and
    /// is correct within one probe of launch, which is the honest trade: a badge
    /// that is briefly zero beats a menu bar that is briefly frozen.
    ///
    /// It also warms the shared 6-second cache every tick, so the keypress paths
    /// that still call `waiting()` inline (they need the rows, not a count, and
    /// freshness at the moment of a press is load-bearing) almost always hit a
    /// warm cache instead of a spawn.
    var waitingCountSnapshot = 0

    /// One probe at a time. Without this a slow CLI stacks a new child process
    /// every 1.5 seconds behind the last one that has not come back.
    var waitingProbeInFlight = false

    /// Probes started and probes finished, monotonic.
    ///
    /// `waitingProbeInFlight` cannot answer "did MY probe run", because this
    /// app probes on a 1.5-second timer and the flag belongs to whichever
    /// probe is current. `refreshIsCheapDrill` asserted on it anyway and
    /// failed on the first deploy that ran it: its own probe had long since
    /// completed (the badge had the answer) while the flag read true for the
    /// timer's next one. Counters are the fix, because a count that went up
    /// cannot be somebody else's.
    var waitingProbesStarted = 0
    var waitingProbesCompleted = 0

    /// Tap versus hold on the same chord. A tap plays the next waiting update; a
    /// hold records a reply to whatever last spoke. One gesture, two verbs — which
    /// beats two chords to remember, and the boundary is unambiguous in practice
    /// because nobody holds a key for a third of a second by accident.
    static let tapThreshold: TimeInterval = 0.35

    /// How long the microphone must have been open before a silence-gated
    /// recording is worth saying anything about (ruled 08 Aug). Not a send
    /// threshold — the gate above it is unchanged, and a real 1.2-second "yes,
    /// do it" still goes. This is purely how long you have to have HELD the key
    /// before "no words" is news rather than noise about a slip of the thumb.
    ///
    /// Two seconds because a deliberate utterance is essentially never shorter,
    /// and every sub-second capture the log has ever gated was an accident.
    static let notionalUtterance: TimeInterval = 2.0

    /// Past this, a recording that carried NO signal at all stops being a quiet
    /// room and starts being a broken input. Five seconds of holding a key is a
    /// deliberate, sustained act; a microphone that produced nothing across it
    /// is not waiting for you to speak up, it is not working.
    static let deviceFaultHold: TimeInterval = 5.0
    var pressStartedAt: Date?
    var listeningIndicator: DispatchWorkItem?
    /// Instant-arm (docs/instant-arm.md): when the arm window opened and the
    /// recorder started capturing optimistically. nil = no optimistic capture
    /// live. Consumed at resolution — cleared by the upgrade (replyBegan) and
    /// by the abort (armAborted), never left set across gestures.
    var armedAt: Date?
    /// Whether the arming FACE painted (the legality table refuses it over
    /// capture states; audio can arm without pixels).
    var armedVisually = false
    /// Guards against overlapping announcements. `speech.isSpeaking` is false while
    /// the audio is still being fetched, so two quick taps used to start two
    /// announcements that then talked over each other.
    var isAnnouncing = false
    /// Set when a reply interrupts playback, so the announce task does not undo the
    /// markHeard that made the reply possible.
    var repliedToEventId: String?
    /// The one announcement allowed to exist. See `announceNext`.
    var announceTask: Task<Void, Never>?
    /// Hands-free: the WebRTC peer to the hosted manager (Gateway or dev shim).
    var managerPeer: ManagerPeer?
    /// True from the moment a start begins until a peer exists or it fails.
    ///
    /// `managerIsOn` reads the peer, and on the managed path the peer does not
    /// exist until the Gateway has sold a session — a second or two of network.
    /// A chord press inside that window found hands-free "off" and started a
    /// SECOND one. Measured 27 Sep 22:59:52.676 and 22:59:54.299: two presses,
    /// two purchases, and the second was refused `insufficient_credit` because
    /// the first had already reserved the block. Two real sessions, real money,
    /// from one gesture.
    var managerStarting = false
    /// The word clock for the line being spoken: the first word's own timestamp
    /// and the moment it reached us. Every later word is painted that far after
    /// it, so a burst of events becomes a line lighting up in time with the
    /// voice. Cleared when a new line starts.
    var spokenClock: (firstWordAt: Double, anchoredAt: Date)?
    var managerTask: Task<Void, Never>?
    var managerLastLine = "listening"
    /// Who the developer is talking to right now, carried under the orb until
    /// the stage changes or hands-free ends.
    ///
    /// The `stage` event used to paint "on stage: Planning" and the very next
    /// event — a transcript, a quiet, a tool line — painted over it, so the one
    /// fact you need in order to answer safely ("who am I about to send this
    /// to?") was on screen for under a second. It is a prefix now, not a line.
    var managerStageName: String?
    /// Hosted: how many times in a row the socket ended without anyone asking.
    var managerReconnects = 0
    /// Hosted: the bot ended the session itself (an `idle` line); do not reconnect.
    var managerEndedByIdle = false
    /// Managed: the Gateway session this hands-free run is spending, and the
    /// task that renews it before its block runs out.
    var managerLease: ManagedVoiceLease?
    var managerRenewal: Task<Void, Never>?
    /// Where the ⌃⌥ walk over an all-opened stack has got to. Nil means start
    /// at the top. In memory only, and reset by any fresh or named
    /// announcement — a walk is a gesture in progress, not durable state.
    var lastReplayed: String?
    /// The session this recording is addressed to, captured at the moment the
    /// microphone opens and consumed by the send.
    ///
    /// The send used to re-derive its target when the audio arrived — seconds after
    /// you started talking, through fallback chains that could resolve differently
    /// by then. The HTML button replied to the wrong session exactly that way. What
    /// the panel names while you speak and what the send addresses must be the SAME
    /// stored fact, not two derivations that usually agree.
    var recordingDestination: ReplyDestination?

    /// The launch this capture is answering, when the agent has no id yet.
    ///
    /// Was three fields until 24 Aug — `recordingTarget`, `recordingLaunch` and
    /// `dictationMode` — which is eight representable states for a fact with
    /// three. The misroute that ended that arrangement was the app sitting in
    /// one of the five that were not legal: no launch claim, no adoption yet,
    /// and an `if/else` with nothing to match, which fell through and addressed
    /// six and a half minutes of speech to the previous agent. See
    /// `ReplyDestination`, and `ReplyRouting.destination` for who decides it.

    /// The launch that is still coming up, if any.
    var pendingLaunch: PendingLaunch?
    /// Sessions this app is mid-delivery to, so the grid can say so. See
    /// `DeliveryInFlight`: the target's own transcript cannot know about a
    /// reply until it lands, so for the whole transcribe → confirm → dispatch
    /// window the row read quiet — the one stretch the user KNOWS is busy,
    /// because they started it. Consumed by `lamp(for:sessionId:)`.
    var delivering = DeliveryInFlight()
    /// A session that legitimately WAS live a moment ago and is briefly
    /// absent from `claude agents --json`'s own listing — not dead, just
    /// caught between two polls of a registry that has its own transient
    /// gaps. Found live, 23 Aug: dispatching to a session that had been
    /// running for hours made it vanish from `sessionRowsNow()`'s probe for
    /// 3-5 seconds while it started consuming the new input, which demoted
    /// its row all the way to "closed (revivable)" and knocked it out of
    /// the grid's visible window — worse than stale, it looked like the
    /// session had just died.
    ///
    /// A short grace window, not a fix to the registry itself (this app
    /// does not own `claude agents --json`): consulted and maintained
    /// entirely inside `sessionRowsNow()`.
    static let liveGrace: TimeInterval = 8
    var lastSeenLive: [String: (session: LiveSession, at: Date)] = [:]
    /// How many Codex names the last repaint had. Logged only when it moves,
    /// because the number going to zero is the one thing that renames every
    /// Codex row to its directory at once, and until 31 Aug there was nothing
    /// in the log to see it by — three separate investigations reasoned about
    /// bands while the input was never checked.
    var lastCodexNameCount = -1
    /// Which harness each session runs, rebuilt every repaint from the live
    /// map and the rows. One map, so the card and the grid cannot disagree.
    var harnessById: [String: String] = [:]
    /// Hands-free listening: started by a double-tap of ⌥, ended by a single tap.
    /// Distinct from the push-to-talk flag because releasing a key you are not
    /// holding must not end anything.
    var handsFreeListening = false
    var lastOptionTapAt: Date?
    /// When hands-free listening last opened, so the twin of a ⌥⌥ cannot close
    /// what the first tap opened. See OptionTapDecision's THE TWIN note.
    var listeningStartedAt: Date?
    /// The conversation you are in: set when an announcement starts and kept
    /// through any number of replies, until you explicitly move on (⌃⌥ or dismiss).
    ///
    /// The cursor-derived target could not carry this. Mid-playback the cursor has
    /// not advanced yet, so a reply resolved to the PREVIOUS session — observed:
    /// listening to one session, replying to an older one. And after a send, the
    /// session's own user_prompt_submit lands seconds later, heardThrough stops
    /// matching latest, and the derived target vanishes — which is why a second
    /// message to the same session was so hard. A conversation is an app-level
    /// fact about your attention, not a log-level fact.
    var activeConversation: (sessionId: String, label: String, cwd: String?)? {
        // The hands' cache follows your attention the moment it moves, not
        // one tick later (23 Sep: a typed line sent to the card dismissed
        // five seconds earlier). The tick remains as the backstop.
        didSet { refreshDropTarget() }
    }
    /// The most recent announcement, kept whole so ⌃⌃ can speak its depth-1
    /// (goal, risk, question) from the already-computed brief — no model call,
    /// and the session itself is never woken.
    var lastAnnouncement: Coordinator.Announcement?
    /// Which utterance we have already queued a follow-on render for, so the
    /// eight-per-second highlight tick cannot spawn eight prefetches.
    var warmedAfter: String?

    /// Render the rung the user is most likely to ask for next, WHILE the
    /// current one is playing.
    ///
    /// Deliberately not at turn arrival. Measured over 123 announcements: 72%
    /// get at least one ⌃⌃, and of those essentially every walk opens on
    /// FINDINGS — but a rung is ~1.4x the announcement's length, so rendering
    /// the whole ladder up front is ~4x the credits for a pull a quarter of
    /// announcements never make. Gating on "the main clip is actually playing"
    /// buys the common case at close to its true hit rate, and the fetch hides
    /// entirely under a twenty-second read.
    ///
    /// The MESSAGE rung is `announcement.spoken` verbatim, so its cache key is
    /// the announcement's and it warms for free.
    func warmNextRung(after index: Int, token: String) {
        guard warmedAfter != token else { return }
        warmedAfter = token
        guard let announcement = lastAnnouncement, let coordinator else { return }
        let rungs = SpokenComposition.ladderRungs(for: announcement)
        guard !rungs.isEmpty else { return }
        let next = rungs[index % rungs.count]
        let voice = coordinator.voiceId(for: announcement.event.sessionId)
        let speech = coordinator.speech
        Permissions.log("prewarm: queueing \(next.kind.rawValue) (\(next.spoken.text.count) chars)")
        // Utility priority and detached: this must never compete with the audio
        // currently playing or with the highlight driving off it.
        Task.detached(priority: .utility) {
            await speech.prewarm(next.spoken, voice: voice)
        }
    }

    /// The ⌃⌃ ladder walk: which announcement it belongs to, and the next rung.
    /// A new announcement resets the walk; wrapping past the end is "say again".
    var ladderKey: String?
    var ladderIndex = 0
    /// Ruling 14, REVERSED for spoken cards (Robert, 12 Aug): a finished
    /// announcement or ⌃⌃ pull dwells until a gesture moves it — the reader,
    /// not a clock, decides when the card has been read. The original ruling
    /// (8985bbe, 05 Aug: "no gesture within ~4s returns the panel to the
    /// grid") was made three days after the isPaused hang shipped, so on the
    /// ElevenLabs path it was never once experienced until the hang was fixed
    /// on 11 Aug — and the first real exposure reversed it. The dictation
    /// receipt (ui-pass-7, ruling 5) is a different ruling and still
    /// auto-returns: it is a passive confirmation with nothing left to act on.
    var returnToGridWork: DispatchWorkItem?
    /// Who a dropped file would be staged for, and whose chips the panel is
    /// therefore showing. One value answers both, so what you can see is
    /// always exactly what would ride.
    ///
    /// Cached, and deliberately NOT `resolveReplyContext()`: that probe
    /// shells out for a pid, and this is read on every repaint. Refreshed on
    /// the tick and at every moment that changes the addressee.
    var dropTarget: (sessionId: String, label: String)?
    static let returnToGridDelay: TimeInterval = 4
    /// Incremented every time a reply gesture starts.
    ///
    /// Cancelling the countdown only covers the four seconds it is on screen.
    /// Speaking again during transcription — the gap between letting go and the
    /// window appearing — left the earlier reply in flight with nothing watching
    /// it, so it surfaced and sent anyway. A counter covers both windows and any
    /// future one, because it asks "is this still the reply the user wants" rather
    /// than "is a particular UI state showing".
    var replyGeneration = 0
    /// The transcription attempt the panel is showing, held so the card's
    /// Retry can actually reach it. Everything a fresh attempt needs to run
    /// the SAME capture again: the audio (still in memory), the addressing
    /// facts sendReply consumes (they are nulled as the attempt runs, so a
    /// retry must restore them), and the attempt's pre-minted utterance row
    /// so the superseded twin can be retired from the recent-audio pane.
    /// Cleared when the attempt resolves while still current.
    struct InFlightTranscription {
        let capture: Recorder.Capture
        let utteranceId: String
        let destination: ReplyDestination?
        var task: Task<Void, Never>?
    }
    var inFlightTranscription: InFlightTranscription?
    /// What each agent's lamp looked like on the last tick, for the
    /// `agent_lamp_changed` spine (Core `LampWatch`).
    var lampWatch = LampWatch()
    /// Which rows were amber on the last tick, for the failure spine (Core
    /// `FaultWatch`): the same rows, once per new reason, into `Failures` and
    /// so Sentry and Slack.
    var faultWatch = FaultWatch()
    /// Which agents were live on the last tick, for the exit-reason spine
    /// (Core `ExitWatch`). When one leaves the live set its tmux corpse, if it
    /// left one, is read for why it died and then reaped. See `observeExits`.
    var exitWatch = ExitWatch()
    /// The tmux session name for each live agent, resolved once when it is
    /// first seen and kept so the name is still in hand after the agent is
    /// gone from the registry and can no longer be looked up.
    var paneNameById: [String: String] = [:]
    var exitObservationInFlight = false
    var exitProbesStarted = 0
    var exitProbesCompleted = 0
    var exitProbeRanOffMain = false
    let launchedAt = Date()
    /// Which sessions were already waiting on the previous tick.
    ///
    /// `turnArrived` is honest about a TURN arriving — it keys off rows being
    /// inserted, deliberately, because "a newer turn superseding an older one
    /// leaves the count identical, and that is the commonest case of all." That is
    /// the right trigger for repainting. It is the WRONG trigger for a sound.
    ///
    /// Reported 18 Aug: the return cue fired seconds after a send with nothing new
    /// in the grid. It was not a false positive in the strict sense — a turn had
    /// genuinely landed — but it landed on a session that was ALREADY green, so
    /// nothing the user could act on had changed. A cue that fires when nothing
    /// actionable happened is precisely the cry-wolf failure the cue set exists to
    /// avoid; in ATC an estimated 62-91% of conflict alerts needed no intervention
    /// and controllers learned to distrust them.
    ///
    /// So the SOUND asks a narrower question than the repaint does: did the set of
    /// sessions waiting on you gain a member? nil until the first tick primes it,
    /// so a launch that intakes a backlog stays silent.
    var lastWaitingIds: Set<String>?
    /// The last turn the hail sounded for, as "sessionId:latestId". One hail per
    /// arrival: a tick that re-surfaces the same turn stays quiet — silence after
    /// a hail is "standby", not a request to be hailed again — while a
    /// superseding turn from the same session is a NEW turn and hails anew.
    var lastHailedTurn: String?
    /// The annunciator's last title, so the count logs on change, not per tick.
    var lastMenuBarCount: String?
    /// Consulted only for unprompted surfacing. A keypress is never gated: you
    /// cannot interrupt someone who has just asked for something.
    let gate = InterruptGate(minimumIdleSeconds: 0)

    /// Auditions macOS voices. Long-lived so `stop()` can silence the previous
    /// preview — a per-press instance would leave the old one talking over the new.
    let voicePreview = SystemSpeechProvider()
    /// What the gate decided, and what the room sounded like when it decided it.
    /// Not a log-only rollout — the check is live — but the record is where a
    /// surprising hold gets explained after the fact, which is the whole reason
    /// the thresholds can be provisional.
    let gateLog = GateObservationLog()

    /// Whether `app_launched` was recorded during launch, as opposed to
    /// deferred into a `Task` that the self-test slate's `Track.suppressed`
    /// window then swallowed whole. That happened at `e770131`, on every
    /// deploy, and every other event kept flowing so nothing looked wrong.
    @MainActor static var launchEventRecorded = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before anything can take the keyboard. An accessory app with no main
        // menu has no Command-V, in any field, ever: see `EditMenu`.
        EditMenu.install()

        // One instance owns the hotkey and the microphone. Two builds running
        // at once BOTH receive the global hotkey and both open the mic —
        // verified 12 Aug: a worktree self-test build launched beside the
        // installed app and every gesture doubled (two 0.80s captures at
        // 16:30:31Z, two replies offered). The bash-side guard lives in
        // relaunch.sh, which a directly-launched worktree build never runs,
        // so the app now defends itself: the newcomer logs the collision and
        // exits before touching the status bar, the hotkey, or the microphone.
        // --allow-second-instance remains only for isolated fixtures and the
        // TEST app. Normal Prod and Dev launches contend on the SAME kernel
        // lock in their shared Application Support directory. A file lock,
        // unlike a pid file, is released automatically after a crash.
        if !CommandLine.arguments.contains("--allow-second-instance") {
            do {
                appOwnership = try AppOwnershipLock.acquire(
                    in: QueueStore.supportDirectory,
                    owner: "\(AppIdentity.channel.rawValue) \(AppIdentity.bundleIdentifier)")
                Permissions.log("launch: ownership acquired (\(AppIdentity.channel.rawValue))")
            } catch {
                // The URL may have been delivered to the other installed build.
                // It must reach the process that owns the panel before this one
                // exits, or its card exists for only a few milliseconds.
                if case AppOwnershipLock.AcquireError.alreadyHeld = error {
                    forwardPendingDeepLinksToOwner()
                }
                Permissions.log("launch: REFUSED — app ownership \(error)")
                Permissions.flushLog()
                exit(1)
            }
        }

        // Register immediately after taking the lock. If another bundle is
        // launched while this one is still building, its notification queues
        // here and drains only after the app is ready to present a destination.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(receiveForwardedDeepLinks(_:)),
            name: Self.forwardedDeepLink,
            object: nil,
            suspensionBehavior: .deliverImmediately)

        // Reports predate the Prod/Dev lane split and correctly carry the
        // product schemes, not a build-specific one. Whichever lane owns the
        // app must therefore own those links too. Without this, every click
        // while Dev was selected launched the published Prod bundle, which
        // immediately lost the shared lock and made its card disappear.
        //
        // Both installed lanes declare these schemes. Selection is restored
        // simply by launching the chosen lane: switch-app starts it here and it
        // becomes the handler. TEST deliberately keeps only tbtest and never
        // changes a real report's association.
        if AppIdentity.channel != .test {
            for scheme in ["tranquilitybase", "voicedispatch"] {
                let status = LSSetDefaultHandlerForURLScheme(
                    scheme as CFString, AppIdentity.bundleIdentifier as CFString)
                Permissions.log("deeplink: handler \(scheme)=\(AppIdentity.bundleIdentifier) "
                    + "status=\(status)")
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Position is a durable fact. Without an autosave name, every relaunch —
        // and this app relaunches dozens of times a day — re-adds the item at
        // the default slot, which on a full menu bar is exactly where macOS
        // hides items first. With it, one ⌘-drag toward the clock survives
        // every relaunch, which is the only real lever against space-droppage
        // (observed 06 Aug: item silently absent, toggles ON in Settings).
        statusItem.autosaveName = "vd-annunciator"
        statusItem.button?.title = StateLegend.menuBarPlaceholder
        // Click → the grid (WS-B, ruled). The menu still exists — permissions,
        // voice, quit — behind a right-click, so the item is never assigned a
        // permanent menu (that would swallow the primary click).
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        rebuildMenu()

        // Build and initialize the capture unit before anyone can press
        // anything, and pre-pay the HAL device start with one start/stop
        // cycle — off the main thread, on the recorder's own queue. The
        // first press then finds warm hardware instead of paying a ~730ms
        // cold start that the old design misclassified as a dead graph.
        recorder.warmUp()

        // Fill the menu's device snapshot before anything draws it, so the
        // first rebuild names a real device rather than blanking for a tick.
        // Detached, because filling it is the very ~50 CoreAudio round trips
        // the snapshot exists to keep off the main actor.
        Task.detached(priority: .utility) { AudioInputDevice.primeCache() }

        // An open that died AFTER start() returned optimistically — the
        // async verification found no audio. The recorder has already torn
        // the capture down; unwind whatever face believed it was live, so
        // the world returns to exactly how the press found it (the same
        // contract the old synchronous throw kept).
        recorder.onCaptureFault = { [weak self] message in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.armedAt = nil
                if self.armedVisually { self.hud.revertArming(because: "mic fault") }
                self.armedVisually = false
                self.handsFreeListening = false
                self.isBusy = false
                self.updateTitle()
                if self.hud.state.ownsStage { self.hud.endCapture(because: "mic fault") }
                self.hud.showResult(message)
            }
        }
        // The machine crossed the wedge threshold: per-press retries stop,
        // start() refuses until the background heal (or a relaunch) proves
        // audio flows again. One honest line, not a storm.
        recorder.onWedge = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastStatusLine = "microphone suspended, capture stack wedged, heal scheduled"
                self.rebuildMenu()
            }
        }
        // A file `abandon` kept is a Recents row at once, not at the next
        // boot (14 Sep 2026): the boot sweep was the only reader of kept
        // files, and the app runs for days between boots.
        recorder.onCaptureKept = { [weak self] url, seconds in
            DispatchQueue.main.async {
                guard let self, let store = self.store else { return }
                do {
                    if let id = try store.adoptKeptCapture(at: url, because: "abandoned") {
                        Permissions.log(String(format: "capture: kept %.1fs adopted into Recents as ", seconds)
                                        + id.prefix(8))
                        Track.record("capture_kept", ["reason": "abandoned", "outcome": "kept_untranscribed",
                                                      "audio_ms": .int(Int(seconds * 1000))])
                        self.hud.updateRecentAudio(events: self.recentAudioEvents())
                        self.transcribeRecovered([id], because: "recovered_after_abandon")
                    }
                } catch {
                    Permissions.log("capture: kept file could not be adopted: \(error)")
                    Failures.report(.microphone, reason: "kept capture not adopted: \(error)",
                                    card: "A recording was kept but could not be listed. Audio kept.")
                }
            }
        }
        // The daemon itself, as distinct from this app's capture stack: when
        // coreaudiod stops answering, every app's audio is gone and the panel
        // says so within seconds of the first blocked call, with the one
        // repair on the card. When it answers again, the card says that too.
        // Ruled 09 Sep, after three minutes of silence on a wedged machine.
        AudioSystemHealth.shared.watchMutations()
        AudioSystemHealth.shared.subscribe { [weak self] health in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch health {
                    case .wedged:
                        self.audioWedgeNoticed = true
                        self.lastStatusLine = "macOS audio not answering; every app affected"
                        self.hud.showAudioWedged()
                    case .answering:
                        guard self.audioWedgeNoticed else { return }
                        self.audioWedgeNoticed = false
                        self.lastStatusLine = ""
                        if self.hud.state == .result, self.hud.face.offersAudioRestart {
                            self.hud.showResult(StateLegend.audioRestartedMessage)
                        }
                    }
                    self.rebuildMenu()
                }
            }
        }

        // The recogniser was the one unobservable stage — a fallback transcript
        // quietly missing its first nineteen seconds looked identical to a short
        // reply (PR #1 harvest). app.log therefore contains what you dictated
        // when the Apple floor runs; README discloses this beside model-calls.
        AppleSpeechRecovery.trace = { Permissions.log("apple-speech: \($0)") }
        // The streaming path's first log lines ever: it failed silently for
        // seven hours on 12 Aug (every session killed by the same server
        // error) and app.log did not contain "assembly" once.
        AssemblyAIStreaming.trace = { Permissions.log("assemblyai: \($0)") }
        AssemblyAIFileRecovery.trace = { Permissions.log("assemblyai-file: \($0)") }
        StreamedUtterance.trace = { Permissions.log("stream: \($0)") }
        CodexThreadNames.trace = { Permissions.log($0) }

        // Self-update. Started here, after the traces, so anything it logs lands
        // in the same app.log as everything else from this launch.
        updates.start()

        do {
            let store = try QueueStore()
            self.store = store
            // Live transcription: one stream per utterance, keyterms from the
            // shared lexicon. Any stream failure returns nil at finish() and the
            // saved file recovers exactly as before — speed only, never risk.
            // Present before pairing. The session changes accounts; the
            // coordinator and its immutable provider chain do not need replacing.
            let managed = ManagedCredits.session(log: { Permissions.log($0) })
            self.managedCredits = managed
            // Hearing and speaking on the account, when this Mac is on
            // credits. Both closures answer nil when it is not, and the
            // providers then use a key of the person's own exactly as before.
            let managedAudio = ManagedCredits.audio(managed, log: { Permissions.log($0) })
            self.managedAudio = managedAudio
            recorder.streamFactory = { [weak self] in
                guard let store = self?.store else { return nil }
                let terms = (try? Lexicon.harvest(store: store).terms) ?? []
                var streaming = AssemblyAIStreaming()
                streaming.tokenSource = managedAudio.streamingToken(keyterms: { terms })
                return StreamedUtterance(provider: streaming, lexicon: terms)
            }
            // The registry is built ONCE and shared: the coordinator answers
            // through it and the poller watches through it, so a reply can
            // never reach a provider the grid is not showing.
            let registry = AgentProviders.registry()
            self.providerRegistry = registry
            let poller = registry.configured().isEmpty ? nil : AgentPoller(registry: registry)
            creditIdentityObserver = ManagedCredits.observeIdentityChanges(managed)
            // A login launch can beat Wi-Fi by seconds; the check waits for a
            // network instead of failing, and runs again whenever it returns.
            let connectivity = Connectivity.start()
            connectivity.onReconnect { Task { await managed.refresh() } }
            Task {
                await connectivity.waitUntilReachable()
                await managed.refresh()
            }
            let premiumVoice = ElevenLabsSpeechProvider()
            premiumVoice.render = managedAudio.clip()
            // The fourth and last one: a saved recording recovered on the
            // account rather than on a key of the person's own. Static,
            // because the recovery chain builds its own rungs wherever a
            // recovery starts rather than being handed them.
            AssemblyAIFileRecovery.managed = managedAudio.recovering()
            self.coordinator = Coordinator(
                store: store,
                summarizer: SummarizerChain(providers: [managed] + SummarizerChain.ownKeyProviders + [DeterministicSummarizer()]),
                localSummaryOriginId: ManagedCredits.originId(),
                speech: SpeechChain(preferred: premiumVoice, isMuted: { VoiceMute.isOn }),
                remoteTransport: poller.map { p in
                    RemoteDispatchTransport(
                        registry: registry,
                        agent: { [weak p] in p?.snapshot.agent($0) },
                        pending: { [weak p] in p?.snapshot.requests[$0] })
                },
                // AN ID IS REMOTE IF THE POLLER HAS SEEN IT, which is the only
                // honest test: it is the same snapshot the grid drew the row
                // from, so the reply goes where the row said it would. Asking
                // the registry instead would be asking what COULD be remote
                // rather than what is.
                isRemote: { [weak poller] id in poller?.snapshot.agent(id) != nil },
                attachments: .persistent(),
                // A reply to an agent with no process starts the process
                // first (ruled 11 Nov 2026), through the one start function
                // every door uses (ruled 14 Nov; `AgentStart`).
                //
                // Always, since 30 Nov 2026. It sat behind a defaults key,
                // off, while a row with no process was grey. Ruling 7 made
                // that row keep its lamp, and a green row that cannot take a
                // reply is the 14 Sep defect: 201 of 223 green rows had no
                // process and no reply could land. The lamp is only true
                // while this runs, so it has no switch.
                startGone: { [weak self] id in
                    self?.startForReply(id) ?? .notGone("the app is closing")
                },
                // Which turns wait is the lamp's question, not the process's
                // (ruling 7). Read on every call: two small files the grid
                // already reads on every repaint.
                lamps: { LampSwitch.lit() })
            // The mirror: every page and turn into the hub, while the panel
            // runs. Nil until this Mac is connected; nothing else changes.
            HubWindow.shared.log = { Permissions.log($0) }
            // One sign-in: the app follows the hub window's. Out there is out
            // here (the mirror stops and the token is dropped, so Setup reads
            // Sign in); in there, on a Mac not yet connected, connects it.
            HubWindow.shared.onSignedOut = {
                HubMirror.shared?.stop()
                HubMirror.shared = nil
                try? Secrets.write(.hubToken, value: "")
                HubAccount.remember(nil)
                Permissions.log("hub: signed out in the Hub window; this Mac is signed out too")
            }
            // One account, never two (30 Sep, Robert: "there shouldn't be a
            // potential mismatch... they are the same thing"). A connected Mac
            // signs its window in by itself; a window signed in as someone
            // else takes the Mac with it; out there is out here, above.
            HubWindow.shared.silentSignIn = { next in
                await HubAccount.ticket(next: next)?.url
            }
            HubWindow.shared.onSignedIn = { id in
                let connected = !(Secrets.read(.hubToken) ?? "").isEmpty
                guard connected else {
                    Permissions.log("hub: signed in in the Hub window; connecting this Mac")
                    HubAccount.remember(id)
                    HubConnect.shared.begin()
                    return
                }
                Task { @MainActor in
                    // Which account the Mac is on: remembered, or asked once of
                    // the hub (a Mac connected before this knew nothing).
                    var account = HubAccount.remembered
                    if account == nil { account = await HubAccount.ticket(next: "/")?.user }
                    guard let account, account != id else { return }
                    Permissions.log("hub: the Hub window signed in as another account; this Mac follows it")
                    HubMirror.shared?.stop()
                    HubMirror.shared = nil
                    try? Secrets.write(.hubToken, value: "")
                    HubAccount.remember(id)
                    HubConnect.shared.begin()
                }
            }
            if let mirror = HubMirror.fromMachine(store: store) {
                HubMirror.shared = mirror
                // The first page this Mac ever mirrors comes forward on its
                // own, through the same one-tab door every other reveal uses.
                // Once, ever: see FirstReport.
                HubMirror.revealFirstReport = { url in
                    DispatchQueue.main.async {
                        Permissions.log("hub: revealing the first report")
                        if !HubWindow.shared.offer(url), BrowserFocus.reveal(url, app: HubApp.baseURL) == .notFound {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                mirror.start()
                Permissions.log("hub: mirroring to \(HubApp.baseURL?.host ?? "?") as \(mirror.device)")
            }
            // Remote agents, on the same launch path as the mirror and for the
            // same reason: it is a long-lived poller that must not be started
            // twice and must stop cleanly.
            //
            // EVERY EVENT BECOMES A SPOOL LINE, which is the trick that makes
            // this cheap: the line flows through the drainer the hooks already
            // feed and arrives as a brief, a summary, speech, a hub page and
            // the returned earcon with nothing new written downstream.
            if let poller {
                poller.trace = { Permissions.log("agents: \($0)") }
                poller.onEvents = { [weak self] events in
                    guard let self else { return }
                    let snapshot = self.agents?.snapshot
                    let lines = events.flatMap { event -> [RemoteSpool.SpoolLine] in
                        RemoteSpool.lines(for: event, agent: snapshot?.agent(event.session))
                    }
                    // A question that is no longer open is done here too, or
                    // the row would stay unread for a decision already made:
                    // answered elsewhere (the attached terminal, with Enter),
                    // or gone with the process it lived in (an agent adopted
                    // with no request while this app's last word on it is
                    // still the question). Dismissed, not replaced: the row
                    // then reads the agent's last real words. A templated
                    // "the permission expired, say what to do next" turn stood
                    // here from 16 Sep to 17 Sep; Robert, 11:10 AM: "it is
                    // either an amber lamp that needs you, or an update from
                    // the last turn from the agent, not a templated message".
                    for event in events {
                        switch event.kind {
                        case .answered, .appeared: break
                        default: continue
                        }
                        guard let store = self.store,
                              let latest = try? store.latestStop(for: event.session) else { continue }
                        if RemoteSpool.closesQuestion(event, pending: snapshot?.requests[event.session],
                                                      latest: latest) {
                            try? store.advanceCursor(sessionId: event.session,
                                                     heardThrough: latest.latestId,
                                                     dismissedThrough: latest.latestId)
                        }
                    }
                    guard !lines.isEmpty else { return }
                    RemoteSpool.append(lines, to: QueueStore.supportDirectory
                        .appendingPathComponent("spool.jsonl"))
                    // Now, not on the next tick: the turn is a row to read
                    // the moment it lands.
                    self.intakeBeat?()
                    // The drainer runs on the same beat the hooks' lines are
                    // picked up on, so nothing new schedules it.
                }
                poller.start()
                self.agents = poller
                Permissions.log("agents: polling \(registry.configured().map(\.id).joined(separator: ", "))")
            }

            // Sole owner: the ownership lock above is held, so a live file
            // modified seconds ago belongs to the process this one replaced.
            let report = try store.reconcileOnBoot(soleOwner: true)
            // Data repair for the templated "permission expired" turns
            // written 16 to 17 Sep (matcher agent_question_expired): they
            // are dismissed, so the row reads the agent's last real words,
            // as a fresh adoption now does. Idempotent; a no-op once none
            // are left unheard.
            for stale in (try? store.waitingSessions()) ?? []
            where stale.notificationMatcher == "agent_question_expired" {
                try? store.advanceCursor(sessionId: stale.sessionId, heardThrough: stale.latestId,
                                         dismissedThrough: stale.latestId)
                Permissions.log("queue: dismissed a templated expired-question turn for \(stale.sessionId.prefix(8))")
            }
            if !report.adoptedAudio.isEmpty {
                // Speech a previous process left unclaimed — a death, or an
                // abandon that kept it — is in Recents now, not on the reap.
                Permissions.log("boot: \(report.adoptedAudio.count) kept capture(s) adopted into Recents")
                Track.record("audio_adopted_at_boot", ["count": .int(report.adoptedAudio.count)])
                transcribeRecovered(report.adoptedAudio, because: "recovered_at_boot")
            }
            lastStatusLine = report.needsDeliveryCheck.isEmpty
                ? "ready"
                : "\(report.needsDeliveryCheck.count) reply/replies need checking"
        } catch {
            lastStatusLine = "queue unavailable: \(error)"
        }

        // NO automatic transcription retry — ruled 13 Aug, one sweep firing
        // after it shipped. The 5-minute retry sweep lasted exactly one
        // deploy: its first run recovered 1 of 4 failed rows and would have
        // re-uploaded the other three — recordings that genuinely transcribe
        // to nothing — every five minutes forever, because noSpeechDetected
        // leaves a row transcriptionFailed. Failed rows are surfaced for a
        // HUMAN to retry (the menu item, and the recent-audio pane that
        // ruling asked for); the machine does not spend on them unasked.

        // Pull spooled hook events in on a timer. The hook only appends to a file,
        // so nothing is lost while the app is closed — this just moves them across.
        // The deploy scripts wait on `CaptureMarker` before stopping the app.
        // It used to mean "mic open" and vanished at key-up, and on 14 Sep
        // 2026 at 21:53 a relaunch killed the app in the seconds between
        // key-up and delivery. The marker now covers the whole promise, and
        // it is derived, not event-driven: a terminal point nobody wired
        // cannot leave it standing, and one nobody wired cannot drop it early.
        inFlightTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let inFlight = self.utteranceInFlight
                if inFlight != self.utteranceWasInFlight {
                    Permissions.log("in-flight: \(inFlight ? "held" : "released") (\(self.utteranceInFlightReason))")
                    self.utteranceWasInFlight = inFlight
                }
                CaptureMarker.settle(inFlight: inFlight)
                // And the other promise: a hands-free session is a live
                // conversation, and stopping the app ends it. Same timer,
                // because a marker that depends on somebody remembering to
                // clear it is a marker that eventually holds off every
                // install forever.
                HandsFreeMarker.settle(live: self.managerIsOn)
            }
        }
        inFlightTimer?.tolerance = 0.1    // 10%, Apple's floor for a repeating timer
        // One intake beat: drain the spool, prepare the next brief, repaint
        // the grid, sound the arrival. On the five-second timer, and ALSO the
        // moment a remote turn lands in the spool (`intakeBeat`): a remote
        // agent's answer is appended by the poller and used to wait for the
        // next tick, so for up to five seconds the row was green with nothing
        // to read and a tap went to the door instead of the card (Robert,
        // 15 Sep 8:37 PM, six seconds after OpenCode answered: "green lamp
        // went to agent with no summary, no card").
        let beat: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, let coordinator = self.coordinator else { return }
                // One beat at a time (issue 833). A beat that is waiting is
                // still waiting when the next tick comes, and before 10 Dec
                // each tick queued another whole beat behind it. This tick
                // leaves a mark and goes: the running beat runs once more when
                // it ends, so a turn that landed meanwhile is not kept for the
                // next timer tick.
                guard self.beatGate.begin() else {
                    if let stall = self.beatGate.stalled(longerThan: 120) {
                        Permissions.log("beat: \(stall.seconds) s in \(stall.stage); ticks are waiting behind it")
                        Failures.report(.beatStalled,
                            reason: "the intake beat has been in \(stall.stage) for \(stall.seconds) s")
                    }
                    return
                }
                defer { if self.beatGate.end() { self.intakeBeat?() } }
                // A dead tap is a mic that cannot be closed and gestures that
                // vanish without a log line. Five seconds is the longest that
                // state gets to exist.
                self.hotkey?.reviveTapIfDead()
                // The annunciator must not vanish silently: macOS drops status
                // items for space with no callback. Detect and say so, once per
                // change — the user can ⌘-drag the item toward the clock (the
                // autosaved position survives relaunches).
                self.checkMenuBarPresence()
                var turnArrived = false
                if let result = try? coordinator.intake(), result.inserted > 0 {
                    // Rows were inserted: a turn came back. This is the honest
                    // trigger. Keying off the count changing missed every arrival
                    // that replaced something — a newer turn superseding an older
                    // one leaves the count identical, and that is the commonest
                    // case of all, because it is what a session doing several turns
                    // in a row looks like.
                    turnArrived = true
                    Track.record("turn_arrived", ["inserted": .int(result.inserted),
                                                  "face": .token(self.hud.state.name)])
                    self.rebuildMenu()
                }
                // Who a dropped file would go to, read synchronously by
                // render(). Refreshed BEFORE anything below is awaited: on 23
                // Sep this sat at the bottom of the tick, behind a voice
                // prefetch that took 4.6 s, and a typed Send read the value
                // from the tick before. It is now also refreshed at every
                // hand action and every move of attention; this is the
                // backstop for a cache render() alone reads.
                self.refreshDropTarget()
                // Warm the liveness cache off-main first. The probe is a ~0.3s
                // subprocess; called synchronously from the main actor it froze the
                // UI on every tick and every press — which also risks the CGEvent
                // tap timing out, and a timed-out tap is dropped keystrokes.
                self.beatGate.enter("the agents probe")
                await Task.detached { _ = ClaudeAgentsCLI().sessions() }.value
                // And the disk scan, for the same reason one layer over: the
                // grid must never walk the archive on the main thread, and a
                // panel that opens without its closed rows and grows them a
                // moment later is the blink this warm-up exists to prevent.
                //
                // NOT awaited. The liveness probe above is awaited because the
                // very next thing wants an answer from it; this one exists to
                // fill a cache that nothing is blocked on, and awaiting a ~1.4s
                // archive walk here delays everything after it in launch —
                // including the first grid paint, which then lands inside the
                // pendingSend drill's five-second window and gets legitimately
                // refused. The deploy check reads that refusal as a panel stuck
                // holding the stage.
                Task.detached(priority: .utility) { SessionDiscovery.warm() }
                // The search index rides the same beat, once a minute: Past
                // Agents never prepares anything when it opens.
                if Date().timeIntervalSince(self.pastAgentIndexKicked) > 60 {
                    self.refreshPastAgentIndex()
                }

                // Write the summary before it is asked for. Doing it on demand meant
                // every use opened with a model call you had to sit through.
                // The prefetch takes the overlay too: without it the app pays
                // for a summary and a voice render on the session you are
                // mid-reply to, for an announcement that must not play.
                //
                // Waited for, so a press finds the text and the voice ready,
                // but not for ever (issue 833). Past the limit the beat goes
                // on and paints. The work keeps its place until it ends, and
                // while it does, later beats start no second copy and wait for
                // nothing: one stalled preparation costs one wait.
                self.beatGate.enter("preparing the next announcement")
                let overlay = self.delivering
                let heldByDrill = self.prepareForDrill
                let prepared = await self.preparation.run(atMost: self.prepareLimit) {
                    if let heldByDrill { await heldByDrill(); return }
                    try? await coordinator.prepareNext(excluding: overlay)
                }
                if case let .stillRunning(seconds, news) = prepared, news {
                    Permissions.log("beat: the next announcement was not ready after "
                        + "\(seconds) s; painting without it")
                    Failures.report(.beatStalled,
                        reason: "the next announcement was not prepared after \(seconds) s")
                }
                self.beatGate.enter("the grid pass")
                // Then the text for every other waiting row, so a click on
                // any of them opens at once. NOT awaited: the repaint below
                // must not wait behind six model calls.
                let inFlight = self.delivering
                Task { try? await coordinator.prepareWaitingText(excluding: inFlight) }

                // Reflect arrivals without being asked. The panel only ever redrew
                // on a keypress, so a session finishing while you were looking
                // straight at it changed nothing and the count went stale. Only
                // while idle: speech, a recording, a countdown or a failure notice
                // are conversations in progress and must not be redrawn under.
                // Housekeeping only — isInFlight gates on the ceiling itself, so
                // an expired entry is already invisible to the lamp. This just
                // stops the map growing across a long-lived app.
                self.delivering.prune()
                let rows = self.sessionRowsNow()
                // The lamp spine: one event per agent per change, from the
                // same rows the grid draws, so the record and the screen
                // cannot disagree.
                for event in self.lampWatch.observe(rows.map {
                    (id: $0.id, harness: $0.harness ?? "unknown", lamp: $0.lamp.trackName,
                     read: $0.read.trackName, reason: $0.aux)
                }) {
                    Track.record(event.name, event.properties)
                }
                // The fault spine, beside the lamp spine: every amber, under
                // its witness's kind, with the row's own words, once per new
                // reason per agent. A launch that intakes standing faults
                // stays quiet, like the lamp spine's first tick.
                for row in self.faultWatch.observe(rows) {
                    guard let fault = row.fault else { continue }
                    Failures.report(fault.kind, reason: fault.reason,
                                    harness: row.harness, session: row.id)
                }
                // The exit-reason spine, beside the lamp spine and fed from the
                // same tick: an agent that left the grid on its own gets its
                // dead pane read for why, then reaped.
                self.observeExits()
                let waiting = rows.filter { $0.lamp == .ready }.count
                // The menu-bar annunciator refreshes every tick, so its count can
                // never go stale even while the panel stays hidden.
                self.updateTitle()
                // Only on a content change. Redrawing every tick repositions the
                // panel and resets its layout for no reason, which reads as
                // flicker on a window that is meant to sit still. The guard is
                // the row DATA (callsign/topic/lamp), not counts: a topic
                // changing is a change worth painting.
                // Identity, not count: a turn replacing an older turn on the same
                // session leaves both the count and the membership unchanged, and
                // that is exactly the case that should not make a noise.
                let waitingIds = EarconGate.arrivalKeys(rows)
                let primed = self.lastWaitingIds
                self.lastWaitingIds = waitingIds
                let newlyWaiting = EarconGate.hasNewArrival(waiting: waitingIds, previous: primed)
                let arrived = turnArrived && waiting > 0
                // Row DATA, not counts: a newer turn replacing an older one
                // leaves the count identical, and a summary arriving changes a
                // topic with no count change at all. Asked of the HUD, which
                // records every paint whoever made it — the tick's own copy of
                // "what I last drew" missed every other painter (14 Sep).
                // The search field is open over the grid: the rows under it
                // stay true, and nothing takes the stage from a search.
                if case .searching = self.hud.state, self.hud.gridNeedsRepaint(rows) {
                    self.hud.refreshGridWhileSearching(rows)
                }
                if self.hud.canSurfaceAmbiently,
                   arrived || self.hud.gridNeedsRepaint(rows) {
                    if arrived {
                        self.surfaceArrival(rows: rows, waiting: waiting,
                                            newlyWaiting: newlyWaiting)
                    }
                    // Currency is not attention. Whatever the attention gates
                    // decided (held, frontmost-skip), lamps that are on screen
                    // must be true — a stale green is the instrument lying. And
                    // the guard records PAINTS, not computations: `showIdle`
                    // records what it drew, so a skipped or refused paint
                    // retries next tick instead of certifying itself (the
                    // 23:39 lock-in: frontmost-skip threw the rows away AFTER
                    // the guard had already recorded them). Never raises the
                    // panel: visible-and-idle only; a decrease stays quiet.
                    if self.hud.isOnScreen, self.hud.canSurfaceAmbiently {
                        self.hud.showIdle(rows: rows)
                        // The glow lives HERE, with the repaint, not with the
                        // hail — measured 11 Aug, watching a real arrival while
                        // collapsed produce nothing at all.
                        //
                        // It was inside `surfaceArrival`, behind two returns
                        // meant for the away-channel: the interrupt gate, and
                        // the frontmost-tab skip. Both are about whether to
                        // INTERRUPT you. A panel you have chosen to keep on
                        // screen updating its own contents is not an
                        // interruption — it is the same class of thing as the
                        // lamp turning green two lines up, which those gates
                        // have never suppressed and should not.
                        if arrived, let lit = rows.first(where: { $0.lamp == .ready })?.lamp {
                            self.hud.flashArrival(lit)
                        }
                    }
                }
            }
        }
        intakeBeat = beat
        intakeTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in beat() }
        intakeTimer?.tolerance = 0.5      // 10%, Apple's floor for a repeating timer

        // Lifted ABOVE the hotkey on purpose (ruled 18 Aug). A screenshot
        // tool has no business installing a global event tap: `--pose-shot`
        // renders one face, writes a PNG and exits, and it used to do all that
        // AFTER `HotkeyMonitor` was live — so taking a picture of the panel
        // while the real app was running put two taps on one chord for the
        // second it took, which is the collision relaunch.sh exists to prevent.
        // Nothing below this line is needed to draw a face.
        // Dev tooling: `--pose <name>` renders exactly one panel state with
        // representative data and holds it until the process is killed. The
        // whole launch tail is skipped — intake, permission polling, the
        // microphone request, the idle repaint — so nothing ever advances or
        // repaints over the posed face. See StatusHUD.pose for the states.
        if let flag = CommandLine.arguments.firstIndex(of: "--pose"),
           flag + 1 < CommandLine.arguments.count {
            let name = CommandLine.arguments[flag + 1]
            intakeTimer?.invalidate(); intakeTimer = nil
            if hud.pose(name) {
                Permissions.log("pose: holding \(name) until killed")
            } else {
                Permissions.log("pose: unknown name '\(name)'")
            }
            return
        }

        // One-shot: the project-folders drill on a real panel, printed, exit.
        // Safe beside the running app (`--allow-second-instance`): no hotkey
        // tap is installed yet, the store is a scratch one, no model is asked.
        if CommandLine.arguments.contains("--selftest-folders") {
            intakeTimer?.invalidate(); intakeTimer = nil
            hud.projectFoldersDrill()
            NSApp.terminate(nil)
            return
        }

        // One-shot: the agent-names drill on a real panel, printed, exit.
        // Safe beside the running app for the same reasons: a scratch store,
        // no hotkey tap, no model.
        if CommandLine.arguments.contains("--selftest-agent-names") {
            intakeTimer?.invalidate(); intakeTimer = nil
            continuedNamesDrill()
            hud.agentNamesDrill()
            NSApp.terminate(nil)
            return
        }

        // One-shot: a real reply to an agent with no process, end to end.
        // It starts a process and spends a model turn, so it is run by hand
        // on an agent made for the purpose. See `replyStartDrill`.
        if let flag = CommandLine.arguments.firstIndex(of: "--selftest-reply-start"),
           flag + 1 < CommandLine.arguments.count {
            let id = CommandLine.arguments[flag + 1]
            intakeTimer?.invalidate(); intakeTimer = nil
            Task { @MainActor in
                await self.replyStartDrill(sessionId: id)
                NSApp.terminate(nil)
            }
            return
        }

        // One-shot: what the tap says for each answer of the one start
        // function, on a real panel, printed, exit. Safe beside the running
        // app: it starts no process, opens no terminal, writes no clipboard.
        if CommandLine.arguments.contains("--selftest-start-answers") {
            intakeTimer?.invalidate(); intakeTimer = nil
            Task { @MainActor in
                await self.startAnswersDrill()
                NSApp.terminate(nil)
            }
            return
        }

        // One-shot: pose a face, photograph it FROM the view hierarchy, exit.
        // No Screen Recording grant, no awake display — the pose renders its
        // own pixels, so this works from a lidded laptop or a headless agent.
        if let flag = CommandLine.arguments.firstIndex(of: "--pose-shot"),
           flag + 2 < CommandLine.arguments.count {
            let name = CommandLine.arguments[flag + 1]
            let path = CommandLine.arguments[flag + 2]
            intakeTimer?.invalidate(); intakeTimer = nil
            let posed = hud.pose(name)
            if posed {
                // A pose that resizes the panel from whatever it already
                // showed animates over 0.12s (resizeToFit, when the panel is
                // already visible) — found posing "agents-settings" 25 Aug:
                // poseSnapshot() reads pixels synchronously, right after
                // pose(name) returns, so without this it photographs the
                // frame mid-animation and the new content is clipped off the
                // bottom, silently. `Thread.sleep` was the first fix tried and
                // does NOT work — it blocks the very run loop
                // NSAnimationContext needs to advance the animation at all,
                // so the frame is exactly as stale after a slept 0.25s as
                // before it. Spinning the run loop instead actually lets the
                // animation run and land.
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            }
            if posed, let png = hud.poseSnapshot() {
                do {
                    try png.write(to: URL(fileURLWithPath: path))
                    Permissions.log("pose-shot: \(name) → \(path) (\(png.count) bytes)")
                } catch {
                    Permissions.log("pose-shot: write failed: \(error)")
                }
            } else {
                Permissions.log("pose-shot: nothing rendered for '\(name)'")
            }
            // The panel sits on Liquid Glass since 1 Oct 2026, and a view's own
            // snapshot cannot draw a system material: the window server
            // composites it. TB_POSE_HOLD keeps the posed panel on screen that
            // many seconds so `screencapture` can photograph the real glass.
            // TB_POSE_DEEP photographs the in-use depth (Klein Void) without
            // a pointer on the panel.
            if ProcessInfo.processInfo.environment["TB_POSE_DEEP"] != nil {
                hud.pointerOnPanel = true
                hud.paintDepth()
            }
            if let hold = ProcessInfo.processInfo.environment["TB_POSE_HOLD"].flatMap(Double.init) {
                RunLoop.current.run(until: Date().addingTimeInterval(hold))
            }
            NSApp.terminate(nil)
            return
        }


        hotkey = HotkeyMonitor { [weak self] transition in
            if case .pauseToggled = transition {
                // Pause is an AUDIO behavior (simplification pass, ruled): the
                // visual stays the frozen speaking card — the highlight stopped
                // mid-word IS the pause indication. No pill switch, no hint.
                Task { @MainActor in
                    guard let self, let speech = self.coordinator?.speech,
                          speech.isSpeaking || speech.isPaused else { return }
                    Analytics.gesture("shift", phase: "tapped",
                                      decision: speech.isPaused ? "resumed" : "paused", face: self.hud.state)
                    speech.togglePause()
                }
                return
            }
            // The tap callback runs on the main run loop, but hop explicitly so the
            // compiler agrees and so this stays correct if the tap ever moves.
            Task { @MainActor in
                // A real key beats a drill: if the launch self-test still holds
                // the panel, it is stood down HERE, before the gesture table
                // reads the state, so the press acts on a real panel instead of
                // being refused by a fixture. This seam and not `handle(_:)`,
                // because the arm drills call `handle` directly and would each
                // stand down the slate they are part of.
                self?.hud.yieldTheSlateToAGesture()
                self?.handle(transition)
            }
        }

        // The panel can drive a recording itself, so answering never depends on
        // knowing a hotkey that is invisible in the UI.
        // The gear lands on the first tab. Settings is a tabbed pane now, and
        // opening on the tab that is not first is the kind of small lie that
        // makes a tab bar feel decorative.
        hud.onOpenSettings = { [weak self] in self?.hud.showAgentSettings() }
        hud.onMuteVoice = { [weak self] in self?.coordinator?.speech.stop() }
        // The wedged card's door. The password sheet blocks the thread that
        // asks, so the ask is detached and only the outcome comes back here.
        hud.onRestartAudio = { [weak self] in
            Permissions.log("audio-health: restart requested from the card")
            Task.detached(priority: .userInitiated) {
                let outcome = AudioSystemRecovery.restartDaemon()
                await MainActor.run {
                    guard let self else { return }
                    switch outcome {
                    case .restarted:
                        Permissions.log("audio-health: coreaudiod restarted from the card")
                        // The health monitor confirms and the card follows.
                        AudioSystemHealth.shared.probe(because: "restart from the card")
                    case .declined:
                        Permissions.log("audio-health: restart declined at the password sheet")
                        self.hud.showResult(StateLegend.audioRestartDeclinedMessage)
                    case .failed(let why):
                        Permissions.log("audio-health: restart failed: \(why)")
                        Failures.report(.microphone, reason: "audio restart failed: \(why)")
                        self.hud.showResult(StateLegend.audioRestartFailedMessage(why))
                    }
                }
            }
        }
        // The separate waiting-list face is gone: the idle grid IS the list.
        hud.onPickWaiting = { [weak self] id in self?.announceNext(only: id) }
        wireSavedAccountActions()
        hud.onManagerToggle = { [weak self] in self?.toggleManagerMode() }
        hud.managerAvailable = ManagerConfig.webrtc() != nil || ManagerConfig.availability() != .unset
        hud.onContinueTurn = { [weak self] id, name in self?.continueStoppedTurn(id, name: name) }
        // Ruled 13 Aug on the Past Agents face, moved to the grid 16 Aug: the
        // right-click ends the session. SIGTERM first — a Claude session dies
        // clean and stays resumable — escalating only if it has to, and never
        // touching the terminal tab, which stays open at its shell prompt
        // because the shell is in a different process group and we address the
        // agent's own (see SessionTermination).
        //
        // The old shape sent one signal and logged that it had sent it, which is
        // a receipt for a signal rather than for a death. Everything below the
        // ladder is about the row: the six-second liveness cache is dropped and
        // the grid rebuilt, so the lamp goes out while the user's hand is still
        // on the mouse instead of up to six seconds later, which reads as a
        // click that did nothing.
        //
        // Probe, signal and poll off-main (rule 9); only the repaint hops back.
        hud.onTerminateSession = { [weak self] id, name in
            // A REMOTE ROW ENDS THROUGH ITS PROVIDER. There is no pid to
            // signal; the poller drops it, the store's turns are dismissed so
            // no local band draws a husk, and the grid repaints without it.
            if let poller = self?.agents, poller.snapshot.agent(id) != nil {
                Task { @MainActor in
                    await poller.end(id)
                    if let store = self?.store,
                       let latest = try? store.latestStop(for: id)?.latestId {
                        try? store.advanceCursor(sessionId: id, heardThrough: latest,
                                                 dismissedThrough: latest)
                    }
                    Permissions.log("terminate: \(name) (\(id.prefix(8))) ended through its provider")
                    Track.record("agent_ended", ["agent_id": Track.hash(id), "outcome": "remote"])
                    self?.refreshGridAfterTerminate()
                }
                return
            }
            // END SESSION ALSO TURNS THE LAMP OFF (30 Nov 2026). A row does not
            // show whether a process exists (ruling 6), so ending the process
            // alone would change nothing the user can see, and a control that
            // changes nothing reads as broken. The lamp goes off first, so
            // the row has moved before the process has finished ending, and
            // it goes off for an agent that had no process to end as well.
            if let coordinator = self?.coordinator,
               let target = try? coordinator.waiting().first(where: { $0.sessionId == id }) {
                try? coordinator.dismiss(sessionId: id, through: target.latestId)
            }
            LampSwitch.turnOff(id)
            Task.detached {
                // `agents` alone made this a permanent no-op for a live Codex
                // session (26 Aug) — logged "already gone" and refused to
                // terminate a process that was, in fact, still running.
                guard let live = ((ClaudeAgentsCLI().sessions() ?? [])
                    + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                    .first(where: { $0.sessionId == id }) else {
                    Permissions.log("terminate: \(name) (\(id.prefix(8))) not in agents — already gone")
                    Track.record("agent_ended", ["agent_id": Track.hash(id), "outcome": "already_gone"])
                    await MainActor.run { self?.refreshGridAfterTerminate() }
                    return
                }
                // Ending on purpose: disarm remain-on-exit first so the pane
                // closes with the process and the tmux session vanishes,
                // exactly as it did before that option was left armed for the
                // pane's life. A deliberately ended agent thus leaves no
                // corpse, so ExitWatch never reads it as a death nobody asked
                // for. Set BEFORE the signal, so there is no window in which
                // the process dies while the option is still armed.
                if let paneName = TmuxOwnership.pane(
                    forSessionId: id, pid: live.pid)?.sessionName {
                    SessionLauncher.disarmRemainOnExit(session: paneName)
                }
                // The tty the session was seen on, handed to the ladder as the
                // second half of its identity guard.
                let outcome = SessionTermination.end(
                    pid: live.pid, named: name,
                    expectedTty: ProcessProbe.tty(of: live.pid),
                    // The harness comes off the session, not off a default.
                    // With a default it took Claude's, and the guard refused
                    // every Codex row: "pid 46356 is `codex`, not a claude
                    // session", logged and invisible, three times in thirty
                    // seconds while Robert clicked End (31 Aug).
                    expectedCommand: KnownHarnesses.adapter(for: live.harness)
                        .processCommandFragment)
                let ended: String
                // The reason a termination refused or wedged used to reach
                // app.log only, so a stuck End was an opaque token remotely.
                // It is the app's own words (a guard refusal, a kernel-wedged
                // process), never the user's, so it is safe to carry.
                var endDetail: String?
                switch outcome {
                case .refused(let why):
                    Permissions.log("terminate: \(name) NOT ended: \(why)")
                    ended = "refused"; endDetail = why
                case .survived:
                    Permissions.log("terminate: \(name) (pid \(live.pid)) survived "
                        + "SIGTERM and SIGKILL, it is wedged, and nothing else can be sent")
                    ended = "survived"
                    endDetail = "survived SIGTERM and SIGKILL; wedged in the kernel"
                case .alreadyGone:
                    ended = "already_gone"   // SessionTermination.trace has already said it
                case .died:
                    ended = "died"
                }
                var endedProps: [String: TrackValue] = [
                    "agent_id": Track.hash(id), "outcome": .token(ended),
                    "harness": .token(live.harness), "via": "row_menu"]
                if let endDetail { endedProps["detail"] = .prose(endDetail) }
                Track.record("agent_ended", endedProps)
                await MainActor.run { self?.refreshGridAfterTerminate() }
            }
        }
        hud.onOpenSearch = { [weak self] in self?.openSearch() }
        // The same door the card's GO TO AGENT opens. It starts the agent's
        // process first when it has none.
        hud.onGoToSession = { [weak self] id in self?.goToSession(id) }
        hud.onOpenShell = { [weak self] command, directory in self?.openShell(command, in: directory) }
        hud.onAttachPane = { [weak self] name in self?.attachPane(name) }
        hud.onNewSessionForArtifact = { [weak self] ref in
            self?.newSession(forArtifact: ref)
        }
        // The card's second door, and the other direction of the same
        // correlation the footer opens: the page links back to its agent, and
        // the agent's card opens what the turn calls for — the report this
        // turn just wrote when there is one, the hub otherwise. The label
        // follows the destination (ruled 15 Aug, refining the hub-door ruling
        // of the same day); the hub stays one click away either way, via the
        // report's own "Open hub" footer button.
        // The card asks, the app answers from what the grid already knows.
        hud.harnessForSession = { [weak self] id in self?.harnessById[id] }
        hud.agentDoorForSession = { [weak self] id in
            self?.agents?.snapshot.agent(id)?.door
        }
        hud.doorForSession = { [weak self] session in
            if let report = self?.freshReport(session: session) {
                return .report(report, HubApp.destination(forReportPath: report))
            }
            return HomeBase.existingPage(sessionId: session) != nil ? .hub : nil
        }
        // The chords' doors reach the SAME handler the keys do, so a click is
        // a chord in every respect the state machine can see: the mic-open
        // guard, home-first from a card, the pending-send commit, the
        // hands-free latch, all of it, once.
        hud.onNextDoor = { [weak self] in self?.handle(.next) }
        hud.onSpeakDoor = { [weak self] in self?.handle(.optionTapped) }
        hud.onHearMoreDoor = { [weak self] in self?.handle(.controlDoubleTapped) }
        hud.onOpenHub = { [weak self] session in
            _ = self?.openHub(session: session)
        }
        hud.onOpenReport = { destination in
            // The report is read in the hub app when one is configured
            // (hq.json app.base_url): the app already holds the page, so the
            // door lands on it there, at an address that works from any
            // device. Ruled 10 Sep. A page the hub cannot hold (outside the
            // agents tree) is read at the address it declares for itself,
            // and only a page that declares none is opened as a file. Ruled
            // 25 Sep, after the door opened the website's source as file://.
            // `PageDestination` is the one resolver; the door resolved it
            // when it was built, so the label and the click cannot disagree.
            let url = destination.url
            if !HubWindow.shared.show(url), BrowserFocus.reveal(url, app: HubApp.baseURL) == .notFound {
                NSWorkspace.shared.open(url)
            }
        }
        // The signature. Same door mechanics as the pages above it — raise the
        // tab that already has it rather than making tab twenty-nine — except
        // that it does NOT reload: the repository is a live page nobody here
        // rewrote, so a reload would throw away whatever the user was reading
        // on it. This is the caller `reloading: false` was left in for.
        hud.onOpenRepository = {
            let url = StateLegend.repositoryURL
            if BrowserFocus.focusExistingTab(url, reloading: false) == .notFound {
                NSWorkspace.shared.open(url)
            }
        }
        // The message tray's wires. File drops, card paste and handoff
        // context are its producers, and all three stage ordinary strings.
        //
        // Answered from a CACHED tuple, never a live probe: render() calls
        // this on every repaint, and resolveReplyContext shells out to
        // `claude agents --json` for a pid the tray does not need. Rule 9 —
        // the main actor draws, it does not wait on a subprocess.
        hud.replyTargetForDrop = { [weak self] in self?.dropTarget }
        // …and a hand may ask for it to be brought current first. Same
        // ladder, same cache, one sqlite read — on a press, never a paint.
        hud.refreshReplyTarget = { [weak self] in self?.refreshDropTarget() }
        hud.stagedFragments = { [weak self] session in
            self?.coordinator?.attachments.staged(for: session) ?? []
        }
        hud.onUnstage = { [weak self] session, fragment in
            Track.record("chip_removed", ["agent_id": Track.hash(session)])
            self?.coordinator?.attachments.unstage(fragment, session: session)
        }
        // The Attach door (ruled 15 Sep). A picker needs the app in front
        // for the moment it is open; the panel stays non-activating and the
        // terminal gets the keyboard back when the sheet closes. What was
        // picked is staged exactly as a drop is.
        hud.onAttach = { [weak self] in
            guard let self else { return }
            let picker = NSOpenPanel()
            picker.canChooseFiles = true
            picker.canChooseDirectories = false
            picker.allowsMultipleSelection = true
            picker.prompt = StateLegend.attachTitle
            picker.message = "Send with your reply"
            NSApp.activate(ignoringOtherApps: true)
            picker.begin { [weak self] response in
                guard let self else { return }
                guard response == .OK, !picker.urls.isEmpty else {
                    Permissions.log("picker: cancelled")
                    Track.record("files_picked", ["count": .int(0), "accepted": false, "staged": 0])
                    return
                }
                let items = picker.urls.map { DroppedItem.file($0.path) }
                let accepted = hud.onItemsStaged?(items, .picker) ?? false
                if accepted { hud.render() }
            }
        }
        // Send with the microphone closed (ruled 15 Sep): the typed line and
        // the chips go now. The click is the consent, so there is no undo
        // window; the same `send` the countdown hands off to does the rest.
        // The typed line is kept in the queue store as you type and read
        // back when the card is selected (17 Sep). Off the main actor: the
        // store has its own queue, and a keystroke must not wait on a disk.
        hud.onDraftChanged = { [weak self] session, text in
            guard let store = self?.store else { return }
            DispatchQueue.global(qos: .utility).async {
                do { try store.saveDraft(text, session: session) }
                catch { Permissions.log("draft: save failed: \(error)") }
            }
        }
        hud.draftFor = { [weak self] session in
            (try? self?.store?.draft(session: session)) ?? nil
        }
        hud.onSendTyped = { [weak self] text in
            guard let self else { return }
            // The write resolves its own target. The panel asked already;
            // this is the guarantee that does not depend on which door the
            // words came through.
            refreshDropTarget()
            guard let target = dropTarget else {
                lastStatusLine = "nothing to send to yet"
                return
            }
            Task { @MainActor in _ = await self.sendTyped(text, to: target.sessionId) }
        }
        hud.onItemsStaged = { [weak self] items, via in
            let event: String = {
                switch via {
                case .drop: return "files_dropped"
                case .paste: return "pasted"
                case .picker: return "files_picked"
                case .typed: return "typed_line"
                }
            }()
            guard let self, let coordinator else { return false }
            // A picker can sit open for as long as you like, and a drag
            // began under whatever card was up when it started: resolve at
            // the moment the file lands.
            refreshDropTarget()
            guard let target = dropTarget else {
                // Refused rather than swallowed. The overlay never appears
                // without a target, so this is the race where the last
                // session died mid-drag — say so instead of eating the file.
                lastStatusLine = "nothing to attach to yet"
                Permissions.log("\(via.rawValue): refused, no reply target")
                Track.record(event, ["count": .int(items.count), "accepted": false, "staged": 0])
                return false
            }
            var staged = 0
            var images = 0
            var folders = 0
            for item in items {
                switch item {
                case .file(let path):
                    let fragment = AttachmentTray.quoted(path)
                    if coordinator.attachments.stage(fragment, session: target.sessionId) {
                        staged += 1
                    }
                case .directory(let path):
                    // The path is what rides, whole, with a trailing slash
                    // that the chip and the agent both read as "folder".
                    let fragment = AttachmentTray.quotedDirectory(path)
                    if coordinator.attachments.stage(fragment, session: target.sessionId) {
                        staged += 1
                        folders += 1
                    }
                case .text(let text):
                    // Already send-ready: the tray stores what will be typed.
                    if coordinator.attachments.stage(text, session: target.sessionId) {
                        staged += 1
                    }
                case .imageData(let data, let ext):
                    // A drag out of a browser, or a screenshot on the
                    // clipboard, has no file behind it. It goes to disk
                    // BEFORE it is staged — a chip pointing at bytes that
                    // live only in a pasteboard would break the moment the
                    // drag ended, and the session needs a path it can
                    // actually open. Content-hashed, so re-dropping the same
                    // image is the same chip rather than a second copy.
                    images += 1
                    guard let path = Self.persistDroppedImage(data, ext: ext) else {
                        Permissions.log("\(via.rawValue): could not persist \(data.count) bytes")
                        continue
                    }
                    let fragment = AttachmentTray.quoted(path)
                    if coordinator.attachments.stage(fragment, session: target.sessionId) {
                        staged += 1
                    }
                }
            }
            Track.record(event, [
                "count": .int(items.count), "accepted": true, "staged": .int(staged),
                "images": .int(images), "folders": .int(folders),
                "during_undo_window": .bool(hud.pendingSendUtteranceId != nil),
                "agent_id": Track.hash(target.sessionId),
            ])
            guard staged > 0 else {
                lastStatusLine = "already attached"
                Permissions.log("\(via.rawValue): nothing new, \(items.count) item(s) already attached")
                return true    // taken, just nothing new — never an error badge
            }
            let total = coordinator.attachments.staged(for: target.sessionId).count
            // A folder is not a file, and the receipt says which it took.
            let noun = folders == staged ? "folder" : "file"
            lastStatusLine = via == .paste
                ? "pasted to \(target.label)"
                : "\(staged) \(noun)\(staged == 1 ? "" : "s") attached to \(target.label)"
            // The RESOLVED session, so a drop in the seconds after a launch
            // registers logs the agent it actually reached rather than the
            // retired `launch:` key it was addressed to.
            let landedOn = coordinator.attachments.realSession(target.sessionId)
            Permissions.log("\(via.rawValue): staged \(staged) for "
                            + "\(landedOn.prefix(8)) (\(total) total)")
            // A drop during the undo window changes THIS message, not a
            // mysterious future one. Core binds the newly staged fragments to the
            // pending utterance; the HUD refreshes the exact text that will be
            // sent without replacing or restarting its one countdown.
            if let utteranceId = hud.pendingSendUtteranceId,
               let text = try? coordinator.refreshPendingSend(
                    utteranceId: utteranceId, sessionId: target.sessionId) {
                hud.updatePendingSendText(text, utteranceId: utteranceId)
            }
            rebuildMenu()
            return true
        }
        hud.onBreadcrumbHome = { [weak self] in self?.goHomeFromCard(via: "breadcrumb") }
        // The drills' one source of truth about the grid. Wired here because
        // this is the object that knows; the panel never guesses rows, and
        // never invents an empty list to mean "go home".
        hud.gridRows = { [weak self] in self?.sessionRowsNow() ?? [] }
        hud.onPendingSendStopped = { [weak self] cardRestored in
            // Don't send has landed the panel somewhere alive. A restored card
            // gets its dwell clock back (ruling 14's shape — same as the arm
            // revert); a readback that was the whole panel yields to the grid
            // it was covering.
            if cardRestored { self?.scheduleReturnToGrid() }
            else { self?.showIdleGrid() }
        }
        hud.onClearLamp = { [weak self] id in
            guard let self, let coordinator = self.coordinator else { return }
            // "Mischief managed" (ruled 06 Aug): the lamp click means "I don't
            // care about this one" — heard, not announced, not invited. Same
            // cursor write a played announcement lands on, so nothing new to
            // reconcile.
            if let target = try? coordinator.waiting().first(where: { $0.sessionId == id }) {
                // Dismiss, not markHeard: the click means "I don't care about
                // this one" — a decision about attention, not a claim to have
                // heard it. Dismissal removes the row from waiting() outright;
                // the announce path never sees it again either.
                try? coordinator.dismiss(sessionId: id, through: target.latestId)
                Permissions.log("lamp: cleared \(target.callsign ?? id.prefix(8).description) by click")
            }
            // And the row leaves the grid (18 Aug). Dismissal alone was only
            // ever half of what the gesture means: it silences the TURN, and
            // the user is switching off the SESSION. Both, or a green row you
            // just filed sits there quietly, still on the panel.
            LampSwitch.turnOff(id)
            Permissions.log("lamp: switched off \(id.prefix(8))")
            Track.record("lamp_switched_off", ["agent_id": Track.hash(id), "via": "click"])
            self.showIdleGrid()
        }
        // The other half of the switch: the list hands a session back.
        // No process work at all — this row's agent has been running the whole
        // time — so unlike revive there is nothing to launch, wait for, or
        // announce. It is a line in a file and a repaint.
        hud.onRestoreLamp = { [weak self] id in
            LampSwitch.turnOn(id)
            Permissions.log("lamp: switched on \(id.prefix(8))")
            Track.record("lamp_switched_on", ["agent_id": Track.hash(id), "via": "click"])
            self?.showIdleGrid()
        }
        hud.onLeaveSettings = { [weak self] in
            guard let self else { return }
            self.coordinator?.speech.stop()
            self.showIdleGrid()
        }

        hud.onPreviewVoice = { [weak self] id in
            guard let self else { return }
            // Silence the last preview first. Auditioning voices means switching
            // fast, and without this each pick layered onto the one before it,
            // which is the one thing this app must never do.
            self.coordinator?.speech.stop()
            // Play the real thing. A stock sample tells you how a voice handles a
            // stock sentence; what you actually want to know is how it handles YOUR
            // summaries, which are dense, full of proper nouns, and end in a question.
            // Preview only — the narrator (VoiceCatalog.selectedVoiceId) is not
            // touched; the roster check is what changes who speaks for sessions.
            Task { @MainActor in
                // A row for a voice that is not installed cannot be auditioned, so
                // pressing it does the thing you actually wanted: opens the page that
                // downloads it. The row is the button.
                if SystemVoiceCatalog.isDownloadRow(id) {
                    if let url = URL(string: SystemVoiceCatalog.settingsURL) {
                        NSWorkspace.shared.open(url)
                    }
                    self.lastStatusLine = "Settings › \(SystemVoiceCatalog.remainingSteps)"
                    return
                }
                let sample = SpokenTextSanitizer().sanitize(self.previewText())
                // A macOS voice cannot be auditioned through the ElevenLabs path.
                // `chain.speak(voice:)` takes an ElevenLabs id; handed a system
                // identifier it recognised nothing, fell through to the single system
                // provider, and that provider spoke in ITS configured voice — so every
                // row played the same voice and the picker was unusable.
                if SystemVoiceCatalog.isSystemVoice(id) {
                    // One long-lived provider rather than one per press, so the
                    // `stop()` above actually silences the previous preview. A fresh
                    // instance each time would leave the old one talking.
                    self.voicePreview.stop()
                    self.voicePreview.voiceIdentifier = id
                    try? await self.voicePreview.speak(sample, onWord: nil)
                } else {
                    guard let chain = self.coordinator?.speech else { return }
                    _ = await chain.speak(sample, voice: id)
                }
            }
        }

        // A checked voice goes to the roster it BELONGS to. This one function is
        // where the 400 loop came from: the pane lists both families, and this
        // appended whatever was checked to the single ElevenLabs roster, so
        // checking a system voice put an Apple identifier into the cloud
        // rotation. Routing by id family is the whole fix, and it makes the bug
        // unreachable rather than merely unlikely.
        hud.onToggleVoice = { [weak self] id, nowOn in
            guard let self else { return }
            let system = SystemVoiceCatalog.isSystemVoice(id)
            var roster = (system ? VoiceRoster.loadSystem() : VoiceRoster.load())
                .filter { $0 != id }
            if nowOn { roster.append(id) }
            if system { VoiceRoster.saveSystem(roster) } else { VoiceRoster.save(roster) }
            self.hud.updateSettings(roster: Self.checkedVoices())
            Permissions.log("roster: \(nowOn ? "added" : "dropped") \(id) to the "
                            + "\(system ? "system" : "ElevenLabs") roster "
                            + "(\(roster.count) on it)")
            Track.record("roster_changed", ["action": nowOn ? "added" : "dropped",
                                            "provider": system ? "system" : "elevenlabs",
                                            "roster_size": .int(roster.count)])
        }

        hud.onRosterReordered = { ids in
            // One drag reorders one family; the other roster's order is untouched.
            VoiceRoster.save(ids.filter { !SystemVoiceCatalog.isSystemVoice($0) })
            VoiceRoster.saveSystem(ids.filter(SystemVoiceCatalog.isSystemVoice))
            Permissions.log("roster: reordered to \(ids.count) entries across both rosters")
            Track.record("roster_changed", ["action": "reordered", "roster_size": .int(ids.count)])
        }

        hud.onShowRecentAudio = { [weak self] in self?.showRecentAudio() }
        // Where this Mac stands with credits, as one amber line on the grid
        // that opens Setup. The summariser keeps the standing; the panel only
        // shows it. Ruled 15 Sep after a floor summary read as a broken prompt.
        CreditStanding.observe { [weak self] _ in
            // Out of credits with a pasted key is not amber: the key carries on.
            let ownKey = Secrets.read(.openRouterAPIKey) != nil || Secrets.read(.anthropicAPIKey) != nil
            DispatchQueue.main.async { self?.hud.setCreditStanding(CreditStanding.current.line(ownKey: ownKey)) }
        }
        // Offline, as its own quiet line: grey, not amber, and only after ten
        // seconds without a network, so a blip shows nothing. Ruled 22 Sep:
        // offline is not a credits state and has nothing for the person to do.
        Connectivity.start().observeOffline { [weak self] offline in
            DispatchQueue.main.async { self?.hud.setOffline(offline) }
        }
        // One door per pane. The panel asks for a tab; the host assembles that
        // tab's data and shows it. Nothing re-renders a pane it has not fed.
        hud.onOpenSettingsTab = { [weak self] tab in
            guard let self else { return }
            switch tab {
            case .agents: hud.showAgentSettings()
            case .setup: hud.showSetupSettings()
            case .voices: openSettings(tab: .voices)
            case .recent: showRecentAudio()
            }
        }
        hud.onDefaultHarnessChanged = { [weak self] in self?.rebuildMenu() }

        // Play carries its state on the row (▶/■), so the player reports
        // every change and the pane re-renders from the store + playingId —
        // one source of truth, no view-side state.
        utterancePlayer.onStateChange = { [weak self] in
            guard let self else { return }
            self.hud.updateRecentAudio(events: self.recentAudioEvents())
        }
        hud.onPlayAudioEvent = { [weak self] id in
            guard let self, let store = self.store,
                  let row = try? store.utterances(limit: 200).first(where: { $0.id == id }),
                  let path = row.audioPath, FileManager.default.fileExists(atPath: path)
            else {
                Permissions.log("recent-audio: no audio on disk to play")
                return
            }
            Track.record("recent_audio", ["action": "played"])
            self.utterancePlayer.toggle(id: id, path: path)
        }

        hud.onRevealAudioEvent = { [weak self] id in
            guard let self, let store = self.store,
                  let row = try? store.utterances(limit: 200).first(where: { $0.id == id }),
                  let path = row.audioPath, FileManager.default.fileExists(atPath: path)
            else {
                Permissions.log("recent-audio: no audio on disk to reveal")
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            Permissions.log("recent-audio: revealed \(id.prefix(8)) in Finder")
            Track.record("recent_audio", ["action": "revealed"])
        }

        // A row's ↻ — the ONLY path that retries a transcription (ruled
        // 13 Aug: humans retry, the machine does not). Mark the row spent,
        // run the chain over its saved audio, re-render with whatever the
        // store now says. The heavy halves (decode, network, recognition)
        // are nonisolated async — rule 9 holds.
        hud.onRetryAudioEvent = { [weak self] id in
            guard let self, let store = self.store else { return }
            self.hud.updateRecentAudio(events: self.recentAudioEvents(retrying: id))
            Task { @MainActor in
                do {
                    if let updated = try await store.retryTranscription(utteranceId: id) {
                        Track.record("audio_retry", ["via": "recent_row",
                                                     "outcome": updated.transcriptText == nil ? "no_transcript" : "transcribed"])
                        Permissions.log("recent-audio: retried \(id.prefix(8)) → "
                            + "\(updated.transcriptText.map { "\($0.count) chars" } ?? "no transcript") "
                            + "(\(updated.transcriptProvider ?? "no provider"))")
                    } else {
                        Permissions.log("recent-audio: \(id.prefix(8)) has no audio to retry")
                    }
                } catch {
                    Permissions.log("recent-audio: retry \(id.prefix(8)) failed: \(error)")
                }
                self.hud.updateRecentAudio(events: self.recentAudioEvents())
            }
        }

        hud.onDismiss = { [weak self] turnStaysOwed in
            guard let self else { return }
            self.coordinator?.speech.stop()
            GreetingCache.stop()
            self.isAnnouncing = false
            // Dismiss ends the listening; it does not unsay what was said.
            // This line used to read `_ = try? self.recorder.stop()` — the
            // one place in the app that took a finished capture and threw it
            // away — and on 14 Sep 2026 a click on the menu bar icon put
            // 3m31s of dictation through it. The stream goes with the
            // capture, because the streamed final is usually the transcript.
            if self.recorder.isRecording {
                let stream = self.recorder.takeStream()
                if let capture = try? self.recorder.stop() {
                    self.keepDismissedCapture(capture, stream: stream)
                }
            }
            self.handsFreeListening = false
            self.recordingDestination = nil
            self.isBusy = false
            // Dismiss means the item is done with — not "hide the window and leave
            // it in the queue", which is what made the button meaningless.
            // Unless it ended a reply: then the turn stays owed (ruled 14 Sep,
            // `PanelState.dismissKeepsTheTurn`), so the row stays green and on
            // the grid, and Discuss on its page still reads the card.
            if let sessionId = self.hud.currentEventId {
                if turnStaysOwed {
                    Permissions.log("dismiss: ended the reply to \(sessionId.prefix(8)); turn stays owed")
                } else {
                    self.dismissCurrent(sessionId)
                }
            }
            self.activeConversation = nil
            self.updateTitle()
            self.rebuildMenu()
        }

        // hud.onReply / hud.onStopReply are dead (simplification pass): they
        // existed for the panel's Reply button, and the button rows are gone —
        // chords are the interface (hold ⌥ / ⌥⌥ hands-free / deep links).

        // Existing installations were created before storage was private by
        // default, so their modes are only fixed by doing it explicitly at startup.
        // `QueueStore.supportDirectory`, so the isolated test build hardens
        // its OWN directory rather than reaching into the real app's.
        PrivateStorage.harden(directory: QueueStore.supportDirectory)
        // The failure record (Core `Failures`): every card the panel shows
        // becomes one scrubbed, structured line in failures.jsonl, beside the
        // other private files. Configured before any site can fail, and the
        // environment it depends on is probed off-main right away.
        Failures.configure(directory: QueueStore.supportDirectory)
        Failures.trace = { Permissions.log("failure: \($0)") }
        // The product-event funnel (Core `Track`), salted with the same
        // install id, writing events.jsonl beside failures.jsonl. Common
        // properties ride every event from here on.
        Track.configure(directory: QueueStore.supportDirectory, installId: Failures.installId)
        Track.setCommon([
            "app_version": .token(Track.token(from: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?").tokenString),
            "app_channel": .token(AppIdentity.channel.rawValue),
            "app_arch": .token(EnvironmentProbe.currentArch),
            "app_translated": .bool(EnvironmentProbe.isTranslated),
        ])
        // The two facts a Slack alert wants: is this install new, and did
        // this launch bring a new version. The previous version is the one
        // this machine last launched, kept in defaults, so an update shows
        // up as the pair rather than as an absence.
        let thisVersion = (Bundle.main.infoDictionary ?? [:])["CFBundleShortVersionString"] as? String ?? "?"
        let previousVersion = UserDefaults.standard.string(forKey: "TBLastLaunchedVersion")
        UserDefaults.standard.set(thisVersion, forKey: "TBLastLaunchedVersion")
        var launched: [String: TrackValue] = [
            "launched_by": .token(CommandLine.arguments.contains("--selftest-hud") ? "relaunch" : "login_or_user"),
            "first_launch": .bool(Failures.installIdWasMinted),
            "updated": .bool(previousVersion != nil && previousVersion != thisVersion),
        ]
        if let previousVersion { launched["previous_version"] = Track.token(from: previousVersion) }
        // Every permission, by name, at every launch (ruled 7 Sep: "missing
        // permissions is a good thing to alert on and be clear about"). A
        // microphone that is denied is the difference between an app that
        // does nothing and an app that is broken, and the person who has it
        // usually cannot tell which.
        //
        // RECORDED SYNCHRONOUSLY, and that is deliberate after getting it
        // wrong once. Deferring this into a `Task` so an awaited automation
        // probe could sharpen one field dropped the whole event instead:
        // `beginDrills()` sets `Track.suppressed` while the slate runs, and
        // `relaunch.sh` passes `--selftest-hud` on EVERY deploy, so the
        // deferred record landed inside that window and was discarded. Seen
        // live on 13 Sep at e770131 -- drills held the panel at 00:19:42.790,
        // the event never appeared, and the build went on recording every
        // OTHER event normally, which is what made it look fine.
        //
        // So: automation reads `unknowable` here, because at this instant that
        // is TRUE -- the probe is cached and its refresh cannot run until this
        // method returns. An honest "not measured yet" costs nothing now that
        // `failingTheGate` no longer counts it as a refusal. A sharper reading
        // belongs in a later event of its own, never in a late copy of this one.
        for kind in Permissions.Kind.allCases {
            let name = Track.token(from: kind.title).tokenString
            launched["permission_\(name)"] = Track.token(from: "\(Permissions.state(kind))")
        }
        // `failingTheGate`, never a hand-rolled `!= .active`: this alert must
        // agree with the gate it is reporting on, or it cries missing at a
        // user the app is letting straight in.
        let missing = Permissions.failingTheGate.map { Track.token(from: $0.title).tokenString }
        launched["permissions_missing"] = .int(missing.count)
        if !missing.isEmpty { launched["permissions_missing_names"] = .prose(missing.joined(separator: " ")) }
        Track.record("app_launched", launched)
        // Proof for `permissionSurfaces`. The drill slate suppresses `Track`,
        // so a drill cannot ask the store whether this landed; it asks this.
        AppDelegate.launchEventRecorded = true
        Diagnostics.refreshEnvironment(reason: "startup")
        // Sending, one run-loop turn later: after this method returns and the
        // panel has painted, so the SDK's start (a crash handler, a watchdog
        // thread) is never in the way of the first frame. Dormant without a
        // DSN; see Diagnostics.
        DispatchQueue.main.async { Diagnostics.startReporting() }

        ElevenLabsSpeechProvider.trace = { Permissions.log("11labs: \($0)") }
        // Populate the picker from the account rather than a hardcoded list.
        Task { @MainActor in
            _ = await VoiceCatalog.refresh()
            self.rebuildMenu()
        }
        Coordinator.trace = { Permissions.log("routing: \($0)") }
        wireAgentNames()
        HubMirror.trace = { Permissions.log("hub: \($0)") }
        TmuxTransport.trace = { Permissions.log($0) }
        // The ownership lookup's own evidence. Without it, a session killed
        // for being "hand-started" leaves only the conclusion in the log and
        // no way to tell a real absence from a question that timed out.
        Tmux.trace = { Permissions.log($0) }
        ClaudeAgentsCLI.trace = { Permissions.log("liveness: \($0)") }
        SessionOwnershipReconciliation.trace = { Permissions.log($0) }
        AgentLedger.trace = { Permissions.log($0) }
        SessionLauncher.trace = { Permissions.log("launcher: \($0)") }
        Recorder.trace = { Permissions.log($0) }
        AudioSystemHealth.trace = { Permissions.log($0) }
        Recorder.onListeningAcknowledged = { Earcons.acknowledge(.listening) }
        SessionTermination.trace = { Permissions.log($0) }
        Secrets.trace = { Permissions.log("secrets: \($0)") }
        QueueStore.trace = { Permissions.log("queue: \($0)") }
        Permissions.log("args=\(CommandLine.arguments)")
        // Say out loud whether the thing this app depends on is actually wired.
        //
        // Nothing checked before, and the hook contract is to exit 0 whatever happens
        // — so a renamed or moved script is indistinguishable from a healthy one. That
        // is how events stopped for 37 minutes during active use with no symptom but
        // lamps that would not turn green, and how `artifact-hook` shipped and sat
        // uninstalled without ever being mentioned.
        // One roster became two (20 Aug). Runs before anything reads either, and
        // is a no-op on every launch after the first.
        if let split = VoiceRoster.splitMixedRoster() {
            Permissions.log("roster: split one mixed roster into "
                            + "\(split.cloud) ElevenLabs + \(split.system) system voices")
        }

        // The rules every agent reads: staged from this app, linked into every
        // harness, and checked again every hour (RulesReconcile). Until 30 Sep
        // the skills half ran only when a hook was broken, so a Mac with
        // healthy hooks kept stale skills for days. Unconditional now.
        if let problem = HookManifest.machineSummary() {
            Permissions.log("startup: \(problem)")
        }
        RulesReconcile.run(trigger: "launch", note: { [weak self] in self?.hud.note($0) })
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                RulesReconcile.run(trigger: "hourly", note: { [weak self] in self?.hud.note($0) })
            }
        }
        // Pages published, turns finished, the rules each session holds and
        // a daily count of what the person did, into Track (PageTelemetry,
        // UsageDay; 24 Oct 2026). File reads, so off the main actor.
        Coordinator.onTurnsCompleted = { turns in
            Task.detached(priority: .utility) { PageTelemetry.turnsCompleted(turns, emit: Track.record) }
        }
        let telemetryTick: @Sendable () -> Void = {
            Task.detached(priority: .utility) {
                PageTelemetry.drain(emit: Track.record)
                UsageDay.shared.flush(emit: Track.record)
            }
        }
        telemetryTick()
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in telemetryTick() }

        // Fix stale Write() permission rules to Edit() before they matter. A
        // deep-research install left these in a remote user's settings, printed
        // twice on every claude launch. The user is non-technical, so the app
        // rewrites them and logs what it changed rather than showing a warning
        // or asking anyone to run a command (ruled 10 Sep).
        let rulesFixed = ClaudeConfigRepair.repairStaleWriteRules(
            settingsURL: ClaudeConfigRepair.userSettingsURL,
            trace: { Permissions.log($0) })
        if rulesFixed > 0 {
            Track.record("config_repaired",
                         ["kind": "write_to_edit", "count": .int(rulesFixed)])
        }

        // Look at the checklist without launching a second live instance.
        //   TranquilityApp --dump-onboarding /tmp/gate.png
        if let i = CommandLine.arguments.firstIndex(of: "--dump-onboarding"),
           i + 1 < CommandLine.arguments.count {
            // Optional third argument names a scenario, so the states a
            // developer machine cannot reach are still reviewable:
            //   --dump-onboarding /tmp/a.png fresh|midway|done
            if i + 2 < CommandLine.arguments.count {
                switch CommandLine.arguments[i + 2] {
                case "fresh":
                    Permissions.previewStates = [.microphone: .notAsked,
                                                 .speechRecognition: .notAsked,
                                                 .inputMonitoring: .notAsked,
                                                 .accessibility: .notAsked]
                case "midway":
                    Permissions.previewStates = [.microphone: .active,
                                                 .speechRecognition: .notAsked,
                                                 .inputMonitoring: .pendingRestart,
                                                 .accessibility: .denied]
                case "stuck":
                    // The state this whole change exists for: a restart was
                    // asked for, the user did it, and nothing changed.
                    Permissions.previewStates = [.microphone: .active,
                                                 .speechRecognition: .active,
                                                 .inputMonitoring: .stale,
                                                 .accessibility: .active,
                                                 .automation: .active]
                default: break
                }
            }
            // `prereq` photographs STAGE TWO, which had no preview at all and
            // is the stage that shipped a door below the bottom edge. Pair it
            // with TB_PREREQ_DEMO=1, which is what makes the rows show a fresh
            // machine's state on a developer's.
            let stage: OnboardingWindow.Stage =
                (i + 2 < CommandLine.arguments.count
                    && CommandLine.arguments[i + 2] == "prereq")
                ? .prerequisites : .permissions
            onboarding.writePreview(to: CommandLine.arguments[i + 1], stage: stage)
            NSApp.terminate(nil)
            return
        }
        // The grid as it really is, from live data, photographed and gone.
        //   TranquilityApp --allow-second-instance --live-grid-shot /tmp/g.png
        //
        // `--pose-shot grid` draws FIXTURES, which is right for chrome and
        // useless for "does a Codex row have a name today". Added 30 Aug after
        // shipping a name fix that could only be checked by asking Robert to
        // look at his own screen.
        // The search field over the live grid, same reason as
        // --live-grid-shot: a fixture cannot answer a question about today.
        if let i = CommandLine.arguments.firstIndex(of: "--search-shot"),
           i + 1 < CommandLine.arguments.count {
            // The grid first, which is what builds the panel, and the only
            // path a person can take: you are on the grid before you search.
            showIdleGrid()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            if !CommandLine.arguments.contains("--cold") {
                SessionDiscovery.warm()
            }
            openSearch()
            RunLoop.current.run(until: Date().addingTimeInterval(1.5))
            // `--words "..."` types into the field, so the picture shows the
            // answers in place of the rows.
            if let w = CommandLine.arguments.firstIndex(of: "--words"),
               w + 1 < CommandLine.arguments.count {
                hud.searchList.filterForTesting(CommandLine.arguments[w + 1])
                RunLoop.current.run(until: Date().addingTimeInterval(2.0))
            }
            if let png = hud.poseSnapshot() {
                try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
                Permissions.log("search-shot: wrote \(CommandLine.arguments[i + 1])")
            } else {
                Permissions.log("past-agents-shot: nothing rendered")
            }
            NSApp.terminate(nil)
            return
        }
                if let i = CommandLine.arguments.firstIndex(of: "--live-grid-shot"),
           i + 1 < CommandLine.arguments.count {
            // The scan first. The rows whose lamp is off come from the
            // transcripts on disk, and a picture taken before the scan lands
            // shows none of them (30 Nov 2026: "19 on, 0 off").
            if !CommandLine.arguments.contains("--cold") { SessionDiscovery.warm() }
            showIdleGrid()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            // `--scrolled` photographs the end of the list: the rows whose
            // lamp is off, which sit below the window.
            if CommandLine.arguments.contains("--scrolled") {
                hud.scrollGridToEnd()
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            if let png = hud.poseSnapshot() {
                try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
                Permissions.log("live-grid-shot: wrote \(CommandLine.arguments[i + 1])")
            } else {
                Permissions.log("live-grid-shot: nothing rendered")
            }
            NSApp.terminate(nil)
            return
        }
                if CommandLine.arguments.contains("--show-onboarding")
            || CommandLine.arguments.contains("--show-prerequisites") {
            onboarding.show { }
        }
        // The Dock tile, before the drills and before either onboarding
        // branch: a menu-bar-only app on a full menu bar is invisible, and
        // this is the door that is always there. It sat after the drills
        // for one deploy (20:50, 15 Sep) and the emptyRoom drill measured a
        // tile that had not been asked for yet.
        showDockTile(because: "launch")
        if CommandLine.arguments.contains("--selftest-hud") {
            refreshIsCheapDrill()
            permissionSurfacesDrill()
            transcriptionNoSpeechDrill()
            refusedStartDrill()
            continuedNamesDrill()
            beatPileUpDrill()
            hud.selfTest()
            // Before selfTestPendingSend: that one holds the panel for five more
            // seconds and releases the drill hold when it is done.
            hud.selfTestReadbackDoor()
            hud.selfTestPendingSend()
            // The voice-menu cache drill (issue 14, nested blocker). By the
            // time this checks, the snapshot must be warm, the menu must
            // carry the Voice submenu, and a rebuild must be quick even with
            // the catalogue populated — the tick never again pays the TTS
            // daemon's price.
            //
            // Polls until the snapshot has actually loaded rather than
            // sleeping a fixed duration and hoping — fixed at a flat 4s
            // until 24 Aug, when this drill started failing identically on
            // `main` and this branch the same afternoon on builds whose
            // panel source was byte-identical (2026-08-24-tb-state-on-the-
            // arc). A fixed sleep races an off-thread load with no
            // completion signal, so any machine (or TTS daemon) slower than
            // whatever the deadline was tuned against fails through no
            // fault of the build — measuring the hour, not the build, the
            // same class of flake this drill's own doc comment already
            // records being fixed once before in the sibling assertion
            // below. Bounded at 10s (the old deadline, well doubled) so a
            // genuinely broken loader still fails the drill rather than
            // hanging the launch.
            Task { @MainActor in
                var warm = false
                for _ in 0..<50 {
                    if !SystemVoiceCatalog.cachedRows().catalogue.isEmpty { warm = true; break }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                // TWO rebuilds, and the gate reads the second (18 Aug).
                //
                // The drill's name is "cacheWarm" and its assertion was
                // "warmRebuildIsQuick", but nothing here guaranteed the
                // measured rebuild WAS warm: it raced whatever else had
                // rebuilt the menu since launch, and it failed 9 of 24
                // deploys, in both directions, on builds whose panel source
                // was byte-identical. A drill that flips on an identical
                // binary is measuring the hour, not the build — and a gate
                // that is red a third of the time teaches everyone to read
                // past a red gate, which costs more than the drill is worth.
                //
                // So the first rebuild pays whatever one-time price exists
                // and is REPORTED, not asserted; the second is the warm one
                // and is what the gate reads. The section split says which
                // part of the function spent the time, because measuring it
                // from outside the app ruled out every candidate the
                // comments here name: the rows cache never blocks a reader
                // (its loader runs on a global queue and the lock only
                // guards assignments), the ElevenLabs cache file reads in
                // 0.11 ms, and the CoreAudio resolves cost 5 to 9 ms with a
                // Bluetooth device connected. What is left is a first-menu
                // cost of 125 to 300 ms, which is the right magnitude for
                // the slow mode and is exactly what a first-versus-second
                // measurement tells apart.
                let cold = self.timedRebuildMenu()
                let hot = self.timedRebuildMenu()
                SelfTest.report("voiceMenu.cacheWarm", [
                    ("snapshotLoaded", warm),
                    // statusMenu, not statusItem.menu: the item's menu slot is
                    // deliberately nil except during a right-click, so the
                    // built menu lives in the property (caught by this drill's
                    // own first deploy reading the wrong one).
                    ("voiceSubmenuBuilt",
                     self.statusMenu?.items.contains { $0.title == "Voice" } ?? false),
                    ("warmRebuildIsQuick", hot.total < 50),
                ])
                Permissions.log(
                    "selftest voiceMenu: warm rebuild \(Int(hot.total))ms "
                    + "(voices \(Int(hot.voices)), mic \(Int(hot.mic))) · "
                    + "first rebuild \(Int(cold.total))ms "
                    + "(voices \(Int(cold.voices)), mic \(Int(cold.mic)))")
            }
            // The mic drill asks the one question a deploy can answer without
            // opening the real microphone (that boundary is relaunch.sh's,
            // stated where it excludes --selftest-arm): did warm-up leave the
            // machine WARM — unit built, initialized, device bound, HAL start
            // prepaid? Scheduled off the drill path because warmUp runs on
            // the recorder's own queue; three seconds is far past its worst
            // case. SKIP (not PASS) without the mic grant: an unauthorized
            // machine proves nothing either way. The table's own legality is
            // proven in Core by MicMachineTests, not re-drilled here.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard Recorder.microphoneAuthorized() else {
                    Permissions.log("selftest mic: SKIP — microphone not granted")
                    return
                }
                SelfTest.report("mic", [
                    ("warmAtRest", self.recorder.micStateName == "warm"),
                    ("autoArmOpen", self.recorder.allowsAutoArm),
                ])
            }

            // Hands-free audio, on every deploy, because on 23 Sep every one of
            // its five failures was caught by a person listening after the
            // build was already on the machine — a chipmunk twice, the wrong
            // voices twice, and a dead microphone. None of them could fail a
            // unit test: `swift test` cannot hear, and no self-test touched the
            // audio path at all. These are the two questions a deploy CAN
            // answer without opening a session or spending a cent, and each one
            // is a failure that actually happened.
            Task { @MainActor in
                // One: is there an output device, and can we read the rate off
                // it? The whole chipmunk was a rate that changed under a module
                // which had read it once, and the log line that finally showed
                // it named the device but not its rate.
                let device = OutputRateFollower.defaultOutput()
                let rate = OutputRateFollower.rate(of: device)
                // Two: does the voice door answer, and does its answer unwrap
                // to a voice? On 23 Sep it exited 1 for an hour because the
                // `tbase` on disk was two days old, and then, once it answered,
                // the reply was read off the wrapper instead of the payload.
                // Both were silent: no voice means "speak as the manager", and
                // that is nobody's error.
                let fleet = try? await ManagerCommand.run(ManagerConfig.tbasePath(), ["targets", "--json"])
                let live = (fleet?.code == 0 ? fleet?.out.data(using: .utf8) : nil)
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }
                guard let session = live?.compactMap({ $0["sessionId"] as? String }).first else {
                    Permissions.log("selftest handsFreeAudio: SKIP — no live session to ask about"
                                    + " (output device \(device) at \(Int(rate)) Hz)")
                    return
                }
                // Through the wire's own host, as the bot asks it: a `voice`
                // call frame in, a result frame out.
                let call = try? JSONSerialization.data(withJSONObject: [
                    "wire": "call", "id": "selftest-voice", "tool": "voice",
                    "args": ["agent": session], "deadline_ms": 2000,
                ] as [String: Any])
                var reply: Data?
                if let call { reply = await AppDelegate.managerToolHost.handle(call) }
                let result = reply.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let answered = result?["ok"] as? Bool == true
                let cloud = (result?["data"] as? [String: Any])?["cloud"] as? String
                SelfTest.report("handsFreeAudio", [
                    ("anOutputDeviceExists", device != 0),
                    ("itsRateIsReadable", rate > 0),
                    ("theVoiceDoorAnswers", answered),
                    ("andNamesAVoice", !(cloud ?? "").isEmpty),
                ])
                Permissions.log("selftest handsFreeAudio: output device \(device)"
                                + " at \(Int(rate)) Hz · \(session.prefix(8))"
                                + " speaks as \(cloud ?? "—")")
            }

            // The keep-audio data path (ruling-an-open-microphone-is-a-promise),
            // on a throwaway store so it needs neither the mic nor the real
            // audio directory and cannot collide with anyone using the machine.
            // Off-main: it does filesystem and GRDB work (rule 9).
            Task.detached(priority: .utility) { runKeepAudioDrill() }
        }

        // Instant-arm evals E2/E4/E5 (docs/instant-arm.md), driven through the
        // real handler with the real recorder and store. Needs the microphone
        // grant; logs SKIPPED honestly when it is absent.
        if CommandLine.arguments.contains("--selftest-arm") {
            Task { @MainActor in
                // Let launch settle: first idle paint, permission poll.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self.runArmSelftest()
            }
        }

        // Drive the real speech chain end to end so the highlight can be checked
        // from code instead of from a screenshot.
        if CommandLine.arguments.contains("--selftest-speak") {
            let text = SpokenTextSanitizer().sanitize(
                "Testing the word highlight. The second sentence should light up after the first.")
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                hud.showAnnouncement(spoken: text,
                                     sessionId: "selftest", pid: nil,
                                     project: "tranquility-base", cwd: nil)
                _ = await SpeechChain().speak(text, onWord: { [weak self] range in
                    Task { @MainActor in self?.hud.highlight(upTo: range.upperBound) }
                })
                Permissions.log("selftest-speak finished")
            }
        }

        // The checklist's restart question is answered by the live tap, not by
        // a table of which permissions "need a restart" — see `Permissions.State`.
        Permissions.listeningProbe = { [weak self] in self?.hotkey?.isListening ?? false }
        // The real registration attempt for Input Monitoring, run from the
        // checklist's own Grant button. See `Permissions.startListening`'s
        // own doc comment for why this is needed at all.
        Permissions.startListening = { [weak self] in _ = self?.hotkey?.start() }

        startPermissionPolling()
        startWatchingForRevokedPermissions()
        refresh()

        // NOTHING asks for a permission at launch any more. Reported
        // directly, 26 Aug, against the very build meant to fix this class
        // of complaint: "it shouldn't ask for any permissions before the
        // user clicks grant." This block used to call
        // `Permissions.request(.microphone)` unconditionally right here,
        // which fired the system's own microphone dialog before the
        // checklist window had even painted, over an app that, from the
        // user's side, had shown nothing yet. The concern that motivated
        // the original call, that an app which has never asked is not
        // listed in the Microphone pane at all, is still satisfied, just
        // later: the FIRST press of that row's own Grant button
        // (`grantTapped`, OnboardingWindow.swift) is what registers it,
        // which is also the first moment a person actually asked for it.
        //
        // `allActive`, not `allGranted`: a permission granted while the
        // app was already running can be recorded by macOS and still
        // unusable here, and the grid must never be the thing shown in
        // that state, because it cannot hear or dispatch anything.
        // Reported directly, also 26 Aug, by a three-months user whose own
        // relaunch landed mid-permission-grant: "if critical permissions
        // are ever missing you should show the onboarding screen not the
        // grid because the grid won't work."
        Permissions.logEnvironment()
        // `stageTwoOwed`: the restart that stage one demands used to end the
        // onboarding outright, because this line only ever asked macOS. A
        // process whose permissions are all active can still owe the keys
        // screen (14 Sep, Gary Marx's first run). See OnboardingWindow.
        if Permissions.allActive && !OnboardingWindow.stageTwoOwed {
            // Visible proof of life. A menu-bar-only app with a full menu
            // bar is indistinguishable from a broken one; this makes
            // launch observable.
            showIdleGrid()
        } else {
            onboarding.show { [weak self] in
                self?.refresh()
                // Open, not the strip (ruled 14 Sep, 21:20): the first grid
                // after setup is the one that teaches what the strip stands
                // for, and a collapsed column teaches nothing.
                self?.hud.setCollapsed(false)
                self?.showIdleGrid()
            }
        }
        deepLinksReady = true
        drainPendingDeepLinksIfReady()
    }

    /// Hand the launch URL from a rejected Prod/Dev process to the process that
    /// owns Tranquility Base's UI. Distributed notifications cross bundle ids;
    /// the payload remains only URL strings and goes through DeepLink.parse in
    /// the owner, so the inbound security boundary does not change.
    func forwardPendingDeepLinksToOwner() {
        let strings = pendingDeepLinks.map(\.absoluteString)
        guard !strings.isEmpty else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Self.forwardedDeepLink,
            object: nil,
            userInfo: ["urls": strings],
            deliverImmediately: true)
        Permissions.log("deeplink: forwarded \(strings.count) URL(s) to owner")
    }

    @objc nonisolated func receiveForwardedDeepLinks(_ notification: Notification) {
        let strings = notification.userInfo?["urls"] as? [String] ?? []
        Task { @MainActor [weak self] in
            guard let self else { return }
            let urls = strings.compactMap(URL.init(string:))
            guard !urls.isEmpty else { return }
            Permissions.log("deeplink: owner received \(urls.count) forwarded URL(s)")
            pendingDeepLinks.append(contentsOf: urls)
            drainPendingDeepLinksIfReady()
        }
    }

    /// A2 — the hail. A turn arrived and the panel surfaced for it; say WHO and
    /// stop: a minor chime, then just the callsign through the normal speech
    /// chain. The content waits for ⌃⌥ ("go ahead"). Nothing is marked heard and
    /// no cursor moves, so standby — saying nothing — loses nothing: the grid row
    /// stays lit and ⌃⌥ later plays the full summary exactly as before.
    ///
    /// The voice is the away-channel, and this is its ONLY unprompted use in the
    /// app. It never interrupts: if anything is already speaking (or the
    /// microphone is open), the surfaced panel and the lit lamp ARE the hail and
    /// the audio is skipped — a hail that talks over another utterance would be
    /// the app interrupting itself to say less.
    /// Home from a card, by any door — ⌃⌥ or the clicked breadcrumb (ruled
    /// 06 Aug: voiced first, but the pointer works too). Stops the voice and
    /// returns to the grid, advancing NOTHING: no dismissal, no markHeard, no
    /// next announcement. A mid-speech stop also wakes the announce task,
    /// whose `.interrupted` arm repaints the grid with its own note; painting
    /// it now covers the already-finished card too.
    func goHomeFromCard(via door: String) {
        Permissions.log("\(door): home")
        Track.record("go_home", ["via": Track.token(from: door), "face_before": .token(hud.state.name)])
        // Leaving DURING Preparing is the one door out that has to reach into
        // the announcement itself. Nothing has been spoken yet, so stopping the
        // voice stops nothing: the task is still summarizing, and it would
        // arrive seconds later and paint its card over the grid you just asked
        // for — a back button that appears not to have worked, twice.
        //
        // Only from preparing. From `.speaking` the audio IS the task's
        // progress, so `speech.stop()` already ends it through the interrupted
        // path, which is what leaves the "Stopped." note the user reads.
        // Cancelling there would silence that receipt as well as the voice.
        if case .preparing = hud.state {
            announceTask?.cancel()
            announceTask = nil
        }
        coordinator?.speech.stop()
        GreetingCache.stop()
        showIdleGrid()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The OpenCode server this instance started goes with it (a child
        // does not die with its parent on macOS; a stale one is reaped at
        // the next launch by its pid file).
        OpenCodeServer.stopAll()
        DistributedNotificationCenter.default().removeObserver(self,
                                                               name: Self.forwardedDeepLink,
                                                               object: nil)
        Track.record("app_quit", ["uptime_s": .int(Int(Date().timeIntervalSince(launchedAt)))])
        Track.flush()
        Analytics.flush()
        permissionTimer?.invalidate()
        intakeTimer?.invalidate()
        inFlightTimer?.invalidate()
        hotkey?.stop()
        if recorder.isRecording { recorder.abandon() }
        // Last, and after everything above has had its say: log writes are
        // asynchronous now, so the lines explaining a shutdown are exactly the
        // ones a process can exit out from under. relaunch.sh stops the old
        // instance on every deploy, which makes this the most-travelled exit in
        // the app.
        Permissions.flushLog()
    }

    // MARK: - Properties relocated from elsewhere in the file (App-lane P7,
    // 24 Aug), so their consuming code could move into its own file --
    // extensions cannot add stored properties, only the primary
    // declaration can, so every stored property in this class lives here
    // regardless of which file its own reader/writer ended up in.

    /// Whether the status item actually made it onto the bar. A dropped item's
    /// button window sits off-screen or nowhere; log only on change so the tick
    /// stays quiet.
    var menuBarWasPresent: Bool?

    /// One probe in flight, newest wins; the pending rows never cross an
    /// isolation boundary — they wait here for the probe's verdict.
    var arrivalProbeGeneration = 0
    var pendingArrival: (rows: [SessionRow], waiting: Int,
                                newlyWaiting: Bool)?

    /// The status-item menu, held here rather than assigned to the item: an
    /// assigned menu intercepts every click, and the primary click's job is the
    /// grid. Right-click pops this up.
    var statusMenu: NSMenu?

    /// The drill's own copy of the last measured rebuild cost — see
    /// `RebuildCost` in `AppDelegate+Menu.swift`, the type this stores.
    var lastRebuildCost = AppDelegate.RebuildCost()

}

import AVFoundation
func AVAuthorizationStatusIsUndetermined() -> Bool {
    AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
}

// Draw the app's icon and exit, before any of the app exists.
//
// A build step rather than a checked-in binary asset: the mark is code, so the
// icon is generated from the same path the menu bar draws, and the two can
// never drift. `scripts/bundle.sh` calls this and hands the .iconset to
// iconutil. Handled here, ahead of NSApplication, because this run is not a
// launch — nothing should register a hotkey or take the single-instance lock
// to write a PNG.
if let flag = CommandLine.arguments.firstIndex(of: "--write-iconset"),
   flag + 1 < CommandLine.arguments.count {
    let directory = CommandLine.arguments[flag + 1]
    do {
        try SiteMark.writeIconset(to: directory)
        print(directory)
        exit(0)
    } catch {
        FileHandle.standardError.write(
            Data("could not write iconset: \(error)\n".utf8))
        exit(1)
    }
}

// AppKit reads this stored delay in milliseconds, rather than the registration
// domain. Set the app's preference before creating views, preserving any explicit
// user preference. This does not change other applications' tooltip delays.
if UserDefaults.standard.object(forKey: "NSInitialToolTipDelay") == nil {
    UserDefaults.standard.set(200, forKey: "NSInitialToolTipDelay")
}

// Isolated UI regression: no application delegate, hotkey, microphone or ownership lock.
if CommandLine.arguments.contains("--selftest-capture-diagnostics") {
    _ = NSApplication.shared
    let probe = AppDelegate()
    let passed = probe.transcriptionNoSpeechDrill()
    Permissions.flushLog()
    print(passed ? "capture diagnostics UI: PASS" : "capture diagnostics UI: FAIL")
    exit(passed ? 0 : 1)
}

// Isolated search regression: a window and list, with no live app services.
if CommandLine.arguments.contains("--selftest-past-search") {
    let probeApplication = NSApplication.shared
    Task { @MainActor in
        let passed = await AgentSearchDrill.run()
        exit(passed ? 0 : 1)
    }
    probeApplication.run()
    exit(1)
}

// Isolated credits regression: the real checklist, with only fixture services.
if CommandLine.arguments.contains("--selftest-credits-onboarding") {
    let probeApplication = NSApplication.shared
    Task { @MainActor in
        let passed = await CreditsOnboardingDrill.run()
        exit(passed ? 0 : 1)
    }
    probeApplication.run()
    exit(1)
}

// Opt-in native account acceptance, isolated before normal app services start.
if CommandLine.arguments.contains("--selftest-saved-accounts-live") {
    let probeApplication = NSApplication.shared
    probeApplication.setActivationPolicy(.accessory)
    Task { @MainActor in
        let passed = await SavedAccountsLiveDrill.run()
        exit(passed ? 0 : 1)
    }
    probeApplication.run()
    exit(1)
}

// Opt-in clone acceptance: a real source, cloned through the menu's own
// action, isolated before normal app services start.
if CommandLine.arguments.contains("--selftest-clone-live") {
    let probeApplication = NSApplication.shared
    probeApplication.setActivationPolicy(.accessory)
    Task { @MainActor in
        let passed = await CloneLiveDrill.run()
        exit(passed ? 0 : 1)
    }
    probeApplication.run()
    exit(1)
}

// Opt-in start acceptance: each door that starts an agent's process, on a
// real agent made for it, isolated before normal app services start.
if CommandLine.arguments.contains("--selftest-refused-tap") {
    let probeApplication = NSApplication.shared
    probeApplication.setActivationPolicy(.accessory)
    Task { @MainActor in
        let passed = await RefusedTapDrill.run()
        exit(passed ? 0 : 1)
    }
    probeApplication.run()
    exit(1)
}

if CommandLine.arguments.contains("--selftest-start-live") {
    let probeApplication = NSApplication.shared
    probeApplication.setActivationPolicy(.accessory)
    Task { @MainActor in
        let passed = await StartLiveDrill.run()
        exit(passed ? 0 : 1)
    }
    probeApplication.run()
    exit(1)
}

// Account UI only: no delegate, microphone, rules repair or live-app ownership.
if CommandLine.arguments.contains("--selftest-saved-accounts") {
    let probeApplication = NSApplication.shared
    probeApplication.setActivationPolicy(.accessory)
    Task { @MainActor in
        let passed = await SavedAccountsDrill.run()
        print(passed ? "Saved accounts UI: PASS" : "Saved accounts UI: FAIL")
        exit(passed ? 0 : 1)
    }
    probeApplication.run()
    exit(1)
}

// Product choices lived in the production bundle's defaults before Dev had a
// separate identity. Import them before AppDelegate constructs views that read
// the voice, microphone, and collapsed-panel choices.
ProductDefaults.migrateLegacyProductionValues()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // LSUIElement at runtime too
app.run()
