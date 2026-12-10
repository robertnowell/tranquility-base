import Foundation

/// The four bands that decide which agents exist and what state each is in.
///
/// Moved out of `AppDelegate+Grid.swift` on 13 Sep (#381), before a fifth band
/// was added to it. The reason is a measurement rather than a preference:
/// `Sources/TranquilityApp` is 26,801 lines, 43% of the source, and
/// `Package.swift` declares exactly one test target, depending on
/// `TranquilityCore`. **The app layer has no unit tests and no target that
/// could hold one.** Adding a band to an untestable function in the
/// fastest-growing, least-tested half of the codebase makes the worst measured
/// trend worse.
///
/// Row assembly is not interface code. It decides which agents exist and what
/// state each is in, which is domain logic that happened to be written in the
/// view layer because that is where it was first needed. `Coordinator`'s own
/// header states the standard it belongs to: "Deliberately UI-free so it can be
/// driven from `tbase` and from tests exactly as the app drives it, the
/// integration path and the tested path are the same code."
///
/// **Parameters, not ownership** (ruled 13 Sep). Every one of the nine ways the
/// old function reached the world is an input here, and the app keeps the two
/// caches it owns (`lastSeenLive`, `delivering`) and hands them in. The
/// alternative, a stateful Core type owning the liveness-grace cache, is the
/// redesign `GridAssembler`'s own comment declined in August; it is a better
/// long-run shape and it would put a rewrite of liveness smoothing on the
/// critical path to a checkpoint, which is the wrong trade for a two-day task.
///
/// **No band logic changed in the move.** The bodies below are the previous
/// ones, comments included, with their inputs renamed from ambient reads to
/// parameters.
public extension GridAssembler {

    /// Everything the bands read, in one value so a call site cannot supply
    /// seven of nine and compile.
    struct RowInputs {
        /// Sessions with an unanswered turn. `Coordinator.waiting()`.
        public var waiting: [WaitingSession]
        /// Everything the store has ever seen, latestId DESC.
        public var known: [WaitingSession]
        /// Transcripts on disk, which outlive the process.
        public var discovered: [SessionDiscovery.Session]
        /// Already smoothed: see `smoothedLive`.
        public var liveById: [String: LiveSession]
        /// Whether the liveness witness answered at all this tick. False only
        /// when `ClaudeAgentsCLI.sessions()` returned nil (the registry could
        /// not be read); an EMPTY answer is true, and means nobody is home.
        /// Until 16 Sep the band below read "known" off `!liveById.isEmpty`,
        /// which cannot tell those apart, so an empty machine — every reboot —
        /// drew each remembered session green with no process behind it and
        /// offered no revive anywhere. Twice.
        public var livenessKnown: Bool
        public var boundaries: [String: SessionActivity.TurnBoundary]
        /// The user's own switch, both halves, read once per repaint.
        public var switchedOff: Set<String>
        public var switchedOn: Set<String>
        /// The first day of the lamp rule (`LampSwitch.since`). An agent that
        /// is in neither switch file is on when it last spoke on or after this
        /// moment, and off before it. Nil means no first day is recorded, and
        /// then only the switch files turn a lamp off.
        public var lampSince: Date?
        /// When each session's process was last seen idle while its file said
        /// a turn was open (`TurnWitness.load`). Read only for a session with
        /// no process to ask.
        public var seenIdle: [String: Date]
        /// Reads a transcript. A closure because it touches the filesystem, and
        /// a test that had to lay down real transcripts to assert a lamp would
        /// be testing the filesystem.
        public var evidence: (String, SessionActivity.TurnBoundary?) -> SessionActivity.Evidence?
        /// Fail-open, exactly as `SessionDiscovery.isHeadless` is: an
        /// unreadable path is somebody's session.
        public var isHeadless: (String?) -> Bool
        /// One conversation, one row: the ids Claude Code's left arrow has
        /// chained together.
        public var family: (String) -> [String]
        /// Whether a reply to this very turn is in flight. The app owns
        /// `DeliveryInFlight` and answers this.
        public var supersedesWaiting: (String, Int64) -> Bool
        /// Whether a delivery to this session is in flight at all, which is the
        /// OTHER question `DeliveryInFlight` answers and a different one.
        /// `supersedesWaiting` asks whether a reply supersedes a specific
        /// waiting turn; this asks whether anything is on its way, and it is
        /// what upgrades QUIET to blue in `lampAndReason`. The app's old
        /// wrapper supplied it on bands 2 and 3 and the extraction dropped it
        /// on the first pass, which would have changed a lamp.
        public var isInFlight: (String) -> Bool
        /// Callsigns minted for sessions that are no longer running.
        public var closedCallsigns: [String: String]
        /// Sessions with a finished turn in the store, from
        /// `QueueStore.sessionsWithARecordedTurn()`. Required rather than
        /// defaulted: a caller that forgets it routes every answered blue row
        /// to the door, which is the 21 Sep defect exactly.
        public var recordedTurns: Set<String>
        /// **The fifth band: agents that run somewhere else.**
        ///
        /// Passed in exactly like the other four rather than fetched here, and
        /// carrying no hint of how they are driven. There is one kind of thing,
        /// an agent; keystrokes into a terminal are this app's implementation
        /// choice, not a property of the agent, and location does not belong in
        /// the type system.
        public var remote: RemoteAgents

