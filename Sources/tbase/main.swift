import AVFoundation
import Foundation
import TranquilityCore

// tbase — inspect and exercise the voice-dispatch queue from the terminal.
// Step 1 of the build exists to prove the capture leg without any UI at all.

func usage() -> Never {
    print("""
    tbase — Tranquility Base queue inspector

      tbase status [--json]     counts by status, plus spool depth
      tbase targets [--json]    live sessions, with goal and waiting state under --json
      tbase brief <id> --json   a session's latest brief and its ladder (the manager's read)
      tbase drain               move spooled hook events into the queue
      tbase events [status]     list events (optionally filtered)
      tbase utterances [status] list utterances
      tbase reconcile           run the boot reconciliation sweep
      tbase reap [hours]        delete audio for confirmed/discarded rows (default 72h)
      tbase install-hooks       merge the hooks into ~/.claude/settings.json (backup kept)
      tbase install-skills      link skills/ into every harness and put hq on PATH
      tbase hook-config         print the settings.json snippet to install the hook
      tbase paths               show where everything lives
      tbase hooks               which hooks are wired, broken, or missing\n  tbase approve-hooks       answer a hooks-review prompt, once
      tbase forks               transcripts whose history a resume can no longer reach
      tbase voices              installed free voices, and what is a download away
      tbase secrets             which credentials are readable, and from where
      tbase check-keys          ask each provider whether its stored key works
      tbase discover [days] [n] every session in the window, awake or not,
                                with what would bring each dead one back —
                                Claude Code, then a Codex table underneath
      tbase agent-command [cmd] how new AND revived sessions are launched
      tbase revive <id> [--dry-run]
                                bring a dead session back, same path as the panel;
                                falls back to Codex (attemptCodexResume) if the id
                                isn't a Claude Code session
      tbase end <id|prefix|name>
                                end a live session, same path as the grid's
                                right-click: SIGTERM to its process group, and
                                SIGKILL only if it has to. Never touches the tab
      tbase locate <id|prefix>  where the ledger says an agent is, verified now:
                                here (pane, pid), elsewhere, unhosted, gone, or
                                unknown. The answer every send and end reads
      tbase cursors             how far you have got with each session
      tbase calls [n]           full input and output of the last n model calls
      tbase dogfood [days]      WS-E counters summary (default 7 days)
      tbase dogfood record <kind> [note...]
                                append a dogfood event by hand (e.g. attribution_error)
      tbase transcribe <wav> [--apple-only|--openai-only|--assemblyai-only]
                                run the file-based recovery chain, optionally
                                pinned to one rung so it can be probed alone
      tbase transcribe-stream <wav> [--chunk-ms N] [--model NAME]
                                replay a saved recording through the AssemblyAI
                                streaming provider in pseudo-realtime; --chunk-ms
                                replays a capture stack's real feed cadence
                                (the AUHAL render callback delivers ~10)

    interruption gate:
      tbase gate                what the interrupt gate would decide right now
      tbase gate-watch [secs]   log-only observation; suppresses nothing

    dispatch:
      tbase targets                       live sessions, with tty and enrolment
      tbase enroll <sessionId>            allow dispatch into a session
                                      (normally unnecessary — the panel asks once)
      tbase enroll --cwd <prefix>         allow dispatch into any session under a path
      tbase enrolment                     show the allowlist
      tbase send <sessionId> <text...>    dispatch into a real session (enrolled only)
    """)
    exit(1)
}