        /// What the poller last saw, in the shape the bands need.
        public struct RemoteAgents {
            public var agents: [AgentSession]
            /// The pending request per agent, for the few that have one.
            public var requests: [AgentSession.ID: PendingRequest]
            /// Which agents have something the user has not read. Comes from
            /// the stored event log, exactly like every local row's green lamp,
            /// rather than from the provider's own opinion.
            public var unread: Set<AgentSession.ID>
            /// Providers that could not be reached, by id, with the reason.
            public var unreachable: [String: String]

            /// Sessions with a turn in the store that HAS been heard and not
            /// dismissed: `.opened`, the state a local row has between hearing
            /// a turn and dismissing it, when a tap reads it again. Without
            /// this a heard remote row read as `.none`, "nothing to say", and
            /// its tap went to the door (Robert, 16 Sep 1:43 PM, on a green
            /// row he had already heard: "not opening the card").
            public var heard: Set<AgentSession.ID>
            public init(agents: [AgentSession] = [],
                        requests: [AgentSession.ID: PendingRequest] = [:],
                        unread: Set<AgentSession.ID> = [],
                        unreachable: [String: String] = [:],
                        heard: Set<AgentSession.ID> = []) {
                self.agents = agents
                self.requests = requests
                self.unread = unread
                self.unreachable = unreachable
                self.heard = heard
            }
        }

        public init(
            waiting: [WaitingSession], known: [WaitingSession],
            discovered: [SessionDiscovery.Session], liveById: [String: LiveSession],
            boundaries: [String: SessionActivity.TurnBoundary],
            switchedOff: Set<String>, switchedOn: Set<String>,
            evidence: @escaping (String, SessionActivity.TurnBoundary?)
                -> SessionActivity.Evidence?,
            isHeadless: @escaping (String?) -> Bool,
            family: @escaping (String) -> [String],
            supersedesWaiting: @escaping (String, Int64) -> Bool,
            isInFlight: @escaping (String) -> Bool,
            closedCallsigns: [String: String] = [:],
            recordedTurns: Set<String>,
            remote: RemoteAgents = RemoteAgents(),
            livenessKnown: Bool = true,
            lampSince: Date? = nil,
            seenIdle: [String: Date] = [:]
        ) {
            self.waiting = waiting
            self.known = known
            self.discovered = discovered
            self.liveById = liveById
            self.livenessKnown = livenessKnown
            self.boundaries = boundaries
            self.switchedOff = switchedOff
            self.switchedOn = switchedOn
            self.lampSince = lampSince
            self.seenIdle = seenIdle
            self.evidence = evidence
            self.isHeadless = isHeadless
            self.family = family
            self.supersedesWaiting = supersedesWaiting
            self.isInFlight = isInFlight
            self.closedCallsigns = closedCallsigns
            self.recordedTurns = recordedTurns
            self.remote = remote
        }
    }

    /// The rows, plus the two things the old function did on its way past that
    /// are writes rather than answers.
    ///
    /// Returned rather than performed, so this function has no side effects at
    /// all and a test can assert the writes without a filesystem. The app
    /// applies them.
    struct RowVerdict {
        public var rows: [SessionRow]
        /// Sessions whose filed lamp must be CLEARED, because a turn arrived
        /// while they were switched off. Cleared rather than merely overridden:
        /// the file should hold only sessions filed right now, or the row would
        /// quietly drop off the grid again as soon as the user read it.
        public var clearSwitches: [String]
        /// Which harness each live row is, recorded so the card can ask the
        /// same question the rows answered and get the same answer.
        public var harnessById: [String: String]
        /// Sessions whose process was seen idle on this read while their file
        /// said a turn was open, and for which that is not written down yet.
        /// The app records the moment (`TurnWitness.record`), so the fact
        /// outlives the process.
        public var sawIdle: [String] = []
    }

    /// The lamp a bucket draws. Three of them, and there is no fourth.
    ///
    /// One mapping, so a remote row and a local row cannot come to mean
    /// different things by the same colour. `.running` is deliberately absent:
    /// measured on 14 Sep, the quiet lamp was worn by 23 rows and every one of
    /// them was remote, which means this band invented a fourth lamp the local
    /// grid had never used. `.unlit` is absent too: since 30 Nov 2026 no band
    /// assigns it, because a row never shows whether a process exists.
    static func lamp(for bucket: AgentPresentation) -> Lamp {
        switch bucket {
        case .yours: return .ready
        case .working: return .working
        case .problem: return .fault
        }
    }

    /// The clause in the row's own column.
    ///
    /// An amber row spends it on why, like every other amber row on the panel.
    /// A provider that has gone silent says so, because a row that looks calm
    /// while nobody can reach it is the lie the poller exists to prevent.
    static func remoteAux(bucket: AgentPresentation, request: PendingRequest?,
                          silent: String?, id: AgentSession.ID) -> String {
        if let request, !request.asked.isEmpty { return request.asked }
        if silent != nil { return "cannot reach it" }
        switch bucket {
        case .problem: return "needs you"
        case .working: return "working"
        // Green says "your turn" by being green. The column spends itself on
        // the id, which is the thing you would otherwise be grepping for.
        case .yours: return SessionRow.shortId(id)
        }
    }