/// SplitMix64: a seeded generator so `replay-log --seed` picks the same
/// turns twice, which is what makes two replays comparable.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// One historical summariser call, read back from the model-call log.
struct LoggedCall {
    let at: String
    let user: String
    let system: String
    let response: String
    /// The Anthropic response body's text content, joined, as `brief(for:)`
    /// itself extracts it.
    var responseText: String {
        guard let json = try? JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else { return "" }
        return content.filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { usage() }

func ms(_ v: Int64?) -> String {
    guard let v else { return "—" }
    let d = Date(timeIntervalSince1970: Double(v) / 1000)
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm:ss"
    return f.string(from: d)
}

func truncate(_ s: String?, _ n: Int) -> String {
    guard let s, !s.isEmpty else { return "—" }
    let flat = s.replacingOccurrences(of: "\n", with: " ")
    return flat.count <= n ? flat : String(flat.prefix(n - 1)) + "…"
}

/// Left-pad to a fixed column width.
///
/// Deliberately not `String(format:)` with `(s as NSString).utf8String` — that
/// hands `printf` a pointer to a temporary that is already deallocated, which
/// segfaults intermittently depending on the string.
func pad(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

/// Print a dispatch result and exit with a code that scripts can branch on.
func report(_ outcome: DispatchOutcome) -> Never {
    switch outcome {
    case .queued:
        print("queued: typed into a session that is mid-turn; it sends when that turn ends")
        exit(0)
    case .confirmed(let ms):
        print("confirmed — text landed and was read back in \(ms)ms")
        exit(0)
    case .deferred(let readiness):
        print("deferred — \(readiness). Nothing was injected; the reply stays queued.")
        exit(3)
    case .failed(.verificationTimedOut):
        print("""
        AMBIGUOUS — keystrokes were sent but the text never appeared in the transcript.
        It may or may not have landed. Deliberately NOT retried: a duplicate injection
        into a live session is worse than a dropped one. Check the tab.
        """)
        exit(4)
    case .failed(let failure):
        print("failed — \(failure)")
        exit(5)
    }
}

do {
    let store = try QueueStore()
    let drainer = SpoolDrainer(store: store)

    switch command {
    case "migrate-secrets":
        let moved = try Secrets.migrateFromKeychain()
        print(moved.isEmpty
            ? "nothing left in the keychain to move"
            : "moved to \(Secrets.fileURL.path): \(moved.map(\.rawValue).joined(separator: ", "))")

    case "paths":
        print("support   \(QueueStore.supportDirectory.path)")
        print("database  \(QueueStore.databaseURL.path)")
        print("audio     \(QueueStore.audioDirectory.path)")
        print("spool     \(QueueStore.supportDirectory.appendingPathComponent("spool.jsonl").path)")

    case "status" where args.contains("--json"):
        // The manager's read door. Shape is `ManagerJSON.Status`, tested in Core.
        //
        // Live sessions only. Same probe `targets` uses, so the two doors agree
        // about who exists -- they disagreed on 28 Sep and the manager believed
        // the wrong one.
        let liveNow = Set(((ClaudeAgentsCLI().sessions() ?? [])
            + FileSessionOwnershipStore.shared.liveNonRegistrySessions()).map(\.sessionId))
        print(ManagerJSON.encode(try ManagerJSON.status(store: store, live: liveNow)))

    case "brief":
        // `tbase brief <id|prefix> --json`: the latest brief and its ladder for one
        // session, no model call. The manager reads rungs from here and hands them
        // to the app to speak in the session's own voice.
        guard args.count > 1 else { usage() }
        let wanted = args[1]
        let resolved = try store.sessionId(matching: wanted) ?? wanted
        guard let brief = try ManagerJSON.brief(store: store, sessionId: resolved) else {
            print(args.contains("--json") ? "null" : "no brief stored for \(wanted)")
            exit(2)
        }
        print(ManagerJSON.encode(brief))

    case "status":
        let spool = QueueStore.supportDirectory.appendingPathComponent("spool.jsonl")
        let spoolLines = (try? String(contentsOf: spool, encoding: .utf8))?
            .split(separator: "\n").count ?? 0
        print("spool pending   \(spoolLines)")
        let open = try store.waitingSessions()
        print("waiting         \(open.count) on you"
            + " (\(open.filter { !$0.heard }.count) unannounced)")
        print("events total    \(try store.events(limit: 100_000).count)")
        print("")
        print("waiting sessions:")
        for w in try store.waitingSessions() {
            print("  \(pad(truncate(w.projectLabel, 22), 22)) event \(w.latestId)")
        }
        let utts = try store.utterances(limit: 10_000)
        if !utts.isEmpty {
            print("")
            print("utterances by status:")
            for s in UtteranceStatus.allCases {
                let n = utts.filter { $0.status == s }.count
                if n > 0 { print("  \(pad(s.rawValue, 22)) \(n)") }
            }
        }

    case "discover":
        // Read-only. Every session on this machine inside the window, awake or
        // not, because an agent does not stop existing when its process ends.
        // Nothing here writes to the store or speaks.
        let days = args.count > 1 ? Double(args[1]) ?? 7 : 7
        let limit = args.count > 2 ? Int(args[2]) ?? SessionDiscovery.defaultLimit
                                   : SessionDiscovery.defaultLimit
        let started = Date()
        let found = SessionDiscovery.discover(window: days * 86_400, limit: limit)
        let elapsed = Date().timeIntervalSince(started)

        let candidates = found.scanned
        print("window \(Int(days))d · \(found.sessions.count) interactive of \(candidates) "
            + "transcripts (\(found.headless) headless, \(found.unclassifiable) unclassifiable)"
            + (found.beyondLimit > 0 ? " · \(found.beyondLimit) past the cap" : ""))
        if found.livenessUnavailable {
            print("LIVENESS PROBE FAILED — every row reads unknown and none offers a resume")
        }
        print("")
        print("\(pad("STATE", 9))\(pad("LAMP", 9))\(pad("ANSWERED", 10))"
            + "\(pad("AGE", 8))\(pad("SESSION", 10))\(pad("TITLE", 34))CWD")
        for s in found.sessions {
            let lamp: String
            switch s.activity {
            case .working: lamp = "working"
            case .blocked: lamp = "STOPPED"
            case .stalled: lamp = "SILENT"
            case .idle, nil: lamp = "idle"
            }
            let age = Date().timeIntervalSince(s.lastActivityAt)
            let ageText = age < 3600 ? "\(Int(age / 60))m"
                        : age < 86_400 ? "\(Int(age / 3600))h" : "\(Int(age / 86_400))d"
            let state = s.revivable ? "gone ↺" : s.liveness.rawValue
            print("\(pad(state, 9))\(pad(lamp, 9))\(pad(s.answered ? "yes" : "no", 10))"
                + "\(pad(ageText, 8))\(pad(String(s.sessionId.prefix(8)), 10))"
                + "\(pad(truncate(s.title, 32), 34))\(truncate(s.cwd, 40))")
        }

        // The gate, printed rather than asserted: for sessions the app has been
        // watching all along, does the disk-derived `answered` agree with the
        // store's own waiting set?
        //
        // Reworded 12 Aug for the one-list model: `waiting()` now means ON YOU
        // (latest Stop, live, not dismissed) and carries `heard` as a separate
        // bit, so "on the list" no longer implies "unheard". `answered` is a
        // third thing again — whether you TYPED at it, read from the transcript.
        //
        // Only one combination is a conflict: the list says a turn is on you
        // while the disk says you already answered it in the terminal. That is
        // the case the one-list change handles by consulting SessionActivity
        // for the lamp; this is an independent read of the same truth from the
        // other side, which is exactly what a gate is for.
        let onYou = try store.waitingSessions(limit: 500)
        let waitingIds = Set(onYou.map(\.sessionId))
        let unheardIds = Set(onYou.filter { !$0.heard }.map(\.sessionId))
        let knownIds = Set(try store.allKnownSessions(limit: 1000).map(\.sessionId))
        let overlap = found.sessions.filter { knownIds.contains($0.sessionId) }
        func count(waiting: Bool, answered: Bool) -> Int {
            overlap.filter { waitingIds.contains($0.sessionId) == waiting && $0.answered == answered }
                .count
        }
        let conflicts = overlap.filter { waitingIds.contains($0.sessionId) && $0.answered }
        print("")
        print("revivable       \(found.sessions.filter(\.revivable).count)")
        print("known to store  \(overlap.count) of \(found.sessions.count)")
        print("")
        print("  on you + unanswered    \(count(waiting: true, answered: false))   agree: the row is right")
        print("  on you + ANSWERED      \(conflicts.count)   CONFLICT: on you for a turn you answered")
        print("  off list + unanswered  \(count(waiting: false, answered: false))   dismissed or gone, never replied to")
        print("  off list + answered    \(count(waiting: false, answered: true))   retired both ways")
        print("  of the on-you rows, "
            + "\(overlap.filter { unheardIds.contains($0.sessionId) }.count) still unannounced")
        for s in conflicts.prefix(10) {
            print("    \(s.sessionId.prefix(8))  \(truncate(s.title, 48))")
        }
        print("")
        print(String(format: "scanned in %.2fs", elapsed))

        // Codex's own half — a separate table, not merged into the one above:
        // `discoverCodex` never joins a store (no waiting/known/enrolled
        // concepts exist for Codex yet) and never guesses liveness (the
        // settled design, 2026-08-22-tb-codex-hand-started-adoption) — every
        // row prints `idle`, whether it is actually running somewhere or
        // genuinely gone, on purpose. `tbase revive` is how you find out.
        // One walk covers both archives now, so the Codex table is a filter
        // over the same Result rather than a second scan of its own.
        let everything = SessionDiscovery.discover(window: days * 86_400, limit: limit)
        let codexSessions = everything.sessions.filter { $0.harness == CodexAdapter().id }
        if !codexSessions.isEmpty {
            print("")
            print("codex: \(codexSessions.count) session(s)")
            print("")
            print("\(pad("STATE", 9))\(pad("ANSWERED", 10))\(pad("AGE", 8))"
                + "\(pad("SESSION", 10))CWD")
            for s in codexSessions {
                let age = Date().timeIntervalSince(s.lastActivityAt)
                let ageText = age < 3600 ? "\(Int(age / 60))m"
                            : age < 86_400 ? "\(Int(age / 3600))h" : "\(Int(age / 86_400))d"
                let state = s.revivable ? "idle ↺" : "gone"
                print("\(pad(state, 9))\(pad(s.answered ? "yes" : "no", 10))"
                    + "\(pad(ageText, 8))\(pad(String(s.sessionId.prefix(8)), 10))"
                    + "\(truncate(s.cwd, 60))")
            }
        }

    case "lamps":
        // The audit Robert asked for on 18 Aug: "every 30 seconds or so we
        // should be auditing and getting clarity on the current state of all
        // of our agents." The panel already recomputes every 5s — being stale
        // was never the failure. Being CONFIDENTLY WRONG was: a lamp read blue
        // for a session that had finished two hours earlier, and no amount of
        // recomputing fixes a verdict dated by the wrong clock.
        //
        // So this prints both clocks side by side. EVIDENCE is the timestamp of
        // the transcript entry the verdict was read from; FILE is the mtime.
        // They diverge constantly and harmlessly — Claude Code writes
        // snapshots, titles, bridge rows and pr-links to a finished session's
        // transcript for days. The bug was reading FILE as the age of the
        // verdict. The gate at the bottom is the tripwire, and it must stay 0.
        //
        // Runs the SHIPPING classifier (SessionActivity.evidence), never a
        // second implementation of it — an audit that reimplements the thing it
        // audits only ever measures itself.
        let lampDays = args.count > 1 ? Double(args[1]) ?? 2 : 2
        let lampFound = SessionDiscovery.discover(window: lampDays * 86_400,
                                                  limit: SessionDiscovery.defaultLimit)
        let lampBoundaries = (try? store.latestTurnBoundaries()) ?? [:]
        let lampNow = Date()
        func ageText(_ seconds: TimeInterval?) -> String {
            guard let seconds else { return "—" }
            let s = abs(seconds)
            let sign = seconds < 0 ? "-" : ""
            if s < 90 { return "\(sign)\(Int(s))s" }
            if s < 5400 { return "\(sign)\(Int(s / 60))m" }
            if s < 172_800 { return "\(sign)\(Int(s / 3600))h" }
            return "\(sign)\(Int(s / 86_400))d"
        }
        print("window \(Int(lampDays))d · \(lampFound.sessions.count) sessions · "
            + "stalled-at \(Int(SessionActivity.stalled / 60))m")
        print("")
        print("\(pad("LAMP", 9))\(pad("EVIDENCE", 10))\(pad("FILE", 8))\(pad("DRIFT", 8))"
            + "\(pad("SESSION", 10))TITLE")
        var litByFile = 0, drifted = 0
        var drifts: [TimeInterval] = []
        for s in lampFound.sessions {
            guard let e = SessionActivity.evidence(transcriptPath: s.transcriptPath,
                                                   boundary: lampBoundaries[s.sessionId],
                                                   now: lampNow) else { continue }
            let lamp: String
            switch e.activity {
            case .working: lamp = "working"
            case .blocked: lamp = "STOPPED"
            case .stalled: lamp = "SILENT"
            case .idle: lamp = "idle"
            }
            let evidenceAge = e.observedAt.map { lampNow.timeIntervalSince($0) }
            let fileAge = e.modifiedAt.map { lampNow.timeIntervalSince($0) }
            if let d = e.drift, d > SessionActivity.stalled { drifted += 1; drifts.append(d) }
            // The tripwire: a lit lamp whose evidence is older than the
            // stall window can only have been lit by the file.
            if e.activity == .working, let a = evidenceAge, a > SessionActivity.stalled {
                litByFile += 1
            }
            guard e.activity != .idle || (e.drift ?? 0) > SessionActivity.stalled else { continue }
            print("\(pad(lamp, 9))\(pad(ageText(evidenceAge), 10))\(pad(ageText(fileAge), 8))"
                + "\(pad(ageText(e.drift), 8))\(pad(String(s.sessionId.prefix(8)), 10))"
                + truncate(s.title ?? "—", 44))
        }
        print("")
        let sortedDrifts = drifts.sorted()
        let medianDrift = sortedDrifts.isEmpty ? nil : sortedDrifts[sortedDrifts.count / 2]
        print("  files touched past their last word   \(drifted) of \(lampFound.sessions.count)"
            + "   normal — the file is not the conversation")
        print("    median \(ageText(medianDrift))  ·  max \(ageText(sortedDrifts.last))"
            + "   how far a lamp dated by mtime could be wrong")
        print("  lamps lit by the file                \(litByFile)"
            + "   \(litByFile == 0 ? "clean" : "LYING — a lamp is dated by an mtime")")

    case "revive":
        // The SAME path the panel's row takes, so exercising this exercises
        // what ships rather than a reimplementation of it: the fresh liveness
        // probe, the directory check, then SessionLauncher.resume — Claude
        // Code first, Codex as a fallback if the needle isn't a Claude Code
        // session (see below; a genuinely different mechanism, not a
        // reimplementation of the same one).
        guard args.count > 1 else {
            print("usage: tbase revive <sessionId>   (8 chars is enough)")
            exit(1)
        }
        let needle = args[1]
        let found = SessionDiscovery.discover(ttl: 0).sessions
        // Harness, not "did the lookup find anything". `discover` used to
        // answer for Claude Code alone, so a hit here meant a Claude session
        // and the Codex branch below was the else. Since discovery unified
        // (f4d3cd6) a hit means EITHER harness, and a Codex session was
        // walking into `SessionLauncher.resume` — the wrong mechanism, which
        // then refused it in Claude's words. Same shape as 8b8cdb9 in the app.
        if let session = found.first(where: {
            $0.sessionId.hasPrefix(needle) && $0.harness == ClaudeCodeAdapter().id
        }) {
        print("session    \(session.sessionId)")
        print("title      \(truncate(session.title, 60))")
        print("cwd        \(session.cwd ?? "—")")
        print("liveness   \(session.liveness.rawValue)")
        guard let command = session.reviveCommand else {
            // The refusal that keeps the app alive: resuming a session that is
            // still running puts two processes under one id.
            print("")
            print(session.liveness == .live
                ? "REFUSED — it is already running. Go to its tab instead."
                : "REFUSED — its directory is gone, so --resume would land nowhere.")
            exit(2)
        }
        let accountLaunch = HarnessLaunch.forExistingSession(session.sessionId)
        if let error = accountLaunch.resolutionError {
            print("REFUSED — \(error)")
            exit(2)
        }
        let resumeCommand = SessionLauncher.manualRevival(sessionId: session.sessionId,
                                                          directory: command.cwd, launch: accountLaunch)
        print("would run  \(resumeCommand)")
        print("in         \(command.cwd)")
        if args.contains("--dry-run") { print(""); print("dry run — nothing launched"); break }
        print("")
        switch SessionLauncher.resume(sessionId: session.sessionId, directory: command.cwd,
                                      launch: accountLaunch) {
        case .success:
            print("resumed in a detached tmux pane — `tbase targets` finds it, "
                + "or click Go to Agent")
        case .failure(let error):
            print("failed — \(error.message)")
            exit(3)
        }
        break
        }

        // Not a Claude Code session — check Codex history. A separate
        // branch, not a merged lookup: Codex rows carry no liveness verdict
        // to print (the settled design never guesses one, 2026-08-22-tb-
        // codex-hand-started-adoption), and attaching one is a genuinely
        // different mechanism — attemptCodexResume, not SessionLauncher.
        // resume — because Codex's own single-writer lock is what answers
        // "already live", not a probe run beforehand.
        let codexFound = SessionDiscovery.discover().sessions
        guard let codexSession = codexFound.first(where: { $0.sessionId.hasPrefix(needle) }) else {
            print("no session in the window starts with \(needle)")
            print("(tbase discover 7 lists them)")
            exit(1)
        }
        print("session    \(codexSession.sessionId)  (codex)")
        print("cwd        \(codexSession.cwd ?? "—")")
        guard codexSession.revivable, let cwd = codexSession.cwd else {
            print("")
            print("REFUSED — its directory is gone, so `codex resume` would land nowhere.")
            exit(2)
        }
        if args.contains("--dry-run") {
            print("")
            print("would attempt  codex resume \(codexSession.sessionId)")
            print("in             \(cwd)")
            print("")
            print("dry run — nothing launched")
            break
        }
        print("")
        print("attempting codex resume \(codexSession.sessionId.prefix(8)) …")
        let codexOutcome = SessionLauncher.attemptCodexResume(
            sessionId: codexSession.sessionId, directory: cwd)
        if case .success(.attached(let tty)) = codexOutcome {
            print("attached — tmux pane is live on tty \(tty)")
            print("  tmux attach to continue the conversation directly")
            break
        }
        // Refused because it is already running? Then it does not need
        // starting, it needs finding. See `adoptRunningCodex`.
        if let pane = SessionLauncher.adoptRunningCodex(
            sessionId: codexSession.sessionId, cwd: cwd) {
            print("adopted — it was already running; TB now has its address")
            print("  pane \(pane.paneId) on tty \(pane.paneTty)")
            break
        }
        switch codexOutcome {
        case .success(.alreadyLive):
            print("REFUSED — it is already running somewhere TB does not control.")
            print("  End it in that terminal, then run this again.")
            exit(2)
        case .failure(let error):
            print("failed — \(error.message)")
            exit(3)
        default:
            break
        }

    case "agent-command":
        // The settings pane does not own this yet (see the branch notes), so
        // the CLI is how it gets set. One value, read by every path that starts
        // an agent: the menu item, the grid's "+" row, and revival.
        if args.count > 1 {
            AgentDefaults.save(args.dropFirst().joined(separator: " "))
        }
        print("agent command   \(AgentDefaults.load())")
        print("start directory \(AgentDefaults.directory())"
            + (AgentDefaults.directoryAsTyped().isEmpty ? "  (unset — home)" : ""))
        print("default         \(AgentDefaults.fallback)")
        print("stored at       \(AgentDefaults.fileURL.path)")
        print("")
        print("both are editable in the panel: gear → LAUNCH / DIRECTORY")
        print("")
        print("new sessions launch this; revived sessions launch")
        print("`\(AgentDefaults.load()) --resume <id>` — the same agent, pointed at")
        print("a conversation that already exists.")

    case "drain":
        let r = try drainer.drain()
        print("inserted \(r.inserted)  duplicates \(r.duplicates)  malformed \(r.malformed)")

    case "events":
        // The log, as it is: no status, because events do not have one.
        let rows = try store.events(limit: 40)
        if rows.isEmpty { print("(none)"); break }
        print("\(pad("WHEN", 14))  \(pad("KIND", 8))  \(pad("PROJECT", 18))  LAST MESSAGE")
        for e in rows {
            let when = pad(ms(e.createdAtMs), 14)
            let kind = pad(String(e.hookEvent.rawValue.prefix(8)), 8)
            let project = pad(truncate(e.projectLabel, 18), 18)
            let message = truncate(e.summaryText ?? e.lastAssistantMessage, 56)
            print(when + "  " + kind + "  " + project + "  " + message)
        }

    case "locate":
        // The one resolver, on the command line, so a misroute can be
        // reproduced against a real second tmux server without a build of
        // the panel (15 Sep: two servers, both with a pane %1).
        guard args.count > 1 else {
            print("usage: tbase locate <sessionId | id-prefix>")
            break
        }
        let needle = args[1]
        AgentLedger.trace = { print("  " + $0) }
        let ids = Set(
            (ClaudeAgentsCLI().sessions() ?? []).map(\.sessionId)
            + FileSessionOwnershipStore.shared.all().map(\.sessionId)
            + SessionRegistry.all().map(\.sessionId))
        let matches = ids.filter { $0 == needle || $0.hasPrefix(needle) }.sorted()
        guard let sessionId = matches.first, matches.count == 1 else {
            print(matches.isEmpty ? "no session matching \(needle)"
                                  : "ambiguous: \(matches.map { String($0.prefix(8)) }.joined(separator: ", "))")
            break
        }
        let pid = (ClaudeAgentsCLI().sessions() ?? []).first { $0.sessionId == sessionId }?.pid
        let location = AgentLedger.locate(sessionId: sessionId, pid: pid)
        print("\(sessionId.prefix(8)): \(location.summary)")

    case "cursors":
        // The only mutable state left, so it gets its own command.
        for w in try store.allKnownSessions(limit: 100) {
            guard let c = try store.cursor(for: w.sessionId) else { continue }
            let heard = c.heardThrough.map(String.init) ?? "-"
            let dismissed = c.dismissedThrough.map(String.init) ?? "-"
            print("  \(pad(truncate(w.projectLabel, 22), 22)) latest \(pad(String(w.latestId), 7)) "
                + "heard \(pad(heard, 7)) dismissed \(dismissed)")
        }

    case "utterances":
        let status = args.count > 1 ? UtteranceStatus(rawValue: args[1]) : nil
        let rows = try store.utterances(status: status, limit: 40)
        if rows.isEmpty { print("(none)"); break }
        for u in rows {
            let audio = u.audioPath.map { FileManager.default.fileExists(atPath: $0) ? "audio✓" : "audio✗" } ?? "no-audio"
            print("\(ms(u.createdAtMs))  \(u.status.rawValue)  \(audio)  \(truncate(u.transcriptText, 50))")
            if let e = u.lastError { print("    error: \(truncate(e, 90))") }
        }

    case "doctor":
        // The seam check. Unit tests cover each piece; this asks whether the
        // pieces still add up on real data, which is where every hub failure
        // this month actually lived.
        var failures = 0

        let problems = HubIntegrity.check()
        if problems.isEmpty {
            print("hub integrity: every recorded page is on its hub, "
                  + "every hub names its session, one footer per page")
        } else {
            for problem in problems {
                print("\(problem.session): \(problem.detail)")
            }
            print("")
            print("\(problems.count) problem(s) — `tbase homebase <id>` rewrites a hub; "
                  + "a missing page means the record never happened")
            failures += problems.count
        }

        // Pages on disk that no record names — the other direction from the
        // check above, and advisory for the same reason the fork survey below
        // is: the repair is a hub rewrite, not a code change, and a deploy
        // must not be held over one.
        let unrecorded = HubIntegrity.unrecordedPages()
        if unrecorded.isEmpty {
            print("page records: every page on disk is recorded")
        } else {
            for problem in unrecorded.prefix(10) {
                print("\(problem.session): \(problem.detail)")
            }
            print("\(unrecorded.count) unrecorded page(s) — "
                  + "`tbase homebase <id>` reconciles that agent's directory")
        }

        // Transcript forks. Read-only, and DELIBERATELY NOT A GATE.
        //
        // relaunch.sh runs this command on every deploy. The forked transcripts
        // on this machine are historical damage that will never be repaired,
        // because re-linking a parent uuid is the one thing the detector must
        // not do — so failing here would block every future deploy over
        // something nobody can fix. That is the archive check that sat red for
        // eight days, rebuilt on purpose. `tbase forks` is the command that
        // judges; this one just says the number.
        //
        // Scoped to the last week for the same reason it does not fail: a full
        // sweep parses ~150MB and costs ~22s, and old damage does not change.
        let recent = TranscriptForks.surveyAll(modifiedWithin: 7 * 24 * 3600)
        let forked = recent.filter(\.isForked)
        if forked.isEmpty {
            print("transcript integrity: no forked transcripts this week")
        } else {
            let serious = forked.filter { $0.unreachable >= TranscriptForks.significantUnreachable }
            let stranded = forked.reduce(0) { $0 + $1.unreachable }
            print("transcript integrity: \(forked.count) forked transcript(s) this week, "
                  + "\(stranded) record(s) unreachable"
                  + (serious.isEmpty
                     ? " (all minor — parallel-agent branching, which no writer guard prevents)"
                     : " — \(serious.count) SIGNIFICANT; run `tbase forks`"))
        }

        if failures > 0 { exit(1) }

    case "forks":
        // The judging half of the fork check. Separate from `doctor` because
        // doctor runs on the deploy path and must not fail over damage that
        // cannot be repaired; this is the command you run deliberately.
        let all = TranscriptForks.surveyAll().filter(\.isForked)
        if all.isEmpty {
            print("no forked transcripts — every session resumes its whole history")
            break
        }
        let significant = all.filter { $0.unreachable >= TranscriptForks.significantUnreachable }
        let minor = all.filter { $0.unreachable < TranscriptForks.significantUnreachable }
        for s in significant {
            print("\(s.sessionId.prefix(8))  \(s.leaves) branches  "
                  + "\(s.unreachable) of \(s.linked) records unreachable"
                  + (s.retryOnly ? "  (an API retry won every branch point, not a second writer)" : ""))
        }
        if !minor.isEmpty {
            let n = minor.reduce(0) { $0 + $1.unreachable }
            print("")
            print("plus \(minor.count) transcript(s) with \(n) stranded record(s) below the "
                  + "\(TranscriptForks.significantUnreachable) threshold — parallel-agent "
                  + "branching from a single process, which no writer guard can prevent")
        }
        if !significant.isEmpty {
            print("")
            // Two claims, and the old sentence made only the first while
            // asserting the second. Six of eleven on this Mac are retries.
            let retries = significant.filter(\.retryOnly).count
            print("\(significant.count) transcript(s) cannot resume their whole history"
                  + (retries > 0
                     ? " — \(retries) of them because a failed API request's retry record was "
                       + "written last and won the branch point, which is one process, not two"
                     : "")
                  + ". Nothing is deleted and every branch is still on disk; a resume follows "
                  + "the branch written LAST, so export before resuming.")
            exit(1)
        }

    case "approve-hooks":
        // The CLI half of the panel's Approve button, same Core call, so a
        // headless machine is not stuck with the one step that needs a TUI.
        let pending = HookManifest.detected().filter {
            HookManifest.approval(for: $0) == .pending
        }
        guard !pending.isEmpty else {
            print("nothing to approve; every detected harness is already granted "
                  + "or has no review gate")
            break
        }
        for harness in pending {
            print("\(harness.label): opening a session to answer its hooks review...")
            let outcome = CodexHookApproval.grantByDrivingCodex(
                harness: harness,
                command: AgentDefaults.load(for: harness.id),
                directory: AgentDefaults.directory(for: harness.id),
                trace: { print("  \($0)") })
            switch outcome {
            case .alreadyGranted: print("  already granted")
            case .granted:        print("  granted")
            case .promptNeverAppeared:
                print("  it never asked. Nothing was pressed, and the record still says no.")
            case .notRecorded:
                print("  answered, but the record did not appear. Nothing to trust yet.")
            case .failed(let why): print("  failed: \(why)")
            }
        }

    case "hooks":
        // The audit that did not exist: what is wired, what points at a file that is
        // gone, and what was never installed at all.
        //
        // EVERY harness on this machine. This command was the last single-harness
        // reader after the 28 Aug pass made repair, the launch path, onboarding and
        // install-hooks multi-harness, and it printed Claude Code's five events
        // followed by "all hooks installed and reachable" on a machine whose Codex
        // sessions had no hooks at all. A status command that cannot see half the
        // machine is the same defect the whole pass was about, one screen further
        // out.
        let harnesses = HookManifest.detected()
        guard !harnesses.isEmpty else {
            print("no agent directories found (~/.claude, ~/.codex)"); exit(1)
        }
        var unreadable = false
        for harness in harnesses {
            print("\(harness.label)  \(harness.settingsURL.path)")
            guard let statuses = HookManifest.audit(settings: harness.settingsURL,
                                                    expecting: harness.expected) else {
                print("  cannot read \(harness.settingsURL.path)")
                unreadable = true
                continue
            }
            print("  \(pad("EVENT", 18))  \(pad("HOOK", 20))  STATE")
            for s in statuses {
                let state: String
                switch s.state {
                case .installed: state = "ok"
                case .brokenPath(let p): state = "BROKEN — \(p) does not exist"
                case .notDesired(let p): state = "OLD COPY — \(p)"
                case .staleMatcher(let found):
                    state = "STALE MATCHER — fires on \(found ?? "everything"), "
                        + "should be \(s.hook.matcher ?? "everything")"
                case .needsQuoting(let p):
                    state = "THE SHELL CANNOT RUN IT, a space in \(p) is an argument"
                case .missing: state = "NOT INSTALLED — \(s.hook.purpose)"
                }
                print("  \(pad(s.hook.event, 18))  \(pad(s.hook.script, 20))  \(state)")
            }
            switch HookManifest.approval(for: harness) {
            case .notRequired: break
            case .granted:     print("  approval        granted")
            case .pending:     print("  approval        NOT GRANTED — these hooks will not run")
            case .unknown:     print("  approval        unknown — could not read its config")
            }
            if let step = HookManifest.nextStep(for: harness) {
                print("  next            \(step)")
            }
            print("")
        }
        if let problem = HookManifest.machineSummary() { print(problem) }
        else if unreadable { print("some settings could not be read") }
        else {
            print("all hooks installed and reachable ("
                  + harnesses.map(\.label).joined(separator: ", ") + ")")
        }

    case "voices":
        // Free voices, their quality, and what is one download away. Exists because
        // the picker could not show any of this and the machine looked empty.
        let installed = SystemVoiceCatalog.voices()
        let chosen = SystemVoiceCatalog.downloadedNames()
        print("installed (en-US), best first  [↓ = you downloaded it]:")
        for v in installed.prefix(12) {
            let tier = SystemVoiceCatalog.rank(v.quality) == 3 ? "PREMIUM"
                     : SystemVoiceCatalog.rank(v.quality) == 2 ? "enhanced" : "compact"
            let base = (v.name.split(separator: " ").first.map(String.init) ?? v.name).lowercased()
            let mark = chosen.contains(base) ? "↓" : " "
            let size = SystemVoiceCatalog.sizeMB(named: v.name).map { String(format: "%.0f MB", $0) } ?? ""
            print("  \(mark) \(pad(tier, 9)) \(pad(v.name, 22)) \(size)")
        }
        if installed.count > 12 { print("  … and \(installed.count - 12) more") }
        print("")
        print("speaking with: \(SystemVoiceCatalog.preferredIdentifier() ?? "(system default)")")
        let status = SystemVoiceCatalog.recommendationStatus()
        print("")
        print("recommended free voices:")
        for name in status.installed { print("  ✓ \(name)") }
        for entry in status.missing { print("  ↓ \(entry.name) — \(entry.note)") }
        if !status.missing.isEmpty {
            print("")
            print("to get them: open \(SystemVoiceCatalog.settingsURL)")
            print("then:        \(SystemVoiceCatalog.remainingSteps)")
        }

    case "secrets":
    Secrets.trace = { print("  trace: \($0)") }
    print("file: \(Secrets.fileURL.path)")
    for key in Secrets.Key.allCases {
        let value = Secrets.read(key)
        print("  \(key.rawValue): \(value == nil ? "MISSING" : "present (\(value!.count) chars)")")
    }
    exit(0)

case "check-keys":
    // Asks each provider whether the stored key works, and prints only the
    // verdict. The value is read from the keychain, used for one read-only
    // request, and never printed -- which is what makes this safe to run while
    // somebody is watching the terminal.
    var anyBad = false
    for key in Secrets.Key.allCases {
        guard Secrets.read(key) != nil else {
            print("  \(pad(key.rawValue, 22)) not set")
            continue
        }
        let outcome = await KeyCheck.verifyStored(key)
        let verdict = outcome?.summary ?? "not set"
        print("  \(pad(key.rawValue, 22)) \(verdict)")
        if outcome?.isBad == true { anyBad = true }
    }
    if anyBad {
        print("")
        print("A rejected key is the one worth acting on: the provider looked at it")
        print("and said no. Unreachable says nothing about the key.")
        exit(1)
    }

case "calls":
    // Every model call, whole. A summary that reads wrong is otherwise
    // undebuggable: the inputs come from four places and the output is opaque.
    let count = Int(CommandLine.arguments.dropFirst(2).first ?? "") ?? 3
    let text = (try? String(contentsOf: ModelCallLog.url, encoding: .utf8)) ?? ""
    let lines = text.split(separator: "\n").suffix(count)
    if lines.isEmpty { print("no model calls recorded yet at \(ModelCallLog.url.path)") }
    for line in lines {
        guard let data = line.data(using: .utf8),
              let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { continue }
        print(String(repeating: "=", count: 78))
        print("\(entry["at"] as? String ?? "?")  \(entry["model"] as? String ?? "?")  "
              + "status \(entry["status"] as? Int ?? -1)  \(entry["elapsedMs"] as? Int ?? -1)ms")
        print("\n--- SYSTEM ---\n\(entry["system"] as? String ?? "")")
        print("\n--- USER ---\n\(entry["user"] as? String ?? "")")
        print("\n--- RESPONSE ---\n\(entry["response"] as? String ?? "")")
    }

case "dogfood":
    // WS-E counters. Counts are computed by query over the append-only
    // dogfood_event log; `record` exists for the kinds a human reports
    // (attribution errors above all) before the app wires its own calls.
    if args.count > 1, args[1] == "record" {
        guard args.count > 2, let kind = DogfoodEventKind(rawValue: args[2]) else {
            print("usage: tbase dogfood record <kind> [note...]")
            print("kinds: \(DogfoodEventKind.allCases.map(\.rawValue).joined(separator: ", "))")
            exit(1)
        }
        let note = args.count > 3 ? args.dropFirst(3).joined(separator: " ") : nil
        try store.recordDogfood(kind, note: note)
        print("recorded \(kind.rawValue)")
        break
    }
    let days = args.count > 1 ? Int(args[1]) ?? 7 : 7
    let summary = try store.dogfoodSummary(days: days)
    print("dogfood counters, last \(days) day(s):")
    for kind in DogfoodEventKind.allCases {
        print("  \(pad(kind.rawValue, 24)) \(summary.counts[kind] ?? 0)")
    }
    if let rate = summary.actionability {
        print("  \(pad("actionability", 24)) \(String(format: "%.0f%%", rate * 100))  (acted-on / spoken)")
    } else {
        print("  \(pad("actionability", 24)) —  (nothing spoken in the window)")
    }

case "reconcile":
        let r = try store.reconcileOnBoot()
        print("requeued for transcription  \(r.requeuedForTranscription.count)")
        print("needs delivery check        \(r.needsDeliveryCheck.count)   <- never auto-resent")
        print("kept captures adopted       \(r.adoptedAudio.count)")
        print("orphaned audio files        \(r.orphanedAudio.count)")
        print("rows whose audio vanished   \(r.missingAudio.count)")
        for id in r.needsDeliveryCheck { print("  ambiguous: \(id)") }

    case "keepdrill":
        // The keep-audio data path on a throwaway store (no mic, no real store).
        var anyFailed = false
        for group in try KeepAudioDrill.run() {
            let failed = group.checks.filter { !$0.passed }.map(\.name)
            anyFailed = anyFailed || !failed.isEmpty
            print("\(group.name): \(failed.isEmpty ? "PASS" : "FAIL(\(failed.joined(separator: ",")))")")
            for c in group.checks { print("  \(c.passed ? "\u{2713}" : "\u{2717}") \(c.name)") }
        }
        if anyFailed { exit(1) }

    case "reap":
        let hours = args.count > 1 ? Double(args[1]) ?? 72 : 72
        let n = try store.reapAudio(olderThan: hours * 3600)
        print("deleted \(n) audio file(s) older than \(Int(hours))h (confirmed/discarded only)")

    case "accounts":
        if args.count == 1 || args[1] == "list" {
            print("claude-code\tClaude · Main")
            for account in SavedAccountStore.shared.all() {
                print("\(account.id)\tClaude · \(account.label)\t\(account.email ?? "needs sign-in")")
            }
        } else if args[1] == "import", args.count == 4 {
            var account = SavedAccount(label: args[2], configDirectory: args[3])
            let identity = try SavedAccountIdentity.read(account: account)
            account.email = identity.email; account.organization = identity.organization
            try SavedAccountStore.shared.save(account)
            try account.installIntegration()
            print(account.id)
        } else {
            print("Usage: tbase accounts list | tbase accounts import NAME PROFILE_DIRECTORY")
            exit(2)
        }

    case "new":
        // Kick off an investigation instead of reacting to one (ruled 05 Aug).
        // Optional argument overrides the directory; the command is fixed in v1.
        SessionLauncher.trace = { print($0) }
        // --codex: a door onto the exact fresh-launch-and-register path the
        // panel's own newSession() uses (default launcher, 26 Aug) — the
        // same reasoning as `tbase end` below, a headless way to exercise a
        // REAL launch without deploying a build. This is what proved the
        // registration fix live: a fresh, message-less Codex launch never
        // wrote a rollout to discover (Codex only writes one after the
        // FIRST TURN), so the old poll timed out on every single launch,
        // silently. Now polls CodexRollout.threadWriterLocksDirectory
        // instead, which Codex writes to immediately.
        let selection = args.first(where: { $0.hasPrefix("--account=") }).map { String($0.dropFirst("--account=".count)) }
            ?? (args.contains("--codex") ? CodexAdapter().id : AgentDefaults.defaultTarget)
        let launch = HarnessLaunch(harness: selection)
        let adapter = launch.adapter
        let useCodex = adapter.id == CodexAdapter().id
        // Flags are not directories: `tbase new --wait-live` once cd'd into a
        // directory named "--wait-live" and died in a second (21 Sep).
        let dirArg = args.first(where: { !$0.hasPrefix("--") && $0 != "new" })
        let dir = dirArg.map { ($0 as NSString).expandingTildeInPath }
            ?? AgentDefaults.directory(for: selection)
        let command = launch.command
        let before = useCodex ? Set(CodexRollout.liveThreadIds())
                              : Set((ClaudeAgentsCLI().sessions() ?? [])
                                    .filter { $0.cwd == dir }.map(\.sessionId))
        switch SessionLauncher.launch(
            directory: dir, launch: launch) {
        case .success(let pane):
            let tty = pane.paneTty
            print("detached tmux session (attach on demand): `\(command)` in \(dir)")
            print("waiting for it to register…")
            let sessionId = useCodex
                ? LaunchGreeting.awaitCodexRegistration(excluding: before)
                : LaunchGreeting.awaitRegistration(directory: dir, excluding: before, matches: {
                    (launch.account == nil || $0.accountTargetID == launch.account?.id)
                        && $0.registryTmux?.hasPrefix(pane.sessionName + ":") == true
                        && $0.registryTmux?.hasSuffix("." + pane.paneId) == true
                })
            guard let sessionId else {
                print("did not register within 30s (see the trace lines above)")
                break
            }
            print("registered: \(sessionId)")
            // --wait-live: the fuller proof, not just registration — the
            // exact gap that shipped 26 Aug: a fresh Codex session
            // registered fine but read as permanently "gone" the instant
            // Coordinator.waiting() (announce/sweep, not this file's own
            // dispatch code) first polled it, because that function's
            // liveness came from `agents` alone (claude agents --json,
            // which never carries Codex) with no ownership record written
            // at fresh-launch to answer it otherwise. Mirrors newSession()'s
            // own sequence: record ownership (if Codex), write the
            // greeting, then ask a REAL Coordinator whether it's live —
            // the same question the panel's announce/sweep pipeline asks.
            if args.contains("--wait-live") {
                if useCodex, let pid = ProcessProbe.pid(onTty: tty, containing: command) {
                    FileSessionOwnershipStore.shared.record(SessionOwnershipRecord(
                        sessionId: sessionId, harness: CodexAdapter().id, pid: pid,
                        paneId: pane.paneId, socketName: pane.socketName,
                        sessionName: pane.sessionName, paneTty: pane.paneTty, cwd: dir))
                    print("ownership recorded: pid \(pid)")
                }
                try LaunchGreeting.record(sessionId: sessionId, directory: dir,
                                          line: "tbase new --wait-live probe", store: store)
                print("greeting recorded — sleeping 3s (past the window the bug fired in)…")
                try await Task.sleep(nanoseconds: 3_000_000_000)
                Coordinator.trace = { print("  coordinator: \($0)") }
                let coordinator = Coordinator(store: store)
                let stillWaiting = try coordinator.waiting().map(\.sessionId)
                if stillWaiting.contains(sessionId) {
                    print("✓ still live in Coordinator.waiting() after 3s")
                } else {
                    print("✗ NOT in Coordinator.waiting() — this is the bug")
                }
            }
        case .failure(let error):
            print("couldn't launch: \(error.message)")
            print("(to see it yourself: \(SessionLauncher.manualLaunch(directory: dir, command: command)))")
        }

    case "end":
        // The grid's right-click, headless — and the same code path, for the
        // same reason `tbase new` exists beside the launcher's menu item: the
        // panel has no unit tests (rule 7), so the only way to exercise the
        // ladder against a REAL process without deploying a build is to give it
        // a door that is not the GUI. What this proves and the drill cannot:
        // that the group signal takes the MCP children, and that the terminal
        // tab is still sitting at its shell prompt afterwards.
        guard args.count > 1 else {
            print("usage: tbase end <sessionId | id-prefix | name>")
            print("       SIGTERM first, SIGKILL only if it has to; never touches the tab")
            break
        }
        let needle = args[1]
        SessionTermination.trace = { print($0) }
        guard let live = (ClaudeAgentsCLI().sessions() ?? []).first(where: {
            $0.sessionId == needle || $0.sessionId.hasPrefix(needle) || $0.name == needle
        }) else {
            // Not a live Claude Code session — check the ownership record.
            // Kill is only ever offered on a pid TB currently holds through
            // that record; there is no code path that guesses a Codex pid
            // to end, matching the resolved design
            // (2026-08-22-tb-codex-hand-started-adoption).
            let matchedId = FileSessionOwnershipStore.shared.all()
                .first(where: { $0.sessionId == needle || $0.sessionId.hasPrefix(needle) })?.sessionId
            guard let matchedId,
                  let record = FileSessionOwnershipStore.shared.verifiedCurrent(sessionId: matchedId)
            else {
                print("no live session matching \(needle) — `tbase status` lists Claude Code, "
                    + "`tbase discover` lists Codex")
                break
            }
            let label = String(record.sessionId.prefix(8))
            switch SessionTermination.end(pid: record.pid, named: label,
                                          expectedTty: ProcessProbe.tty(of: record.pid),
                                          // The record's own harness, by the
                                          // same rule the grid's right-click
                                          // uses, so the CLI and the panel
                                          // cannot disagree about what a pid
                                          // is allowed to be.
                                          expectedCommand: KnownHarnesses
                                              .adapter(for: record.harness)
                                              .processCommandFragment) {
            case .alreadyGone:
                print("\(label) was already gone")
                FileSessionOwnershipStore.shared.remove(sessionId: record.sessionId)
            case .died(let rung, let ms, let target):
                print("\(label) died on \(rung.rawValue) after \(ms)ms "
                    + "(\(SessionTermination.describe(target)))")
                // The record no longer names anything alive — removed so a
                // later `send`/`end` fails honestly rather than finding a
                // pid `ProcessProbe.isAlive` happens to have reused.
                FileSessionOwnershipStore.shared.remove(sessionId: record.sessionId)
            case .survived:
                print("\(label) SURVIVED both signals")
            case .refused(let why):
                print("refused: \(why)")
            }
            break
        }
        let label = live.name ?? String(live.sessionId.prefix(8))
        switch SessionTermination.end(pid: live.pid, named: label,
                                      expectedTty: ProcessProbe.tty(of: live.pid),
                                      expectedCommand: KnownHarnesses
                                          .adapter(for: live.harness).processCommandFragment) {
        case .alreadyGone:      print("\(label) was already gone")
        case .died(let rung, let ms, let target):
            print("\(label) died on \(rung.rawValue) after \(ms)ms "
                + "(\(SessionTermination.describe(target)))")
        case .survived:         print("\(label) SURVIVED both signals")
        case .refused(let why): print("refused: \(why)")
        }

    // Why a hub shows no words. Every hub failure of this kind so far has been
    // in the READ, not the render — a tail that decoded to nothing, a session id
    // that matched no transcript — and none of it was visible from the page.
    // The hub of hubs. It has existed since 02 Sep and had no way to open it
    // that did not involve knowing a path — "I can't even find the hub of hubs".
    case "hubs":
        let top = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/agents/index.html")
        guard FileManager.default.fileExists(atPath: top.path) else {
            print("no hub of hubs yet — run the index build "
                  + "(python3 ~/.claude/skills/research-hq/scripts/publish.py)")
            break
        }
        print(top.path)
        if !args.contains("--print") {
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: [top.path])
        }

    // Read one page back out of the hub, as this Mac.
    //
    // A fresh agent started from a hub page is handed an https address and
    // nothing else, and that address answers 401 to anyone without a session.
    // This is how the agent gets the page: the mirror's own token, pointed at
    // the read path, never through a prompt and never through an argument.
    case "read":
        guard args.count > 1 else {
            print("usage: tbase read <hub url | document id> [--text]")
            print("  prints the page as this Mac. The token only ever goes to "
                  + (HubApp.baseURL?.host ?? "the configured hub") + ".")
            break
        }
        switch await HubRead.fetch(args[1]) {
        case .success(let html):
            print(args.contains("--text") ? HubRead.text(html) : html)
        case .failure(.notConnected):
            print("this Mac is not connected to a hub — Setup ▸ Connect your Mac")
            exit(1)
        case .failure(.notTheHub(let arg)):
            // Said as a refusal, not as a failure to fetch. The difference
            // matters: one is a network problem, the other is a page asking
            // for this Mac's credential to be sent somewhere it does not belong.
            print("refused: \(arg) is not an address on "
                  + (HubApp.baseURL?.host ?? "this Mac's hub"))
            exit(1)
        case .failure(.http(let code)):
            print("hub answered HTTP \(code)"
                  + (code == 404 ? " — no such page, or it belongs to another account" : ""))
            exit(1)
        case .failure(.transport(let why)):
            print("could not reach the hub: \(why)")
            exit(1)
        }

    case "past-search":
        // Past Agents search against the real logs on this machine, with an
        // index file of the caller's choosing, so nothing the running app owns
        // is touched. Prints what a pass read and what a query answers.
        guard args.count > 2 else {
            print("usage: tbase past-search <index.sqlite> <words...> [--relevant]  (words in double quotes match as a phrase)"); break
        }
        let order: SessionKeywordIndex.Order = args.contains("--relevant") ? .relevant : .recent
        let words = args.dropFirst(2).filter { !$0.hasPrefix("--") }.joined(separator: " ")
        let pastIndex = SessionKeywordIndex(cacheURL: URL(fileURLWithPath: args[1]))
        // An evaluation asks many questions of one index and reads the
        // answers by machine: no walk, no pass, one line per question and
        // order, with the agents in the order the list would draw them.
        if let flag = args.firstIndex(of: "--queries"), flag + 1 < args.count {
            let questions = try String(contentsOfFile: args[flag + 1], encoding: .utf8)
                .split(separator: "\n").map(String.init)
            for question in questions {
                for order in [SessionKeywordIndex.Order.recent, .relevant] {
                    let began = Date()
                    let found = try pastIndex.search(question, order: order, limit: 300, excerpts: 50)
                    let quoted = found.prefix(50).filter { !$0.excerpt.isEmpty }.count
                    print([question, order.rawValue,
                           String(format: "%.1f", Date().timeIntervalSince(began) * 1000),
                           String(quoted), found.map(\.id).joined(separator: ",")]
                        .joined(separator: "\t"))
                }
            }
            break
        }
        let walkBegan = Date()
        let archive = SessionDiscovery.discoverArchive().sessions
        let walked = Date().timeIntervalSince(walkBegan)
        // The same walk again in the same process, which is what the app pays
        // on every pass after its first.
        let againBegan = Date()
        _ = SessionDiscovery.discoverArchive(ttl: 0)
        let walkedAgain = Date().timeIntervalSince(againBegan)
        let pastSources = try SessionKeywordIndex.sources(
            discovered: archive, store: nil, reportsRoot: HomeBase.root)
        let pass = try await pastIndex.refresh(sources: pastSources)
        let held = try pastIndex.counts()
        print(String(format: "archive: %d sessions, walked in %.1fs, again in %.1fs",
                     archive.count, walked, walkedAgain))
        print(String(format: "pass: read %d files, +%d messages, %d unreadable, %.1fs (logs %.1fs, pages %.1fs, writes %.1fs)",
                     pass.filesRead, pass.messagesAdded, pass.unreadableSources, pass.seconds,
                     pass.readSeconds, pass.reportSeconds, pass.writeSeconds))
        print("index: \(held.sessions) sessions, \(held.messages) messages")
        let titles = Dictionary(pastSources.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        let askBegan = Date()
        // As the list asks: three hundred agents, passages for the first page.
        let found = try pastIndex.search(words, order: order, limit: 300, excerpts: 50)
        print(String(format: "query \"%@\" (%@): %d agents in %.1f ms", words, order.rawValue,
                     found.count, Date().timeIntervalSince(askBegan) * 1000))
        let day = DateFormatter(); day.dateFormat = "d MMM yyyy"
        for match in found.prefix(8) {
            let quote = match.excerpt
                .replacingOccurrences(of: String(SessionKeywordIndex.Match.open), with: "[")
                .replacingOccurrences(of: String(SessionKeywordIndex.Match.close), with: "]")
            print("  \(match.id.prefix(8))  \(day.string(from: match.at))  \(titles[match.id] ?? "?")")
            print("      \(match.role.rawValue) x\(match.count): \(quote.isEmpty ? "(name or identity)" : quote)")
        }

    case "fork-arguments":
        // What Continue with appends to the launch command for a same-harness
        // continuation, shell-quoted as the launcher quotes it.
        guard args.count > 2,
              let fork = KnownHarnesses.adapter(for: args[1]).forkArguments(sessionId: args[2]) else {
            print("usage: tbase fork-arguments <harness> <sessionId>  (prints nothing for a harness with no fork)")
            exit(1)
        }
        print(fork.map(SessionLauncher.shellQuoted).joined(separator: " "))

    case "handoff-carry":
        // Which way Continue with would carry this session's conversation
        // into that New Agent selection, from the bindings and accounts this
        // Mac really holds. The rule passed its unit tests on 14 Nov and
        // never forked once in the app: the fixture passed no directory
        // where the real binding names the default store by path.
        guard args.count > 3 else {
            print("usage: tbase handoff-carry <sessionId> <sourceHarness> <destination>")
            exit(2)
        }
        switch AgentHandoff.carry(sourceSessionId: args[1], sourceBackend: args[2], destinationSelection: args[3]) {
        case .nativeFork(let arguments):
            print("native_fork " + arguments.map(SessionLauncher.shellQuoted).joined(separator: " "))
        case .pastedLog:
            print("pasted_log")
        }

    case "handoff-text":
        // The first message a pasted-log continuation receives, exactly as
        // the app composes it. `scripts/handoff-retrieval-check.py` feeds
        // this to a real agent, so the check reads the artifact, not a copy.
        guard args.count > 3 else {
            print("usage: tbase handoff-text <sessionId> <harness> <logPath> [--tokens N] [--hq-log PATH] [--as-sent]")
            exit(2)
        }
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        let tokens = value("--tokens").flatMap(Int.init) ?? AgentHandoff.recentLogTokens
        let command = value("--hq-log") ?? SkillManifest.binDirectory.appendingPathComponent("hq-log").path
        guard let recent = AgentHandoff.recentLog(logPath: args[3], tokens: tokens, command: command) else {
            print("no log could be read at \(args[3]) with \(command)")
            exit(1)
        }
        let composed = AgentHandoff.fragment(
            sourceName: "the earlier agent", sourceHarness: args[2], sourceSessionId: args[1],
            logLocation: args[3], recentLog: recent, reportsDirectory: nil)
        // `--as-sent`: the one line the transport actually pastes. A terminal
        // agent never sees the line breaks, so a check that feeds it the
        // broken-out text is checking a message no agent receives.
        print(args.contains("--as-sent") ? DispatchText.flatten(composed) : composed)

    case "turns":
        guard args.count > 1 else { print("usage: tbase turns <sessionId>"); break }
        let id = args[1]
        let turns = TurnText.forSession(id, limit: HomeBase.fullTurns + HomeBase.lineTurns)
        print("\(turns.count) turn(s) readable for \(id.prefix(8))")
        for t in turns {
            let when = t.at.map { ISO8601DateFormatter().string(from: $0) } ?? "no stamp"
            print("  \(when)  \(t.prompt.prefix(72).replacingOccurrences(of: "\n", with: " "))")
        }

    case "homebase":
        // One page per agent, generated from the briefs that every turn already
        // writes. Nothing is narrated and nothing is asked of the session: the
        // page is a projection of a table that fills itself.
        guard args.count > 1 else {
            print("usage: tbase homebase <agentId> [--open]")
            print("       tbase homebase --live     (every agent running now)")
            print("       tbase homebase --all      (every agent ever summarized)")
            break
        }
        let wantsOpen = args.contains("--open")
        let ids: [String]
        switch args[1] {
        case "--all":
            // Briefs AND rollouts. A sweep that reads only the brief table
            // sweeps only the harness that writes briefs, which is the same
            // blind spot that left 218 Codex sessions without a page: the
            // question is which sessions exist, and one table answers it for
            // one harness.
            //
            // The brief limit is the other half. At 2,000 rows it covered 227
            // of the 357 sessions that have ever had one, so a sweep meant to
            // rewrite every hub left 92 of them on stale paths.
            var found = Set(try store.recentBriefs(limit: 20_000).map(\.sessionId))
            found.formUnion(CodexRollout.knownSessionIds())
            ids = Array(found)
        case "--live":
            // A hub is for an agent you are still working with. The archive is
            // the transcript's job — building a page for every session that
            // ever ran fills the directory with agents nobody will open again,
            // which is the same mess in a different window.
            ids = ((ClaudeAgentsCLI().sessions() ?? [])
                + FileSessionOwnershipStore.shared.liveNonRegistrySessions()).map(\.sessionId)
        default:
            // The eight characters a hub directory, a footer and a page's meta
            // stamp all carry — which is the id a person actually has in hand.
            // Passing one used to print "no briefs … nothing to write yet",
            // which is a true sentence about a session that does not exist and
            // a misleading one about the session being asked for.
            // The store knows sessions with events; the directory names know
            // every session that ever had a hub, which since 06 Sep are full
            // ids and so answer a prefix on their own.
            ids = [(try? store.sessionId(matching: args[1]))
                   ?? HomeBase.sessionId(matchingPrefix: args[1])
                   ?? args[1]]
        }
        let live = (ClaudeAgentsCLI().sessions() ?? [])
            + FileSessionOwnershipStore.shared.liveNonRegistrySessions()
        for id in ids {
            // Priming: the CLI is not the main actor, and somebody typing
            // `tbase homebase` is asking for the finished page — a hub written
            // here with a cold snapshot has no pull request rows at all, which
            // is how this shipped looking empty the first time it was rendered
            // after the rewrite.
            guard let file = try HomeBase.write(sessionId: id, store: store, live: live,
                                                priming: true)
            else { print("no briefs for \(id.prefix(8)) — nothing to write yet"); continue }
            print(file.path)
            if wantsOpen, ids.count == 1 {
                _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"),
                                     arguments: [file.path])
            }
        }

    case "install-hooks":
    // One command instead of JSON surgery, now the same code path the app runs
    // at launch. Run from the repo root: records the hooks directory, then
    // repairs settings against the shared manifest — a moved repo's stale
    // paths are REWRITTEN, not kept (the old presence test matched on the
    // basename, printed "already installed; nothing changed", and preserved
    // the dead command — issue 09).
    let hooksDir = FileManager.default.currentDirectoryPath + "/hooks"
    // The union across harnesses, since they share one scripts directory.
    let allPresent = HookManifest.allScripts().allSatisfy {
        FileManager.default.isExecutableFile(atPath: hooksDir + "/" + $0)
    }
    guard allPresent else {
        print("run from the repo root: hooks/*.sh not found or not executable"); exit(1)
    }
    // A worktree's hooks directory does not outlive its branch, and the
    // recorded path is exactly what repair falls back to when nothing healthy
    // is left to learn from. Recording one is failure mode 3 from
    // HookManifest's own header, reintroduced by the installer. Refuse, and
    // say where to go instead.
    let cwd = FileManager.default.currentDirectoryPath
    if case .linkedWorktree(let mainCheckout) = HookManifest.checkoutKind(at: cwd) {
        if !CommandLine.arguments.contains("--from-worktree") {
            print("refusing: this is a git worktree, and hooks recorded from one "
                  + "break when the branch is removed.")
            if let mainCheckout {
                print("run it from the main checkout instead:")
                print("  cd \(mainCheckout) && tbase install-hooks")
            }
            print("(--from-worktree overrides, for testing only)")
            exit(1)
        }
        print("warning: recording a worktree hooks directory; "
              + "it dies when the branch is removed")
    }
    try? hooksDir.write(to: HookManifest.recordedDirectoryURL,
                        atomically: true, encoding: .utf8)
    // The app reads the rules it ships (RulesStore). A developer checkout is
    // read instead only while it contains the installed app's build; once the
    // app moves past it, the app's own rules win again (30 Sep: a checkout 96
    // commits behind kept Codex on old hooks).
    try? FileManager.default.createDirectory(at: RulesStore.root, withIntermediateDirectories: true)
    try? cwd.write(to: RulesStore.devSourceURL(), atomically: true, encoding: .utf8)
    let outcomes = HookManifest.repairAll(desired: hooksDir)
    guard !outcomes.isEmpty else {
        print("no agent directories found (~/.claude, ~/.codex); nothing to wire")
        exit(1)
    }
    var failed = false
    for (harness, outcome) in outcomes {
        switch outcome {
        case .healthy:
            print("\(harness.label): already installed and reachable")
        case .repaired(let rewired, let added):
            print("\(harness.label): \(rewired) rewired, \(added) added; "
                  + "backup at \(harness.settingsURL.lastPathComponent).tbase-backup")
        case .unavailable(let reason):
            print("\(harness.label): could not repair — \(reason)"); failed = true
        }
    }
    print("restart your agent sessions to load them")
    print("the app keeps using this checkout while it contains the installed build; "
          + "remove \(RulesStore.devSourceURL().path) to use the app's own rules now")
    if failed { exit(1) }

    case "install-skills":
    // The skills' twin of install-hooks: run from the repo root, record
    // skills/ as the source, link every harness on this Mac to it, and put
    // the hq commands on PATH. A worktree is refused for the reason
    // install-hooks refuses one: the recorded path is what the launch repair
    // falls back to, and a worktree's dies with its branch.
    let skillsDir = FileManager.default.currentDirectoryPath + "/skills"
    guard SkillManifest.directoryHoldsEverySkill(skillsDir) else {
        print("run from the repo root: skills/<name>/SKILL.md not found for every skill"); exit(1)
    }
    let cwd = FileManager.default.currentDirectoryPath
    if case .linkedWorktree(let mainCheckout) = HookManifest.checkoutKind(at: cwd),
       !CommandLine.arguments.contains("--from-worktree") {
        print("refusing: this is a git worktree, and skills recorded from one "
              + "break when the branch is removed.")
        if let mainCheckout { print("run it from the main checkout instead:\n  cd \(mainCheckout) && tbase install-skills") }
        print("(--from-worktree overrides, for testing only)")
        exit(1)
    }
    try? skillsDir.write(to: SkillManifest.recordedDirectoryURL, atomically: true, encoding: .utf8)
    try? FileManager.default.createDirectory(at: RulesStore.root, withIntermediateDirectories: true)
    try? cwd.write(to: RulesStore.devSourceURL(), atomically: true, encoding: .utf8)
    let outcomes = SkillManifest.repairAll(desired: skillsDir)
    guard !outcomes.isEmpty else {
        print("no agent directories found (~/.claude, ~/.codex, ~/.config/opencode); nothing to link")
        exit(1)
    }
    var failed = false
    for (target, outcome) in outcomes {
        switch outcome {
        case .healthy: print("\(target.label): already linked at \(target.skillsDir.path)")
        case .repaired(let linked, let retired):
            print("\(target.label): \(linked) linked into \(target.skillsDir.path)"
                  + (retired > 0 ? "; \(retired) hand-installed copies moved to a .before-tbase directory beside where they were" : ""))
        case .unavailable(let reason): print("\(target.label): could not link — \(reason)"); failed = true
        }
    }
    switch SkillManifest.repairShims(source: skillsDir) {
    case .healthy: print("PATH: hq commands already linked in \(SkillManifest.binDirectory.path)")
    case .repaired(let linked, let retired):
        print("PATH: \(linked) command(s) linked in \(SkillManifest.binDirectory.path)"
              + (retired > 0 ? "; \(retired) moved aside" : ""))
    case .unavailable(let reason): print("PATH: could not link — \(reason)"); failed = true
    }
    if failed { exit(1) }

    case "hook-config":
        let hookPath = FileManager.default.currentDirectoryPath + "/hooks/tbase-hook.sh"
        let visualPath = FileManager.default.currentDirectoryPath + "/hooks/visual-output-hook.sh"
        let artifactPath = FileManager.default.currentDirectoryPath + "/hooks/artifact-hook.sh"
        print("""
        Add to ~/.claude/settings.json (merge with existing hooks):

        "Stop": [{"matcher": "", "hooks": [{"type": "command", "command": "\(hookPath)"}]}],
        "Notification": [{"matcher": "", "hooks": [{"type": "command", "command": "\(hookPath)"}]}],
        "UserPromptSubmit": [{"matcher": "", "hooks": [{"type": "command", "command": "\(hookPath)"}]}],
        "SessionStart": [{"matcher": "", "hooks": [{"type": "command", "command": "\(visualPath)"}]}],
        "PostToolUse": [{"matcher": "Write", "hooks": [{"type": "command", "command": "\(artifactPath)"}]}]
        """)

    // MARK: dispatch

    case "targets":
        let enrolment = EnrolmentRegistry()
        guard let claudeLive = ClaudeAgentsCLI().sessions() else {
            print(args.contains("--json") ? "null" : "(liveness probe FAILED — the app is failing open right now)"); break
        }
        // Codex has no probe to fail — its half of this list is whatever
        // `ownership` currently verifies as alive, unconditionally.
        let live = claudeLive + FileSessionOwnershipStore.shared.liveNonRegistrySessions()
        if args.contains("--json") {
            print(ManagerJSON.encode(ManagerJSON.targets(
                store: store, live: live,
                isEnrolled: { enrolment.isEnrolled(sessionId: $0, cwd: $1) })))
            break
        }
        if live.isEmpty { print("(no live sessions)"); break }
        print("\(pad("STATUS", 8))  \(pad("PID", 7))  \(pad("TTY", 14))  \(pad("ENROLLED", 9))  PROJECT")
        for s in live.sorted(by: { ($0.cwd ?? "") < ($1.cwd ?? "") }) {
            let tty = ProcessProbe.tty(of: s.pid) ?? "—"
            let ok = enrolment.isEnrolled(sessionId: s.sessionId, cwd: s.cwd) ? "yes" : "no"
            let project = (s.cwd as NSString?)?.lastPathComponent ?? "—"
            print("\(pad(s.status ?? "?", 8))  \(pad(String(s.pid), 7))  \(pad(tty, 14))  \(pad(ok, 9))  \(project)")
            print("         \(s.sessionId)")
        }

    // The voice a session speaks in, so the manager can read its announcement
    // down the connection and still sound like that agent. Assigned on first
    // use, exactly as it was when the app did the reading — this is the same
    // call, moved to where the bot can reach it.
    case "voice":
        guard args.count > 1 else { usage() }
        let pair: (cloud: String?, system: String?) =
            (try? store.voices(for: args[1], roster: VoiceRoster.load(),
                               systemRoster: VoiceRoster.approvedSystem())) ?? (nil, nil)
        if args.contains("--json") {
            print(ManagerJSON.encode(["cloud": pair.cloud, "system": pair.system] as [String: String?]))
        } else {
            print("cloud: \(pair.cloud ?? "—")  system: \(pair.system ?? "—")")
        }

    case "enrolment":
        let (sessions, prefixes, all) = EnrolmentRegistry().summary()
        print("allowAll: \(all)")
        print("sessions: \(sessions.isEmpty ? "(none)" : sessions.joined(separator: ", "))")
        print("prefixes: \(prefixes.isEmpty ? "(none)" : prefixes.joined(separator: ", "))")

    case "enroll":
        guard args.count > 1 else { usage() }
        let registry = EnrolmentRegistry()
        if args[1] == "--cwd", args.count > 2 {
            try registry.enrol(cwdPrefix: args[2])
            print("enrolled all sessions under \(args[2])")
        } else {
            try registry.enrol(sessionId: args[1])
            print("enrolled session \(args[1])")
        }

    case "send":
        guard args.count > 2 else { usage() }
        let sessionId = args[1]
        let text = args.dropFirst(2).joined(separator: " ")

        // The same per-target selection Coordinator makes: a duplicate
        // sessionId (Claude Code tolerates two processes dual-live on one
        // conversation) resolves to TB's own tmux-owned row when one exists,
        // never an arbitrary one of the two — this CLI is a second real
        // dispatch door onto the same targets, per CLAUDE.md rule 7.
        guard let (live, resolvedPane) = (ClaudeAgentsCLI().sessions() ?? [])
            .preferringTmuxOwned(sessionId: sessionId) else {
            // Not a live Claude Code session — check the ownership record
            // before refusing outright. A real branch, not a fallback
            // guess: TB only ever comes to hold a Codex pid through a
            // resume that already succeeded (`attemptCodexResume`), so a
            // hit here is never inferred the way a hand-started session's
            // liveness would be.
            guard let record = FileSessionOwnershipStore.shared.verifiedCurrent(sessionId: sessionId),
                  record.harness == CodexAdapter().id, let pane = record.pane else {
                print("not dispatched: session is not registered in `claude agents --json`,")
                print("  and TB holds no ownership record for it either (not attached, or the")
                print("  attach exited since). Run  tbase revive \(sessionId)  first.")
                exit(2)
            }
            guard EnrolmentRegistry().isEnrolled(sessionId: sessionId, cwd: record.cwd) else {
                print("not dispatched: session is not enrolled. Run:  tbase enroll \(sessionId)")
                exit(2)
            }
            let target = DispatchTarget(
                kind: .tmux, sessionId: sessionId, pid: record.pid, tty: record.paneTty,
                pane: pane, transcriptPath: CodexRollout.rolloutPath(forSessionId: sessionId),
                label: nil, readinessSource: .rolloutTail,
                promptGlyph: CodexAdapter().capabilities.promptGlyph,
                // Found live, 22 Aug: without this, Codex's own idle hint
                // text reads as someone's unsent message and every
                // dispatch is refused — floorHeld, permanently, on an
                // otherwise-idle composer. See classifyPromptLine's doc
                // comment.
                idlePlaceholder: CodexAdapter().trustPrompt?.settledBannerNeedle,
                // Same refusal the app's own dispatch makes (11 Sep): a pane
                // on Codex's update chooser is never typed into.
                blockingPrompts: CodexAdapter().trustPrompt?.neverAutoAcceptNeedles ?? [])
            report(await TmuxTransport().send(text: text, to: target))
            break
        }
        guard EnrolmentRegistry().isEnrolled(sessionId: sessionId, cwd: live.cwd) else {
            print("not dispatched: session is not enrolled. Run:  tbase enroll \(sessionId)")
            exit(2)
        }
        // FOUND, not derived (codebase audit, 21 Aug): a hand-rolled `/` → `-`
        // encoding lived here and was wrong for exactly this repo's own
        // worktrees — Claude Code also maps `.` → `-`, so a session running
        // under `.claude/worktrees/…` (every session working this arc, per
        // CLAUDE.md rule 5) resolved to a path that does not exist. The text
        // still landed; delivery just could never confirm it, burning every
        // retry and the extra one-Return attempt each time before timing out.
        // See TranscriptArchive.transcriptPath's own doc for why this must
        // never be reproduced by hand a second time.
        let transcript = TranscriptArchive.transcriptPath(forSessionId: sessionId)

        if live.isBackground {
            print("not dispatched: this is a first-party background session")
            print("  (claude --bg-pty-host) with no tab and no supported input channel.")
            exit(2)
        }
        // Reused from selection above rather than re-resolved: two live
        // lookups for the same pid, moments apart, can disagree if a pane
        // closes in between (the 19 Aug misfire's shape).
        var pane = resolvedPane
            ?? TmuxOwnership.pane(forSessionId: live.sessionId, pid: live.pid)
        var dispatchPid = live.pid
        if pane == nil, let cwd = live.cwd {
            // Same transfer the real app's `Coordinator.dispatch` makes —
            // this CLI is a second real dispatch door onto the same
            // targets (CLAUDE.md rule 7), not a lesser one, so a
            // hand-started session gets the same ownership TRANSFER here,
            // not a different refusal.
            if let transferred = SessionLauncher.OwnershipTransfer.toTmux(
                sessionId: sessionId,
                // `live` came from `ClaudeAgentsCLI`, so this session is a
                // Claude Code one by construction; Codex targets never reach
                // this branch. Named rather than defaulted, because a default
                // here is exactly what ended a session with the wrong binary.
                launch: HarnessLaunch.forExistingSession(sessionId),
                directory: cwd) {
                pane = transferred.pane
                dispatchPid = transferred.pid
            }
        }
        guard let pane else {
            print("not dispatched: tmux is unavailable for this session (no pane, and "
                + "resuming one under tmux failed)")
            exit(2)
        }
        let target = DispatchTarget(
            kind: .tmux,
            sessionId: sessionId, pid: dispatchPid, tty: ProcessProbe.tty(of: dispatchPid),
            pane: pane, transcriptPath: transcript, label: live.name,
            readinessSource: .claudeAgents)
        report(await TmuxTransport().send(text: text, to: target))

    case "send-raw-tmux":
        // The tmux twin of send-raw, and what scripts/test-dispatch-tmux.sh
        // drives: <pid> <pane-id> <transcript> <text…> against the app's own
        // socket (TB_TMUX_SOCKET overrides for throwaway drill servers).
        guard args.count > 4, let pid = Int(args[1]) else { usage() }
        let socket = ProcessInfo.processInfo.environment["TB_TMUX_SOCKET"] ?? Tmux.socketName
        let pane = TmuxPaneAddress(socketName: socket, paneId: args[2],
                                   sessionName: "harness", paneTty: "")
        let target = DispatchTarget(
            kind: .tmux, sessionId: "harness-\(pid)", pid: pid, pane: pane,
            transcriptPath: args[3], label: "test harness", readinessSource: .processAlive)
        // The drill's own eyes. Without this, a failing send in
        // test-dispatch-tmux.sh reports only its outcome, and working out WHY
        // meant adding a print, rebuilding, and hoping the flake recurred —
        // which is how three rounds of timeout-tuning got argued from noise.
        // stderr, so the drill's stdout parsing is untouched.
        if ProcessInfo.processInfo.environment["TB_TRACE"] != nil {
            TmuxTransport.trace = { line in
                FileHandle.standardError.write(Data(("trace: " + line + "\n").utf8))
            }
        }
        report(await TmuxTransport().send(text: args.dropFirst(4).joined(separator: " "), to: target))

    // MARK: summarize

    case "set-key":
        guard args.count > 1, let key = Secrets.Key(rawValue: args[1] + "-api-key")
            ?? Secrets.Key.allCases.first(where: { $0.rawValue.hasPrefix(args[1]) })
        else {
            print("usage: tbase set-key <anthropic|elevenlabs|assemblyai>")
            exit(1)
        }
        let value: String
        if args.count > 3, args[2] == "--from-env" {
            // Lets a secret broker inject the value (e.g.
            //   claude-secrets run --inject NAME=VD_KEY -- tbase set-key anthropic --from-env VD_KEY)
            // so it never appears in argv, in a terminal, or in scrollback.
            guard let injected = ProcessInfo.processInfo.environment[args[3]], !injected.isEmpty else {
                print("environment variable \(args[3]) is empty or unset")
                exit(1)
            }
            value = injected
        } else {
            // getpass keeps the value off the terminal and out of any process argv.
            guard let entered = getpass("Paste \(key.rawValue) (input hidden): ").map({ String(cString: $0) }),
                  !entered.isEmpty
            else { print("nothing entered"); exit(1) }
            value = entered
        }
        try Secrets.write(key, value: value)
        print("stored \(key.rawValue) in the login keychain (service: \(Secrets.service))")

    case "replay-log":
        // tbase replay-log [N] [--seed S] [--since YYYY-MM-DD]
        //
        // Replay N random REAL summariser calls under THIS build's system
        // prompt. The user prompt is the context production actually
        // compiled for that turn, read back verbatim from the model-call
        // log; the system prompt is compiled here from Summarizer.swift; the
        // call is the production call (`complete`), not logged. Output is
        // JSON on stdout: per turn, the exact input, the historical response
        // (what the prompt of that day produced) and the fresh one.
        let n = args.count > 1 ? Int(args[1]) ?? 10 : 10
        var seed: UInt64 = 7
        if let i = args.firstIndex(of: "--seed"), i + 1 < args.count { seed = UInt64(args[i + 1]) ?? 7 }
        var since = "2026-09-07"
        if let i = args.firstIndex(of: "--since"), i + 1 < args.count { since = args[i + 1] }
        // --dry: compile the prompts for the picked turns and print them, no
        // model call. The point of the command is to READ what the model
        // receives; that should not cost ten calls.
        let dry = args.contains("--dry")
        guard let raw = try? String(contentsOf: ModelCallLog.url, encoding: .utf8) else {
            print("no model-call log at \(ModelCallLog.url.path)"); break
        }
        var pool: [LoggedCall] = []
        for line in raw.split(separator: "\n") {
            guard let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let at = d["at"] as? String, at >= since,
                  (d["status"] as? Int) == 200,
                  let user = d["user"] as? String, let system = d["system"] as? String,
                  let response = d["response"] as? String,
                  user.hasPrefix("Project: "),
                  // A digit-grounding retry carries a corrective note; the
                  // first attempt is the turn, the retry is a repair of it.
                  !user.contains("Your previous reply spoke the number")
            else { continue }
            pool.append(LoggedCall(at: at, user: user, system: system, response: response))
        }
        // --at T1,T2,...: exactly these calls, by their log timestamp, in
        // that order. A seeded shuffle over a pool that keeps growing picks
        // different turns tomorrow; a list of timestamps picks the same ones.
        var picked: [LoggedCall]
        if let i = args.firstIndex(of: "--at"), i + 1 < args.count {
            let wanted = args[i + 1].split(separator: ",").map(String.init)
            picked = wanted.compactMap { at in pool.first { $0.at == at } }
        } else {
            var rng = SeededGenerator(seed: seed)
            picked = Array(pool.shuffled(using: &rng).prefix(n))
        }
        FileHandle.standardError.write(Data("pool \(pool.count) calls since \(since); replaying \(picked.count), seed \(seed)\n".utf8))
        // The rung a pasted key would use today: OpenRouter when its key is
        // stored, the Anthropic key otherwise.
        let openRouter = OpenRouterSummaryProvider()
        let anthropic = AnthropicSummaryProvider()
        @Sendable func replay(system: String, user: String) async throws -> AnthropicSummaryProvider.Completion {
            openRouter.isConfigured
                ? try await openRouter.complete(system: system, user: user, log: false)
                : try await anthropic.complete(system: system, user: user, log: false)
        }
        let encoder = JSONEncoder()
        func dict(_ brief: SessionBrief?) -> Any {
            guard let brief, let data = try? encoder.encode(brief),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { return NSNull() }
            return obj
        }
        var out: [[String: Any]] = []
        for (i, call) in picked.enumerated() {
            let label = call.user.split(separator: "\n", maxSplits: 1).first
                .map { String($0.dropFirst("Project: ".count)) } ?? "?"
            let marker = "The agent's final message this turn:\n"
            let source = call.user.range(of: marker).map { String(call.user[$0.upperBound...]) } ?? call.user
            let request = SummaryRequest(lastAssistantMessage: source, projectLabel: label)
            let system = AnthropicSummaryProvider.systemPrompt(projectLabel: label)
            let historicalText = call.responseText
            let historical = try? AnthropicSummaryProvider.parse(historicalText, request: request)
            var fresh: [String: Any] = [:]
            if dry {
                fresh = ["skipped": true]
            } else {
                do {
                let completion = try await replay(system: system, user: call.user)
                let brief = try? AnthropicSummaryProvider.parse(completion.text, request: request)
                fresh = ["text": completion.text, "brief": dict(brief), "elapsedMs": completion.elapsedMs]
                FileHandle.standardError.write(Data("\(i + 1)/\(picked.count) \(label) \(completion.elapsedMs)ms\n".utf8))
            } catch {
                fresh = ["error": "\(error)"]
                FileHandle.standardError.write(Data("\(i + 1)/\(picked.count) \(label) FAILED \(error)\n".utf8))
            }
            }
            out.append([
                "index": i + 1, "at": call.at, "projectLabel": label,
                "user": call.user,
                "system": system,
                "historicalSystem": call.system,
                "historicalSystemChanged": call.system != system,
                "historical": ["text": historicalText, "brief": dict(historical)],
                "fresh": fresh,
            ])
        }
        let result: [String: Any] = [
            "seed": seed, "since": since, "poolSize": pool.count,
            "systemPrompt": AnthropicSummaryProvider.systemPrompt(projectLabel: "{project_label}"),
            "model": openRouter.isConfigured ? openRouter.model : anthropic.model,
            "turns": out,
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        print(String(data: data, encoding: .utf8) ?? "{}")

    case "summarize":
        guard args.count > 1 else { usage() }
        let text = args.dropFirst().joined(separator: " ")
        let summary = await SummarizerChain().summarize(
            SummaryRequest(lastAssistantMessage: text, projectLabel: "scratch"))
        print("[\(summary.provider), \(summary.latencyMs)ms, \(summary.spoken.wordCount) words]")
        print(summary.spoken.text)
        if !summary.spoken.redactions.isEmpty {
            print("redacted: \(Set(summary.spoken.redactions).sorted().joined(separator: ", "))")
        }

    case "summarize-corpus":
        let n = args.count > 1 ? Int(args[1]) ?? 10 : 10
        let showInput = args.contains("--show-input")
        let speakIt = args.contains("--speak")
        let samples = TranscriptArchive.recentSamples(limit: n)
        guard !samples.isEmpty else { print("no archived transcripts found"); break }

        let chain = SummarizerChain()
        var overBudget = 0, withRedactions = 0, totalWords = 0, totalMs = 0
        print("running \(samples.count) real transcripts through the summarizer\n")

        for sample in samples {
            let summary = await chain.summarize(SummaryRequest(
                lastAssistantMessage: sample.lastAssistantMessage,
                projectLabel: sample.projectLabel,
                firstUserMessage: sample.firstUserMessage,
                gitBranch: sample.gitBranch))
            let w = summary.spoken.wordCount
            totalWords += w
            totalMs += summary.latencyMs
            if w > SpokenTextSanitizer.maxWords { overBudget += 1 }
            if !summary.spoken.redactions.isEmpty { withRedactions += 1 }

            // ~13s of speech at 35 words; scale linearly from the measured rate.
            let seconds = Double(w) * 0.39

            if showInput {
                print(String(repeating: "─", count: 100))
                print("PROJECT  \(sample.projectLabel)   (\(sample.lastAssistantMessage.count) chars in)")
                print("")
                print("INPUT — the agent's final message:")
                let input = sample.lastAssistantMessage
                let shown = input.count > 900 ? String(input.prefix(900)) + "\n[… \(input.count - 900) more chars]" : input
                for line in shown.split(separator: "\n", omittingEmptySubsequences: false) {
                    print("  \(line)")
                }
                print("")
                print("OUTPUT — \(w) words, ~\(String(format: "%.0f", seconds))s spoken, \(summary.latencyMs)ms, via \(summary.provider):")
                print("  \(summary.spoken.text)")
                if !summary.spoken.redactions.isEmpty {
                    print("  redacted: \(Set(summary.spoken.redactions).sorted().joined(separator: ", "))")
                }
                print("")
            } else {
                // Render the actual audio to get a real duration, not an estimate —
                // "how long does this take to say" is the whole question.
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("vd-\(UUID().uuidString).aiff")
                let say = Process()
                say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                say.arguments = ["-r", "200", "-o", tmp.path, summary.spoken.text]
                try? say.run(); say.waitUntilExit()
                var spokenSeconds = "?"
                let info = Process()
                info.executableURL = URL(fileURLWithPath: "/usr/bin/afinfo")
                info.arguments = [tmp.path]
                let pipe = Pipe(); info.standardOutput = pipe; info.standardError = Pipe()
                try? info.run()
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                info.waitUntilExit()
                if let line = out.split(separator: "\n").first(where: { $0.contains("estimated duration") }),
                   let value = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces).split(separator: " ").first {
                    spokenSeconds = String(format: "%.1f", Double(value) ?? 0)
                }
                try? FileManager.default.removeItem(at: tmp)

                print("── \(sample.projectLabel)  ·  \(w) words, \(spokenSeconds)s to say, \(summary.latencyMs)ms to generate")
                if let recap = summary.brief.recap {
                    print("   RECAP:    \(recap)   [\(recap.split(separator: " ").count)w]")
                }
                if let proposal = summary.brief.proposal {
                    print("   PROPOSAL: \(proposal)   [\(proposal.split(separator: " ").count)w]")
                }
                if summary.brief.recap == nil {
                    print("   HEARD:    \(summary.spoken.text)")
                }
                print("   card:     " + summary.brief.cardLines()
                    .filter { $0.0 != "topic" }
                    .map { "\($0.0)=\($0.1)" }.joined(separator: " · "))
                if speakIt {
                    let voice = await SpeechChain(preferred: ElevenLabsSpeechProvider())
                        .speak(summary.spoken)
                    print("   → spoken via \(voice)")
                }
                print("")
            }
        }

        print("")
        print("mean \(totalWords / samples.count) words (~\(String(format: "%.0f", Double(totalWords) / Double(samples.count) * 0.39))s), \(totalMs / samples.count)ms")
        print("over budget: \(overBudget)/\(samples.count)   needed redaction: \(withRedactions)/\(samples.count)")

    // MARK: speech + gate

    case "speak":
        // `--voice` and `--system-voice` name the session's PAIR, which is the
        // only way to exercise routing from outside the app. A 13 Aug commit
        // message claimed `tbase speak --voice <apple id>` proved a local voice
        // stayed local; there was no such flag, and the words landed in the
        // spoken text instead — so the claim rested on an instrument that did not
        // exist. It does now.
        guard args.count > 1 else { usage() }
        var words: [String] = []
        var voice: String?
        var systemVoice: String?
        var rest = Array(args.dropFirst())
        while let head = rest.first {
            rest.removeFirst()
            switch head {
            case "--voice" where !rest.isEmpty: voice = rest.removeFirst()
            case "--system-voice" where !rest.isEmpty: systemVoice = rest.removeFirst()
            case "--voice", "--system-voice":
                print("\(head) needs a voice id"); exit(2)
            default: words.append(head)
            }
        }
        guard !words.isEmpty else { usage() }
        let spoken = SpokenTextSanitizer().sanitize(words.joined(separator: " "))
        print("[\(spoken.wordCount) words, ~\(String(format: "%.0f", Double(spoken.wordCount) * 0.39))s]")
        print(spoken.text)
        if let voice { print("cloud voice:  \(voice)") }
        if let systemVoice { print("system voice: \(systemVoice)") }
        // The chain's own commentary, which `tbase` never wired — so the CLI
        // could tell you WHAT spoke and never WHY. Testing a fallback without
        // it means reading a provider name and inferring the rest.
        ElevenLabsSpeechProvider.trace = { print("  \($0)") }
        let start = Date()
        let used = await SpeechChain(preferred: ElevenLabsSpeechProvider())
            .speak(spoken, voice: voice, systemVoice: systemVoice)
        print("spoken via \(used) in \(Int(Date().timeIntervalSince(start) * 1000))ms")

    case "gate":
        let decision = InterruptGate().evaluate()
        print("allowed:      \(decision.allowed)")
        print("reason:       \(decision.reason)")
        print(String(format: "idle:         %.1fs", decision.idleSeconds))
        print("frontmost:    \(decision.frontmostApp ?? "unknown")")
        print("screenLocked: \(decision.screenLocked)")
        


    case "gate-watch":
        // Log-only observation. Records what the gate WOULD decide, and acts on
        // nothing — thresholds picked in the abstract are usually wrong, so this
        // runs for a day before the gate is allowed to suppress anything.
        let seconds = args.count > 1 ? Double(args[1]) ?? 3600 : 3600
        let gate = InterruptGate()
        let log = GateObservationLog()
        let deadline = Date().addingTimeInterval(seconds)
        print("observing for \(Int(seconds))s, sampling every 15s -> \(log.url.path)")
        print("(nothing is suppressed; this only records what would have happened)")
        var samples = 0, wouldAllow = 0
        while Date() < deadline {
            let d = gate.evaluate()
            log.record(d, context: "watch")
            samples += 1
            if d.allowed { wouldAllow += 1 }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        }
        print("\(samples) samples, would have allowed \(wouldAllow) (\(samples > 0 ? wouldAllow * 100 / samples : 0)%)")

    case "gate-report":
        let log = GateObservationLog()
        guard let raw = try? String(contentsOf: log.url, encoding: .utf8), !raw.isEmpty else {
            print("no observations yet — run `tbase gate-watch` first")
            break
        }
        var total = 0, allowed = 0
        var reasons: [String: Int] = [:]
        var apps: [String: Int] = [:]
        for line in raw.split(separator: "\n") {
            guard let d = line.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            total += 1
            if (o["allowed"] as? Bool) == true { allowed += 1 }
            reasons[(o["reason"] as? String) ?? "?", default: 0] += 1
            if let a = o["frontmostApp"] as? String, !a.isEmpty { apps[a, default: 0] += 1 }
        }
        print("\(total) observations, \(allowed) would have been allowed (\(total > 0 ? allowed * 100 / total : 0)%)")
        print("\nveto reasons:")
        for (r, n) in reasons.sorted(by: { $0.value > $1.value }).prefix(6) { print("  \(pad(String(n), 6)) \(r)") }
        print("\nfrontmost apps:")
        for (a, n) in apps.sorted(by: { $0.value > $1.value }).prefix(6) { print("  \(pad(String(n), 6)) \(a)") }

    // MARK: transcription

    case "transcribe":
        guard args.count > 1 else { usage() }
        let url = URL(fileURLWithPath: args[1])
        AppleSpeechRecovery.trace = { print("  apple-speech: \($0)") }
        // Provider filters, born of the 12 Aug truncation: the chain's order
        // hid each rung's individual behaviour — OpenAI answered every probe
        // short enough to check, so the Apple floor's 60-second stop was never
        // once seen until it was the last rung standing under a 27-minute
        // recording. A rung you cannot exercise alone is a rung you know
        // nothing about.
        AssemblyAIFileRecovery.trace = { print("  assemblyai-file: \($0)") }

        // --churn recreates the 12 Aug interference in-process while the
        // chain runs: brief (~120ms) input-engine opens on a cadence — the
        // arm window's mic, which opened twice during the incident's
        // recognition — over a continuously rendering silent output, which
        // is what the TTS was doing. The recogniser stopped at 60.21s of
        // 1690.86s under two such opens in 27 minutes; this cycles every 8
        // SECONDS, so a floor that survives here has survived far worse
        // than the field. The lab for "can't we force that fallback?".
        var churn: Task<Void, Never>?
        if args.contains("--churn") {
            let out = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: args[1]))
            out?.volume = 0
            out?.numberOfLoops = -1
            out?.play()
            print("churn: silent output \(out == nil ? "FAILED" : "rendering"), "
                + "input engine cycling every 8s")
            churn = Task.detached {
                var cycles = 0
                while !Task.isCancelled {
                    // No tap: installTap races the very format churn this
                    // harness generates and aborts the process on the ObjC
                    // exception (crashed cycle 4 of the first run). Opening
                    // the input HAL device is the churn; a muted passthrough
                    // is enough to make the engine start it.
                    let engine = AVAudioEngine()
                    let input = engine.inputNode
                    if input.outputFormat(forBus: 0).sampleRate > 0 {
                        engine.connect(input, to: engine.mainMixerNode, format: nil)
                        engine.mainMixerNode.outputVolume = 0
                        try? engine.start()
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        engine.stop()
                        cycles += 1
                        print("  churn: input engine cycle \(cycles)")
                    } else {
                        print("  churn: input unavailable")
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                    }
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                }
                _ = out
            }
        }
        defer { churn?.cancel() }

        let chain: RecoveryChain
        if args.contains("--apple-only") {
            chain = RecoveryChain(providers: [AppleSpeechRecovery()])
        } else if args.contains("--openai-only") {
            chain = RecoveryChain(providers: [OpenAIRecovery()])
        } else if args.contains("--assemblyai-only") {
            chain = RecoveryChain(providers: [AssemblyAIFileRecovery()])
        } else {
            chain = RecoveryChain()
        }
        print("providers: " + chain.providers
            .map { "\($0.name)\($0.isConfigured ? "" : " (unconfigured)")" }
            .joined(separator: " → "))
        let start = Date()
        let outcome = await chain.transcribe(fileAt: url)
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        for attempt in outcome.attempts { print("  \(attempt)") }
        if let result = outcome.result {
            print("\n[\(result.provider), \(result.finality.rawValue), \(ms)ms]")
            print(result.text)
        } else if outcome.disposition == .noSpeechDetected {
            print("\nNo speech detected. The recording is unchanged. [\(ms)ms]")
            exit(6)
        } else {
            print("\nno provider succeeded — \(outcome.lastFailure.map { "\($0)" } ?? "unknown")")
            print("The audio is untouched; retry with `tbase retry-failed` once a provider is available.")
            exit(6)
        }

    case "lexicon":
        // What the app is actually biasing toward right now. A vocabulary
        // feature nobody can inspect is a vocabulary feature nobody can trust.
        let lex = Lexicon.harvest(store: store)
        print("\(lex.terms.count) term(s), priority order "
              + "(callsigns and project labels first, then recency-weighted):")
        for (i, term) in lex.terms.enumerated() {
            print(String(format: "  %3d. %@", i + 1, term))
        }
        if args.count > 1 {
            let needle = args[1].lowercased()
            let hit = lex.terms.first { $0.lowercased() == needle }
            print("\n\"\(args[1])\": \(hit != nil ? "PRESENT as \"\(hit!)\"" : "ABSENT")")
        }

    case "transcribe-stream":
        // Chunk a saved recording through the AssemblyAI streaming provider in
        // pseudo-realtime — verification of the live path without a live mic.
        // The file-based chain is untouched by design: in the app this provider
        // only ever runs ALONGSIDE the always-saved audio file.
        guard args.count > 1 else { usage() }
        AssemblyAIStreaming.trace = { print("  assemblyai: \($0)") }
        StreamedUtterance.trace = { print("  stream: \($0)") }
        var provider = AssemblyAIStreaming()
        // `--model X` drives another model through the real client path: the
        // A/B control for "is the promoted default still safe", and the only
        // way to exercise the coverage guard against a live server.
        if let i = args.firstIndex(of: "--model"), args.indices.contains(i + 1) {
            provider.speechModel = args[i + 1]
        }
        guard provider.isConfigured else {
            print("assemblyai key is not configured — run: tbase set-key assemblyai")
            exit(2)
        }
        let fileURL = URL(fileURLWithPath: args[1])
        guard let pcm = BuddyPCM16Converter.pcm16Data(contentsOf: fileURL) else {
            print("could not read audio at \(fileURL.path)")
            exit(1)
        }
        // `--no-lexicon` is the A/B control: the same audio through the same
        // provider with the vocabulary withheld, which is the only way to say
        // what the lexicon is actually worth rather than assuming it works.
        let withoutLexicon = args.contains("--no-lexicon")
        let lexicon = withoutLexicon ? Lexicon(terms: []) : Lexicon.harvest(store: store)
        let keyterms = AssemblyAIStreaming.keyterms(from: lexicon.terms)
        print("streaming \(String(format: "%.1f", Double(pcm.count) / 32_000))s of audio "
              + "with \(keyterms.count) keyterm(s)")

        let stream = StreamedUtterance(
            provider: provider, lexicon: lexicon.terms,
            onPartial: { print("  partial: \($0)") })
        await stream.start()

        // 100ms feeds by default, paced near realtime as the API asks for
        // pre-recorded audio — faster makes Turn boundaries unreliable.
        // `--chunk-ms N` overrides the FEED cadence to replay a capture
        // stack's real delivery (the AUHAL render callback hands ~10ms — the
        // 12 Aug outage's cadence); whatever is fed, the session owns the
        // wire's 50–1000ms contract and re-chunks before sending.
        let chunkMs = args.firstIndex(of: "--chunk-ms")
            .flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil } ?? 100
        let chunkBytes = max(2, chunkMs * 32)  // 16kHz PCM16: 32 bytes/ms
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + chunkBytes, pcm.count)
            stream.feed(pcm16: pcm.subdata(in: offset..<end))
            offset = end
            try? await Task.sleep(nanoseconds: UInt64(chunkMs) * 900_000)
        }
        let finalStarted = Date()
        if let result = await stream.finish(timeout: 15) {
            let waitMs = Int(Date().timeIntervalSince(finalStarted) * 1000)
            print("\n[\(result.provider), \(result.finality.rawValue), final \(waitMs)ms after end-of-audio]")
            print(result.text)
        } else if let provider = stream.noSpeechProvider {
            let waitMs = Int(Date().timeIntervalSince(finalStarted) * 1000)
            print("\n[\(provider), no_speech_detected; final \(waitMs)ms after end-of-audio; no automatic file recovery]")
            exit(6)
        } else {
            print("\nstream produced no trustworthy final — in the app this utterance")
            print("falls back to the file-based recovery chain (the audio is always saved first).")
            exit(6)
        }

    case "retry-failed":
        let recovered = try await store.retryFailedTranscriptions()
        if recovered.isEmpty { print("nothing to recover"); break }
        for u in recovered {
            print("recovered \(u.id) via \(u.transcriptProvider ?? "?"): \(truncate(u.transcriptText, 70))")
        }

    default:
        usage()
    }
} catch {
    FileHandle.standardError.write("tbase: \(error)\n".data(using: .utf8)!)
    exit(1)
}