    /// The hover, which has room for the whole sentence the column could not
    /// hold, and for the provider's own reason when it is unreachable.
    static func remoteDetail(request: PendingRequest?, silent: String?,
                             agent: AgentSession) -> String? {
        if let silent { return "\(agent.provider) could not be reached: \(silent)" }
        guard let request else {
            return agent.repository.map { "\($0) · \(agent.provider)" } ?? agent.provider
        }
        // EVERY question, not just the first. A request can carry several and
        // answering needs all of them; the column shows one clause and this is
        // where the rest lives.
        return request.questions.map(\.asked).filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// Smooth a transient miss in the liveness probe.
    ///
    /// A session seen live within the grace window but absent from THIS read
    /// keeps its last-known entry rather than dropping straight to "closed".
    /// Refresh everything this read found, backfill the ones it briefly lost,
    /// then prune anything that has aged out, so a session actually gone still
    /// reads gone the moment the window lapses.
    ///
    /// Pure, and it returns the updated cache rather than mutating one: the app
    /// still owns the storage, which is what let this move without inventing a
    /// stateful Core type to carry it.
    static func smoothedLive(
        found: [LiveSession], remembered: [String: (session: LiveSession, at: Date)],
        now: Date, grace: TimeInterval,
        log: (String) -> Void = { _ in }
    ) -> (live: [String: LiveSession], remembered: [String: (session: LiveSession, at: Date)]) {
        var liveById: [String: LiveSession] = [:]
        for session in found {
            // `uniquingKeysWith` semantics by hand, because the collision is
            // worth a log line rather than a silent resolution. The latter
            // TRAPS on a duplicate key and `agents --json` genuinely returns
            // them: `claude --resume <id>` leaves the original process running
            // and adds a second live entry carrying the SAME sessionId. That
            // killed the app twice, 06 Aug 14:35 and 07 Aug 17:39, the second
            // crash landing eighteen seconds after a resume started.
            //
            // First-seen wins, matching the `first(where:)` lookups used on
            // every other path (Coordinator.dispatch among them), so one rule
            // governs everywhere rather than this view resolving collisions
            // differently from dispatch. WHICH duplicate is the right target is
            // a separate, open question, so the collision is logged rather than
            // silently settled.
            if let existing = liveById[session.sessionId] {
                log("agents: duplicate sessionId \(session.sessionId.prefix(8)) "
                    + "— pids \(existing.pid) and \(session.pid); keeping \(existing.pid)")
                continue
            }
            liveById[session.sessionId] = session
        }
        var cache = remembered
        for (id, session) in liveById { cache[id] = (session, now) }
        for (id, entry) in cache
        where liveById[id] == nil && now.timeIntervalSince(entry.at) < grace {
            liveById[id] = entry.session
        }
        cache = cache.filter { now.timeIntervalSince($0.value.at) < grace }
        return (liveById, cache)
    }

    /// The four bands, in order, and the rules that order them.
    static func rows(_ input: RowInputs) -> RowVerdict {
        let harnessById = input.liveById.reduce(into: [String: String]()) {
            $0[$1.key] = $1.value.harness
        }

        // **A provider owns its agents' rows.** (#459, 15 Sep 2026.)
        //
        // Driving a remote agent writes a record into the LOCAL store under
        // the agent's addressable id: a reply is a `waiting` turn, a sighting
        // is a `known` session. So the better an agent was integrated, the more
        // certainly a local band claimed its id first and drew a husk — no
        // harness, a terminal door onto a pane this Mac never opened, and an
        // unlit lamp because the liveness probe finds no local process, which
        // is correct and beside the point. Measured on the real panel: the one
        // crobot task drawn as `harness=nil door=terminal`, its tap opening a
        // tmux session that exited on arrival.
        //
        // The remote row is the true one — it has the provider's own title,
        // state, page and lamp — so the local bands skip any id a provider
        // owns, and band 5 draws it. `placed` is NOT pre-seeded with these:
        // band 5 itself checks `!placed.contains`, and seeding would make it
        // skip the very rows this exists to rescue.
        let providerOwned = Set(input.remote.agents.map(\.id))

        // BAND 1: sessions with an unanswered turn.
        //
        // **An unanswered turn keeps its lamp when the process ends** (ruling
        // 7, 30 Nov 2026). The turn is in the store, the card reads it from
        // the store, and a reply starts the process through the one start
        // function. Nothing the user does with this row needs a process to be
        // there already.
        //
        // This is the third rule the band has had. Until 14 Sep it kept every
        // row green and never asked about the process, and 201 of 223 green
        // rows had none: a green row that could not take a reply. From 14 Sep
        // it greyed those rows, and a restart of the Mac greyed the panel. The
        // rows are green again because the defect was never the colour. It
        // was that the reply had nowhere to land, and now it has.
        //
        // The process is still read for one thing: blue. Blue says the agent
        // works now, and only a process can. `absent` is the registry having
        // ANSWERED that nobody is there, never its silence (10 and 16 Sep).
        let livenessKnown = input.livenessKnown
        let discoveredById = Dictionary(
            input.discovered.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        // The harness of a session, with a process or without. The process
        // names it; with none, the scan does, and then the transcript's own
        // location. One answer for every band, so a row's harness does not
        // change when its process ends.
        func harness(of sessionId: String, transcriptPath: String?) -> String? {
            input.liveById[sessionId]?.harness ?? discoveredById[sessionId]?.harness
                ?? GridAssembler.harness(fromTranscript: transcriptPath)
        }
        var sawIdle: [String] = []
        var rows = input.waiting
            .filter { !providerOwned.contains($0.sessionId) }
            .map { (event: WaitingSession) -> SessionRow in
            let evidence = event.transcriptPath.flatMap {
                input.evidence($0, input.boundaries[event.sessionId])
            }
            // Blue here means "it is chewing on your last reply". A resumed
            // session is not: the turn the file describes died with the process
            // that wrote it. Green is the truth — you still owe it an answer,
            // and now nothing at all moves until you type one.
            let resumed = AgentRestart.resumed(
                startedAt: input.liveById[event.sessionId]?.startedAtDate,
                lastWord: AgentRestart.lastWord(
                    observedAt: evidence?.observedAt,
                    boundary: input.boundaries[event.sessionId]))
            // The process outranks the stored turn, on this band too (19 Aug).
            // A session locked at a dialog has not read your last reply and is
            // not about to: green would offer to read out something it said
            // before it was killed, while the only move that helps is in the
            // terminal.
            let blocked = GridAssembler.blockedOnYou(input.liveById[event.sessionId],
                                                     resumed: resumed)
            // The turn after the owed one: the file moved on (a reply typed
            // in the terminal) and that turn is open. With a process it is
            // blue. With none, or under a process that came up later, it is
            // a stopped turn, amber, by the same arbiter and in the same
            // words as every other band (ruling 4). It was green here under a
            // resumed process until 30 Nov 2026 ("you still owe it an
            // answer"). Amber says the same thing and says why.
            let live = input.liveById[event.sessionId]
            let rowHarness = harness(of: event.sessionId, transcriptPath: event.transcriptPath)
            let open = GridAssembler.verdict(
                for: evidence, sessionId: event.sessionId, live: live,
                boundary: input.boundaries[event.sessionId], isInFlight: false,
                harness: rowHarness, livenessKnown: livenessKnown,
                seenIdleAt: input.seenIdle[event.sessionId])
            let stopped = open.witness == .restart ? open : nil
            let fileWorking = evidence?.activity == .working && open.state == .working
            // Green says "you have not answered this". While a reply to this
            // very turn is in flight that is the most misleading thing the grid
            // can say — the cursor does not advance until the send confirms, so
            // the row goes on asking for the user seconds after they spoke to
            // it. A newer turn arriving still wins, and so does a terminal
            // reply: the transcript says working, so the row does too.
            return SessionRow(
                id: event.sessionId,
                name: GridAssembler.tabDisplayName(for: event,
                                                   live: input.liveById[event.sessionId]),
                // The id, not the callsign — ruled 12 Aug, and the same in
                // every band so a row means the same thing wherever it sits. A
                // blocked row spends the column on its reason, like every other
                // amber row on the panel.
                aux: blocked?.reason ?? stopped?.because ?? SessionRow.shortId(event.sessionId),
                lamp: blocked?.lamp ?? stopped?.lamp
                    ?? (!resumed
                        && (fileWorking
                            || input.supersedesWaiting(event.sessionId, event.latestId))
                        ? .working : .ready),
                // This band is the only one with a real read state: these rows
                // HAVE a waiting turn. Everywhere else the answer is `.none`,
                // which rests at the same intensity as `.opened` (16 Aug) — an
                // idle session is not asking for you either.
                read: event.heard ? .opened : .unread,
                // The hover carries the whole sentence, as it does on every
                // other amber row — the column can only hold a clause.
                detail: blocked?.detail ?? stopped?.detail,
                harness: rowHarness,
                // True by construction here (a waiting turn IS a Stop), and
                // stated from the same set as every other band so the
                // routing fact never depends on which band drew the row.
                hasRecordedTurn: input.recordedTurns.contains(event.sessionId),
                // The timestamp of the transcript entry the verdict rests on,
                // and otherwise when the turn arrived at the hook. NEVER the
                // file's mtime: it moves for reasons that are not the
                // conversation (15 Sep: Remote Control's `bridge-session`
                // lines put a sixteen-hour-old green row second on the panel).
                lastActivity: evidence?.observedAt
                    ?? Date(timeIntervalSince1970: Double(event.createdAtMs) / 1000),
                // The fault of a blocked row, from the same rule and in the
                // same words as bands 2, 3 and 4. This band gave a blocked
                // row no fault until 10 Dec 2026. An agent at one prompt
                // moves between this band and band 2 each time a turn of it
                // is heard, so the fault left the row and came back, and
                // `FaultWatch` filed one wait six times in five minutes
                // (issue 828).
                fault: (blocked.map {
                    Verdict(state: .blocked, witness: .process,
                            because: $0.reason, detail: $0.detail)
                } ?? stopped).flatMap(GridAssembler.amber(verdict:)))
        }

        // BAND 2: sessions the store knows, with nothing waiting.
        //
        // Walked via `known`, already latestId DESC, so the band is
        // recency-ordered like the one above it, never Dictionary.values hash
        // order, which reshuffled between refreshes.
        //
        // **A process is not the entry ticket any more** (ruling 7, 30 Nov
        // 2026). This band took only live sessions, so the row of an agent
        // was built here while its process ran and in band 4 after it ended:
        // two routes, two sets of inputs, and a restart of the Mac moved every
        // row from one to the other. A session is drawn here when it has a
        // process OR its lamp is on, and it is the same row either way.
        // What is left for band 4 is what the store never saw, and the agents
        // whose lamp is off.
        // Seeded from the DRAWN waiting rows, not the raw input: a
        // provider-owned id was filtered out of band 1 above, and if it stayed
        // in `placed` band 5 would skip the real remote row as already placed —
        // which is the exact husk this fix removes, reappearing one band later.
        var placed = Set(input.waiting.map(\.sessionId)
            .filter { !providerOwned.contains($0) })
        // The lamp of a stored session with no process. The switch says so
        // outright, or the agent spoke since the first day.
        func lampIsOn(_ stored: WaitingSession) -> Bool {
            let storedAt = Date(timeIntervalSince1970: Double(stored.createdAtMs) / 1000)
            return !input.switchedOff.contains(stored.sessionId)
                && (input.switchedOn.contains(stored.sessionId)
                    || (input.lampSince.map { storedAt >= $0 } ?? false))
        }
        // One conversation, one row (ruled 10 Sep), for this band as for
        // band 4. A session that Claude Code continued under a new id is the
        // same agent. While this band took only sessions with a process, the
        // half with no process was never drawn here, so the rule was not
        // needed. With the lamp as the entry ticket (ruling 7), two stored
        // halves that are both lit each drew a row.
        //
        // A half with no process gives way to a member of its family that has
        // a row or a process, and to a later half that this band will draw.
        // The later half is the one that carries the conversation, so the row
        // is the same whichever half the store lists first.
        let knownById = Dictionary(
            input.known.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        func givesWayToItsFamily(_ stored: WaitingSession) -> Bool {
            let family = input.family(stored.sessionId)
            guard family.count > 1, let at = family.firstIndex(of: stored.sessionId) else {
                return false
            }
            if family.contains(where: {
                $0 != stored.sessionId && (placed.contains($0) || input.liveById[$0] != nil)
            }) { return true }
            return family[(at + 1)...].contains { later in
                guard let other = knownById[later], !providerOwned.contains(later),
                      lampIsOn(other), !input.isHeadless(other.transcriptPath),
                      let path = other.transcriptPath
                else { return false }
                return input.evidence(path, input.boundaries[later]) != nil
            }
        }
        for stored in input.known
        where !placed.contains(stored.sessionId) && !providerOwned.contains(stored.sessionId) {
            let live = input.liveById[stored.sessionId]
            let storedAt = Date(timeIntervalSince1970: Double(stored.createdAtMs) / 1000)
            if live == nil {
                // No process: only an agent whose lamp is on, and only one
                // row for its conversation.
                guard lampIsOn(stored), !givesWayToItsFamily(stored) else { continue }
            }
            // Ruled 12 Aug: headless is headless whether it is running or not.
            // Liveness used to hide these by accident — a cron job is gone
            // before anyone looks — but a LONG one is live and got a row, and
            // then vanished on exit instead of joining the closed band. One
            // rule across all four bands now, and it is the same fail-open
            // predicate the announcer uses.
            guard !input.isHeadless(stored.transcriptPath) else { continue }
            let evidence = stored.transcriptPath.flatMap {
                input.evidence($0, input.boundaries[stored.sessionId])
            }
            // No process and no readable transcript is not an agent: there
            // is nothing to read and nothing to start.
            guard live != nil || evidence != nil else { continue }
            placed.insert(stored.sessionId)
            let harness = harness(of: stored.sessionId, transcriptPath: stored.transcriptPath)
            let storedLamp = GridAssembler.verdict(
                for: evidence, sessionId: stored.sessionId, live: live,
                boundary: input.boundaries[stored.sessionId],
                isInFlight: input.isInFlight(stored.sessionId),
                harness: harness, livenessKnown: livenessKnown,
                seenIdleAt: input.seenIdle[stored.sessionId])
            if GridAssembler.sawTheTurnOver(
                evidence: evidence, live: live, boundary: input.boundaries[stored.sessionId],
                seenIdleAt: input.seenIdle[stored.sessionId]) {
                sawIdle.append(stored.sessionId)
            }
            rows.append(SessionRow(
                id: stored.sessionId,
                name: GridAssembler.tabDisplayName(for: stored, live: live),
                aux: storedLamp.because ?? SessionRow.shortId(stored.sessionId),
                lamp: storedLamp.lamp,
                detail: storedLamp.detail ?? GridAssembler.harnessNote(harness),
                harness: harness,
                // The band an answered session lands in: its turn is no
                // longer waiting, but it was spoken and the card can read it.
                hasRecordedTurn: input.recordedTurns.contains(stored.sessionId),
                // The conversation's clock, then the hook's; never the file's.
                lastActivity: evidence?.observedAt ?? storedAt,
                fault: GridAssembler.amber(verdict: storedLamp)))
        }

        // BAND 3: live sessions with no stored events yet. Nothing to rank them
        // by, so they close the live half of the grid.
        for live in input.liveById.values
        where !placed.contains(live.sessionId) && !providerOwned.contains(live.sessionId) {
            // The scan's own path first: it is the file band 4 will read once
            // the process has ended, and for Codex the derived path below is
            // not a rollout at all.
            let path = discoveredById[live.sessionId]?.transcriptPath ?? live.cwd.map {
                TranscriptTitles.defaultPath(cwd: $0, sessionId: live.sessionId)
            }
            // A session with no stored events has no recorded transcript path,
            // so this is the one band that has to derive one. `defaultPath`
            // rebuilds it from the two fields the agents API supplies, and an
            // unreadable path fails open exactly like everywhere else.
            guard !input.isHeadless(path) else { continue }
            placed.insert(live.sessionId)
            let evidence = path.flatMap { input.evidence($0, input.boundaries[live.sessionId]) }
            let liveLamp = GridAssembler.verdict(
                for: evidence, sessionId: live.sessionId, live: live,
                boundary: input.boundaries[live.sessionId],
                isInFlight: input.isInFlight(live.sessionId),
                seenIdleAt: input.seenIdle[live.sessionId])
            if GridAssembler.sawTheTurnOver(
                evidence: evidence, live: live, boundary: input.boundaries[live.sessionId],
                seenIdleAt: input.seenIdle[live.sessionId]) {
                sawIdle.append(live.sessionId)
            }
            // The same row band 4 draws for this transcript once its process
            // has ended (ruling 7): the scan's title, and the conversation's
            // clock before the process's.
            let onDisk = discoveredById[live.sessionId]
            rows.append(SessionRow(
                id: live.sessionId,
                name: onDisk.map {
                    GridAssembler.tabDisplayName(
                        discovered: $0.title ?? live.name, sessionId: live.sessionId,
                        callsign: input.closedCallsigns[live.sessionId], cwd: $0.cwd)
                } ?? GridAssembler.tabDisplayName(live: live, callsign: nil),
                aux: liveLamp.because ?? SessionRow.shortId(live.sessionId),
                lamp: liveLamp.lamp,
                detail: liveLamp.detail ?? GridAssembler.harnessNote(live.harness),
                harness: live.harness,
                hasRecordedTurn: input.recordedTurns.contains(live.sessionId),
                // The conversation's clock, then the scan's, then the process
                // start; never the file's.
                lastActivity: evidence?.observedAt ?? onDisk?.lastActivityAt
                    ?? live.startedAtDate,
                fault: GridAssembler.amber(verdict: liveLamp)))
        }

        // BAND 4: the transcripts on disk that no band above drew (ruled 11
        // Aug). They have no process and the store either never saw them or
        // holds them with the lamp off.
        //
        // Deliberately ADDITIVE rather than a replacement of the bands above.
        // Those already agree with the store and with the announcer;
        // rebuilding them from disk would give the same rows by a second
        // route, and two routes to one answer is how they start disagreeing.
        //
        // The lamp comes from the transcript, by the same arbiter as every
        // other row (ruling 7). It was `.unlit` for all of them until 30 Nov
        // 2026, which is how a restart of the Mac greyed the panel.
        for found in input.discovered
        where !placed.contains(found.sessionId) && found.liveness != .live
              && !providerOwned.contains(found.sessionId) {
            placed.insert(found.sessionId)
            // One conversation, one row (ruled 10 Sep). A session Claude Code
            // continued under a new id (the left arrow does this) is the same
            // agent; when any other member of its family already has a row,
            // this transcript is that agent's earlier or later half, not a
            // second agent with the same name.
            if input.family(found.sessionId)
                .contains(where: { $0 != found.sessionId && placed.contains($0) }) {
                continue
            }
            // The transcript read now, as the bands above read it, so the
            // row is the one they drew while the process lived. The scan's
            // own reading stands in when the file cannot be read.
            let evidence = input.evidence(found.transcriptPath, input.boundaries[found.sessionId])
                ?? found.activity.map {
                    SessionActivity.Evidence(activity: $0, observedAt: found.lastActivityAt,
                                             modifiedAt: nil)
                }
            let foundLamp = GridAssembler.verdict(
                for: evidence, sessionId: found.sessionId, live: nil,
                boundary: input.boundaries[found.sessionId],
                isInFlight: input.isInFlight(found.sessionId),
                harness: found.harness, livenessKnown: livenessKnown,
                seenIdleAt: input.seenIdle[found.sessionId])
            rows.append(SessionRow(
                id: found.sessionId,
                name: GridAssembler.tabDisplayName(
                    discovered: found.title, sessionId: found.sessionId,
                    callsign: input.closedCallsigns[found.sessionId], cwd: found.cwd),
                // Same precedence as the bands above: a session that stopped
                // on an error says why, and otherwise the column carries the id.
                // The verdict's own words and no others: the scan's reading of
                // the file is one of its witnesses, already weighed.
                aux: foundLamp.because ?? SessionRow.shortId(found.sessionId),
                lamp: foundLamp.lamp,
                // The harness names itself in the hover when it is not the
                // default one, matching this app's rule that explanatory text
                // lives in a tooltip rather than inline. Codex used to get a
                // whole second band for this line.
                detail: foundLamp.detail ?? GridAssembler.harnessNote(found.harness),
                harness: found.harness,
                hasRecordedTurn: input.recordedTurns.contains(found.sessionId),
                lastActivity: evidence?.observedAt ?? found.lastActivityAt,
                fault: GridAssembler.amber(verdict: foundLamp)))
        }

        // BAND 5: agents running somewhere else.
        //
        // Placed after the local bands and before the switch, so a remote row
        // is subject to every rule the others are: the user's filed lamp, the
        // quiet-rows-last ordering, all of it. That is the whole claim of this
        // issue, and the placement is the proof: there is no branch below this
        // point that asks whether a row is remote.
        //
        // `lampAndReason` is NOT called here, deliberately. It reads a
        // transcript and a process witness, and a remote agent has neither; its
        // provider states what it is doing, first-hand, which is better
        // evidence than either. `AgentPresentation` is the equivalent rule and
        // it was written for exactly this.
        for agent in input.remote.agents where !placed.contains(agent.id) {
            placed.insert(agent.id)
            let request = input.remote.requests[agent.id]
            let bucket = AgentPresentation.bucket(
                state: agent.state, hasPendingRequest: request != nil)
            // Read-state is carried alongside the lamp, never inside it. A
            // pending request stays unread until it is answered: the tap has
            // to bring the decision back however many times you heard it,
            // and the door is for a row with nothing left to decide.
            let unread = input.remote.unread.contains(agent.id) || request != nil
            let read: ReadState = unread ? .unread
                : (input.remote.heard.contains(agent.id) ? .opened : .none)
            let silent = input.remote.unreachable[agent.provider]
            rows.append(SessionRow(
                id: agent.id,
                // The provider's own title, then the repository, then the id.
                // Same precedence as every other band: the harness's own name
                // for a thing beats anything this app can derive.
                name: GridAssembler.givenName(agent.id) ?? SessionRow.displayName(
                    liveName: agent.title.isEmpty ? nil : agent.title,
                    callsign: agent.repository,
                    fallback: SessionRow.shortId(agent.id)),
                aux: Self.remoteAux(bucket: bucket, request: request, silent: silent,
                                    id: agent.id),
                lamp: Self.lamp(for: bucket),
                read: read,
                detail: Self.remoteDetail(request: request, silent: silent, agent: agent),
                harness: agent.provider,
                // The provider said where this agent lives, or said it lives
                // nowhere you can open. Either way the row carries the answer
                // and nothing downstream asks what kind of agent it is.
                door: agent.door,
                // The spool wrote this agent's turns into the same store, so
                // the same fact answers for a remote row as for a local one.
                hasRecordedTurn: input.recordedTurns.contains(agent.id),
                // The provider's own answer, which is the whole point: this
                // band is enumerated last, so without a timestamp it could
                // never join the order however recently the agent spoke.
                lastActivity: agent.updatedAt))
        }

        // The user's own switch, applied last and to every band at once.
        //
        // **The switch is the only thing that turns a lamp off** (ruling 7,
        // 30 Nov 2026). Not the end of a process, and not age: both did until
        // that day, through `.unlit` and through `SessionRow.openFor`.
        //
        // Derived on every repaint rather than stored on the row, so a session
        // that starts waiting stops being filed the moment it does — see
        // `LampSwitch.isOff`, where that exception is the whole policy.
        //
        // An agent in neither switch file is on when it last spoke on or after
        // the first day (`lampSince`), and off before it. That is what keeps
        // every transcript of the last year from lighting up on the day age
        // stopped turning lamps off: the lamps lit on that day were written to
        // the on file, and the rest start off.
        //
        // "Waiting" is a turn that asks for the user: a row of band 1, or a
        // remote row, wearing green. Not every green row, since a quiet agent
        // is green too now and must stay off when the user filed it.
        let asking = Set(input.waiting.map(\.sessionId))
            .union(input.remote.agents.map(\.id))
        var clear: [String] = []
        rows = rows.map { row in
            let waiting = row.lamp == .ready && asking.contains(row.id)
            if input.switchedOff.contains(row.id) {
                guard LampSwitch.isOff(row.id, waiting: waiting,
                                       switchedOff: input.switchedOff)
                else { clear.append(row.id); return row }
                return row.switchedOffCopy()
            }
            // An owed turn from before the first day is off too: on 14 Sep
            // 201 rows held one with no process, and they must not all turn
            // green on the day the rule changes. A turn that arrives after
            // the first day is newer than it, and is on by the same test.
            guard !input.switchedOn.contains(row.id),
                  let since = input.lampSince, let spoke = row.lastActivity,
                  spoke < since
            else { return row }
            return row.switchedOffCopy()
        }

        // Last, and after every band has been appended: a session that is
        // merely alive drops below the ones doing something, without disturbing
        // the recency order the bands above spent this whole function
        // establishing.
        return RowVerdict(rows: SessionRow.quietRowsLast(rows),
                          clearSwitches: clear, harnessById: harnessById, sawIdle: sawIdle)
    }
}
