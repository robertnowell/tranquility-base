import Foundation

/// The reply half of `Coordinator` — target resolution, submit/confirm/
/// cancel, and dispatch — split out 23 Aug for the same navigability
/// reason as `Coordinator+Announcer.swift`; see that file's doc comment.
extension Coordinator {
    // MARK: - Reply target
    //
    // Derived, never stored. The reply goes to the session that most recently spoke
    // to you, which is the only binding a person would intuit — and deriving it from
    // `announcedAtMs` means it survives an app restart for free, with no extra state
    // that could disagree with the queue.

    /// The session you last actually heard from — never merely the last one we
    /// tried to read out.
    ///
    /// This routed a reply into the wrong terminal. The old rule took the most
    /// recent event whose status was `announced`, which silently skipped over any
    /// newer announcement that had failed or been cut off. So a failed announcement
    /// for session B left session A — minutes older, and no longer what you were
    /// answering — as the target, and your words were typed into it.
    ///
    /// The rule now: take the most recent announcement ATTEMPT, whether or not it
    /// succeeded, and offer it only if it was OPENED — audio reached you and
    /// either finished or you stopped it (13 Aug; "to the end" before that).
    /// Stopping part-way and replying is the normal gesture, and the session
    /// you just walked out of is exactly the one your words belong to. A
    /// failed attempt — no sound, or audio that stopped itself — still blocks
    /// replies rather than deferring to a stale one. Refusing is recoverable;
    /// typing into the wrong session is not.
    public func replyTarget() throws -> WaitingSession? {
        // The session you last heard from, and only while that is still true.
        //
        // This used to scan for the most recent `announced` row, which silently
        // stepped over a NEWER announcement that had failed — and routed a reply
        // into a terminal the user was not talking to. Now it is the cursor: the
        // last thing opened, valid only while it is still that
        // session's latest event. If a newer turn has arrived since, there is no
        // target, because you have not heard the thing you would be answering.
        let cutoff = Int64(Date().addingTimeInterval(-replyWindow).timeIntervalSince1970 * 1000)
        return try store.mostRecentlyHeard(since: cutoff)
    }

    // MARK: - Reply

    public enum ReplyOutcome: Sendable {
        // `pid` is the pid dispatch actually used — after an ownership
        // transfer (`resumeTwin`) this is the NEW process, not whatever was
        // live when the reply started. Carried so the caller can push it
        // back to the panel's own target (`StatusHUD.attachLivePid`); before
        // this, a successful dispatch through a transfer left GO TO AGENT
        // pointed at the pid the transfer had just, on purpose, ended
        // (found live, 23 Aug).
        case dispatched(text: String, latencyMs: Int, sessionId: String, pid: Int?)
        /// Typed into a session that was mid-turn; it sends when that turn ends.
        case queued(text: String, sessionId: String, pid: Int?)
        case transcriptionFailed(utteranceId: String)
        case noTarget
        /// Transcribed and about to be sent unless the user intervenes.
        case readyToSend(utteranceId: String, text: String, label: String, sessionId: String)
        case sessionNotReady(Readiness)
        case dispatchFailed(DispatchFailure, utteranceId: String)
        /// A stale timer or repeated callback reached the delivery door after
        /// another caller had already claimed this utterance. Nothing was sent.
        case duplicateSuppressed(utteranceId: String)
    }

    /// Persist the audio, transcribe it, and route the result to whichever session
    /// last spoke. Ordering is the same invariant as everywhere else: the recording
    /// is durable before anything else is attempted, so every failure below this
    /// line is recoverable rather than lossy.
    /// `to:` overrides the derived target for replies that arrive with their own
    /// addressing — a deep link from an HTML review page names the session it is
    /// about, and that beats "whatever you heard last". The session must still
    /// exist in the log; an unknown id refuses rather than guessing.
    /// The remote half, which is the same five steps with none of the process
    /// archaeology: claim the utterance, ask the provider, record what it said.
    private func dispatchRemote(
        utterance: inout Utterance, text: String, target: WaitingSession,
        transport: any DispatchTransport
    ) async throws -> ReplyOutcome {
        let dispatchTarget = DispatchTarget(
            kind: .remote,
            sessionId: target.sessionId,
            label: target.callsign ?? target.projectLabel,
            readinessSource: .provider)

        utterance.targetKind = .remote
        utterance.targetSessionId = target.sessionId
        try store.update(utterance: utterance)

        // Readiness FIRST, so a refusal costs nothing and says why. The local
        // path does the same; the difference is only where the answer comes
        // from.
        let readiness = await transport.readiness(for: dispatchTarget)
        switch readiness {
        case .ready, .busy, .waiting:
            break
        default:
            // The provider says not now. `deferred` carries the reason to the
            // card, which is the whole point of surfacing it rather than
            // retrying into silence.
            attachments.resolve(utteranceId: utterance.id, landed: false)
            try store.update(utterance: utterance)
            return .sessionNotReady(readiness)
        }

        if let failure = attachments.persistenceError { throw AccountConfigurationError.invalid(failure) }
        switch await transport.send(text: text, to: dispatchTarget) {
        case .confirmed(let latencyMs):
            attachments.resolve(utteranceId: utterance.id, landed: true)
            Coordinator.noteContinuation(text, sessionId: target.sessionId)
            utterance.status = .confirmed
            utterance.confirmedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            try store.update(utterance: utterance)
            return .dispatched(text: text, latencyMs: latencyMs,
                               sessionId: target.sessionId, pid: nil)
        case .queued:
            attachments.resolve(utteranceId: utterance.id, landed: true)
            Coordinator.noteContinuation(text, sessionId: target.sessionId)
            utterance.status = .confirmed
            try store.update(utterance: utterance)
            return .queued(text: text, sessionId: target.sessionId, pid: nil)
        case .deferred(let why):
            // BUSY REACHES THE USER. A provider that refused a follow-up while
            // its agent works must say so; silence reads as the words having
            // landed. `sessionNotReady` is the case the card already knows how
            // to speak, so this needs no new surface.
            attachments.resolve(utteranceId: utterance.id, landed: false)
            try store.update(utterance: utterance)
            return .sessionNotReady(why)
        case .failed(let failure):
            attachments.resolve(utteranceId: utterance.id, landed: false)
            utterance.status = .dispatchFailed
            utterance.lastError = "\(failure)"
            try store.update(utterance: utterance)
            // Carries its reason, both streams (ruling, 11 Sep).
            Failures.report(.deliveryFailed, reason: "remote dispatch: \(failure)")
            return .dispatchFailed(failure, utteranceId: utterance.id)
        }
    }

    /// `streamed:` is an optional live-transcription final captured while the
    /// user was speaking (`StreamedUtterance.finish`). Nil — the only value the
    /// app passes until streaming is wired — keeps this path byte-identical to
    /// before; a trustworthy final skips the recovery pass, nothing else changes.
    /// `utteranceId:` pre-mints the row's id (see `captureAndTranscribe`), so
    /// the panel's retry can retire the attempt this call created if a human
    /// supersedes it mid-transcription.
    public func submitReply(
        pcm16: Data, sampleRate: Double = 16000, to sessionId: String? = nil,
        streamed: TranscriptionResult? = nil, streamHadRecognizedText: Bool = false,
        streamNoSpeechProvider: String? = nil, preWritten: URL? = nil,
        utteranceId: String? = nil
    ) async throws -> ReplyOutcome {
        let target: WaitingSession?
        if let sessionId {
            target = try store.knownSession(sessionId)
        } else {
            target = try replyTarget()
        }
        guard let target else { return .noTarget }

        // The turn this reply answers, bound NOW. The target is the session's
        // latest event at the moment the user spoke; a newer turn can land
        // during the undo window and move `latestId`, and the quote the agent
        // receives (`HeardContext`) must be of the turn the user heard, not of
        // one they have not. Text key, not rowid: `eventId` is a foreign key
        // onto `events.id`. Nil when the rowid has no row, which only a
        // fixture can arrange; the note is then simply absent.
        let heardEventId = try store.eventId(forRowid: target.latestId)
        var utterance = try await store.captureAndTranscribe(
            pcm16: pcm16, sampleRate: sampleRate, chain: recovery, eventId: heardEventId,
            streamed: streamed, streamHadRecognizedText: streamHadRecognizedText,
            streamNoSpeechProvider: streamNoSpeechProvider, preWritten: preWritten, utteranceId: utteranceId)

        guard utterance.status == .transcribed, let text = utterance.transcriptText else {
            return .transcriptionFailed(utteranceId: utterance.id)
        }

        // Stop here. Dispatch is the caller's next step, after an undo window.
        //
        // A confirmation you must approve is a toll on the common case, where the
        // transcript is fine and you want it sent. An undo window costs nothing
        // when it is right and everything it needs to when it is wrong — and it
        // subsumes enrolment, since choosing to let it send IS the consent.
        utterance.status = .ready
        utterance.targetSessionId = target.sessionId
        try store.update(utterance: utterance)
        Coordinator.trace?(
            "replyTarget resolved: session=\(target.sessionId) label=\(target.projectLabel) "
            + "cwd=\(target.cwd ?? "-") event=\(target.latestId)")
        // The message tray's capture close: staged fragments bind to THIS
        // utterance and leave the chips. The text the undo window shows is
        // the text that will be typed, so the disclosure IS
        // the message. Composed here and again at confirm, never by mutating
        // the transcript: transcriptText stays the record of what was heard,
        // and a cancel has nothing to restore because nothing was overwritten.
        let carrying = attachments.snapshot(
            session: target.sessionId, utteranceId: utterance.id)
        if !carrying.isEmpty {
            Coordinator.trace?("tray: \(carrying.count) fragment(s) riding \(utterance.id.prefix(8))")
        }
        return .readyToSend(
            utteranceId: utterance.id,
            text: outgoingText(for: utterance, transcript: text, fragments: carrying),
            // The name the grid shows, not the folder the session happens to
            // sit in. `projectLabel` is the raw last path component of the
            // cwd, so a session in `.claude/worktrees/arc-work` was announced
            // as "arc-work" — a string that appears on no other surface and
            // that the user had, correctly, never seen before. Reported 26
            // Aug: "I don't know what arc-work is; that's an internal call
            // sign we don't show anywhere."
            //
            // `tabDisplayName` is the resolution the grid and Past Agents
            // already use, and its own doc comment claims to be the one every
            // displayed identity goes through — which was true everywhere
            // except the reply path.
            label: GridAssembler.tabDisplayName(
                for: target,
                live: (agents.sessions() ?? []).first { $0.sessionId == target.sessionId }),
            sessionId: target.sessionId)
    }

    /// A reply with no audio: what was typed on the card, and whatever the
    /// tray is holding (ruled 15 Sep: "if I start typing, I would just love
    /// for that to be received"; "when there's an attachment, that should
    /// bring up the Send button"). Same shape as `submitReply`'s ready
    /// outcome, so the app sends it through the same door: the row is
    /// `.ready`, bound to the turn the user heard, and the staged fragments
    /// ride it. `text` may be empty when only attachments are going; the
    /// composition then IS the fragments. Nothing when both are empty: a
    /// Send with nothing in it is a press with no meaning.
    /// Which staged fragments ride a typed reply.
    public enum TrayScope: Sendable {
        /// The target session's own chips: the panel's Send.
        case session
        /// Everything in the tray, whichever agent it was staged against: a
        /// send the hands-free manager makes for the developer (ruled 22 Sep).
        case developer
    }

    public func submitTypedReply(text: String, to sessionId: String,
                                 tray: TrayScope = .session,
                                 provider: String = "typed") async throws -> ReplyOutcome {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if sessionId.hasPrefix("launch:") {
            try LaunchRecoveryStore.shared.update(sessionId) { $0.instruction = typed }
        }
        guard let target = try store.knownSession(sessionId)
        else {
            // The message dies here, and until 29 Sep it died without a trace:
            // the store's first record of a reply is made a few lines below, so
            // a target the store cannot resolve -- exited, filed, an id from a
            // stale card -- took everything typed with it. The caller then
            // logged "nothing typed and nothing staged", which is true of a
            // different failure and actively misleading about this one.
            //
            // The send still cannot happen; there is nothing to send it to. But
            // the words are kept where they can be got back.
            UnsentText.keep(typed, for: sessionId, because: "the session is not one the store knows")
            return .noTarget
        }
        let carrying: Bool = {
            switch tray {
            case .session: return !attachments.staged(for: target.sessionId).isEmpty
            case .developer: return attachments.hasAnythingStaged
            }
        }()
        // Nothing typed and nothing staged is not a loss: there is nothing to
        // keep. This is the case the caller's log line was written for.
        guard !typed.isEmpty || carrying else { return .noTarget }
        var utterance = Utterance(id: UUID().uuidString,
                                  eventId: try store.eventId(forRowid: target.latestId),
                                  status: .ready)
        utterance.transcriptText = typed
        utterance.transcriptProvider = provider
        utterance.transcriptFinality = .explicitEndOfTurn
        utterance.transcriptionOutcome = TranscriptionDisposition.completed.rawValue
        utterance.targetSessionId = target.sessionId
        try store.update(utterance: utterance)
        let riding: [String] = {
            switch tray {
            case .session: return attachments.snapshot(session: target.sessionId, utteranceId: utterance.id)
            case .developer: return attachments.snapshotAll(into: target.sessionId, utteranceId: utterance.id)
            }
        }()
        Track.record("typed_reply", ["chars": .int(typed.count), "fragments": .int(riding.count),
                                     "provider": .token(provider)])
        return .readyToSend(
            utteranceId: utterance.id,
            text: outgoingText(for: utterance, transcript: typed, fragments: riding),
            label: GridAssembler.tabDisplayName(
                for: target,
                live: (agents.sessions() ?? []).first { $0.sessionId == target.sessionId }),
            sessionId: target.sessionId)
    }

    /// Confirm this session and send the reply already recorded for it.
    ///
    /// Consent belongs at the moment it means something — you have heard the
    /// summary, spoken an answer, and been shown which tab it is going to. One
    /// button there is a real gate. A command in another window is not.
    @discardableResult
    public func confirmAndSend(utteranceId: String) async throws -> ReplyOutcome {
        guard var utterance = try store.utterances(limit: 500).first(where: { $0.id == utteranceId }),
              let text = utterance.transcriptText,
              let sessionId = utterance.targetSessionId,
              let target = try store.knownSession(sessionId)
        else {
            // A confirm with nowhere to go: whatever this utterance was
            // carrying goes back to the chips rather than riding a ghost.
            attachments.resolve(utteranceId: utteranceId, landed: false)
            return .noTarget
        }

        // Cheap idempotent fast path. The decisive check is the atomic claim
        // below, before dispatch preflight; this avoids needless work on the
        // ordinary stale-callback case without pretending a read is a lock.
        guard utterance.status == .ready else {
            return .duplicateSuppressed(utteranceId: utteranceId)
        }

        try enrolment.enrol(sessionId: target.sessionId)
        // Same composition as readyToSend showed, from the same riding set —
        // the user confirms exactly the text that dispatches.
        let outgoing = outgoingText(
            for: utterance, transcript: text,
            fragments: attachments.riding(utteranceId: utteranceId))

        // Own the utterance before dispatch does any process probing or session
        // adoption. Those are preflight from the transport's perspective, but
        // ownership transfer is already a real side effect and a duplicate
        // callback must not perform it twice. One SQLite statement is the only
        // door from reversible `.ready` to irreversible delivery work.
        let claimedAt = Int64(Date().timeIntervalSince1970 * 1000)
        guard try store.claimForDispatch(
            utteranceId: utterance.id, targetKind: .tmux,
            sessionId: target.sessionId, pid: nil, tty: nil, atMs: claimedAt)
        else {
            Coordinator.trace?("dispatch: duplicate callback suppressed for "
                + utterance.id.prefix(8))
            return .duplicateSuppressed(utteranceId: utterance.id)
        }
        utterance.status = .dispatching
        utterance.targetKind = .tmux
        utterance.dispatchAttempts += 1
        utterance.lastDispatchAtMs = claimedAt
        return try await dispatch(utterance: &utterance, text: outgoing, target: target)
    }

    /// The user said no. Keep the audio and transcript — they are evidence of what
    /// was heard — but take it out of the sendable set so nothing resends it later.
    public func cancelSend(utteranceId: String) throws {
        // Claim cancellation with the same status predicate as dispatch. If a
        // send already crossed the boundary, Don't Send is late and must not
        // rewrite its durable state or put its attachments back in the tray.
        guard try store.discardIfReady(utteranceId: utteranceId) else { return }
        attachments.resolve(utteranceId: utteranceId, landed: false)
    }

    /// Bind fragments staged during the undo window to its already-prepared
    /// utterance and return the exact message the countdown will dispatch.
    /// The caller uses this to refresh the readback, so visible disclosure and
    /// transport payload remain one value rather than two promises that drift.
    public func refreshPendingSend(
        utteranceId: String, sessionId: String
    ) throws -> String? {
        guard let utterance = try store.utterances(limit: 500)
                .first(where: { $0.id == utteranceId }),
              utterance.status == .ready,
              utterance.targetSessionId == sessionId,
              let transcript = utterance.transcriptText
        else { return nil }
        let fragments = attachments.absorbStaged(
            session: sessionId, utteranceId: utteranceId)
        return outgoingText(for: utterance, transcript: transcript, fragments: fragments)
    }

    // MARK: - What was heard

    /// The note quoting what Tranquility Base spoke for the turn this reply
    /// answers (`HeardContext`), or nil when that turn has no brief. Read from
    /// the utterance's OWN event, bound in `submitReply`, never from the
    /// session's current latest event. Best-effort by design: a store read
    /// failing here degrades the agent's context, never the send.
    func heardNote(for utterance: Utterance) -> String? {
        guard let eventId = utterance.eventId,
              let sessionId = utterance.targetSessionId
        else { return nil }
        guard let brief = try? store.storedBrief(sessionId: sessionId, eventId: eventId)
        else {
            Coordinator.trace?("heard-context: no brief for event \(eventId.prefix(8)); "
                + "reply goes bare")
            return nil
        }
        return HeardContext.note(
            recap: brief.recap, proposal: brief.proposal,
            rungs: rungsHeard(sessionId: sessionId, eventRowid: brief.eventRowid))
    }

    /// A ⌃⌃ rung was spoken. The app calls this as it speaks each rung, so
    /// the reply that follows can quote it (`heardNote`). MESSAGE is the
    /// announcement re-heard and is dropped here rather than at every caller.
    public func recordRungHeard(
        sessionId: String, eventRowid: Int64,
        kind: SpokenComposition.RungKind, spoken: String
    ) {
        guard kind != .message else { return }
        do {
            try store.recordRungHeard(
                sessionId: sessionId, eventRowid: eventRowid,
                kind: kind.rawValue, spoken: spoken)
        } catch {
            Coordinator.trace?("heard-context: could not record \(kind.rawValue) "
                + "for event \(eventRowid): \(error)")
        }
    }

    /// The pulled rungs' spoken text in LADDER order (goal, findings,
    /// solution, why), whatever order they were pulled in. Best-effort: a
    /// read failing here shortens the quote, never the send.
    func rungsHeard(sessionId: String, eventRowid: Int64) -> [String] {
        let order: [SpokenComposition.RungKind] = [.goal, .findings, .solution, .why]
        let heard = (try? store.rungsHeard(sessionId: sessionId, eventRowid: eventRowid)) ?? []
        return order.compactMap { kind in heard.first { $0.kind == kind.rawValue }?.spoken }
    }

    /// The one composition every send and every readback goes through: the
    /// heard note, then the tray's fragments and the transcript. Three callers
    /// (`submitReply`'s readback, `refreshPendingSend`, `confirmAndSend`) and
    /// one function, so the text the undo window shows is the text typed.
    func outgoingText(for utterance: Utterance, transcript: String, fragments: [String]) -> String {
        HeardContext.compose(
            note: heardNote(for: utterance),
            message: AttachmentTray.compose(transcript: transcript, fragments: fragments))
    }

    /// `dispatch`'s Codex twin for `preferringTmuxOwned` — same question
    /// (is this session live, and which pane does it own), a different
    /// source, for the same reason `Coordinator+Announcer.swift`'s
    /// `waiting()` needed one (26 Aug): Codex is never in `agents`. The
    /// ownership record already carries a verified pid and, since 26 Aug,
    /// its pane — nothing here shells out or waits.
    private func codexResolved(_ sessionId: String) -> (session: LiveSession, pane: TmuxPaneAddress?)? {
        guard let record = ownership.verifiedCurrent(sessionId: sessionId),
              record.harness == CodexAdapter().id else { return nil }
        let session = LiveSession(pid: record.pid, sessionId: sessionId, cwd: record.cwd,
                                  status: "idle", name: nil, waitingFor: nil)
        return (session, record.pane)
    }

    private func dispatch(
        utterance: inout Utterance, text: String, target: WaitingSession
    ) async throws -> ReplyOutcome {
        // REMOTE FIRST, and before anything below reads a process.
        //
        // Everything after this point resolves a live session, a tmux pane and
        // a transcript path. A remote agent has none of the three, and the
        // resolution would not merely fail, it would fail with the local
        // vocabulary: "can't take this yet", about an agent that is perfectly
        // able to take it. One branch here, where the question is asked once.
        if isRemote(target.sessionId), let remote = remoteTransport {
            return try await dispatchRemote(utterance: &utterance, text: text,
                                            target: target, transport: remote)
        }
        // Typing fails CLOSED: probe failure and genuine absence refuse alike,
        // because injecting into a session we cannot verify could answer a dialog.
        // A session that has JUST registered can drop back out of
        // `claude agents --json` before it has taken any input — measured
        // 19 Aug: 0f327de7 registered at 00:21:34, bound correctly, and came
        // back `notRegistered` at 00:22:17, which surfaced as "can't take this
        // yet — try again in a moment". Trying again is a loop, and a loop is
        // the machine's job. So the wait happens here, once, rather than being
        // handed to the user as an instruction.
        //
        // Bounded and short: `notRegistered` also means blocked on a trust
        // dialog, where no amount of waiting helps and the refusal below is the
        // honest answer. This buys the booting case and costs the blocked case
        // a few seconds it was going to lose anyway.
        // `agents` never carries a Codex session — the SAME gap `waiting()`
        // had (its own 26 Aug doc comment), found here the same day by
        // asking one question further: a Codex session's greeting card now
        // correctly stays on stage, but the reply that answers it still
        // reaches THIS resolution, which would wait the full
        // `readinessGrace` doing nothing (Codex is never coming back from a
        // probe it was never in) and then refuse with "can't take this yet"
        // — a real, working session, telling the truth about its own
        // absence from a registry that was never going to carry it. Checked
        // first, not folded into the retry loop below: `ownership`'s record
        // already carries the pid and pane, so there is nothing to wait
        // for, unlike the grace period's actual job of tolerating Claude
        // Code's OWN transient registry gaps.
        // Which of the two sources answered — carried forward so the
        // `DispatchTarget` built below can ask `TmuxTransport.readiness(for:)`
        // the Codex-shaped question instead of the Claude Code-shaped one it
        // silently defaulted to before (see the doc comment on `dispatchTarget`
        // itself, added the same day this was found, 26 Aug).
        var isCodex = false
        var resolved = (agents.sessions() ?? [])
            .preferringTmuxOwned(sessionId: target.sessionId, trace: Coordinator.trace)
        if resolved == nil, let codex = codexResolved(target.sessionId) {
            resolved = codex
            isCodex = true
        }
        // NO PROCESS IS NOT A REFUSAL (ruled 11 Nov 2026). Asked BEFORE the
        // grace below, because the grace exists for a process that is coming
        // and this is the case where none is: waiting twelve seconds to learn
        // that would be twelve seconds of the old failure. `startGone` answers
        // `notGone` whenever it has no proof (a failed probe, a live process,
        // a harness it does not cover), and then nothing here has changed.
        //
        // Read fresh, not from `resolved`: `agents.sessions() ?? []` above has
        // already folded "could not read the registry" into "nobody is home".
        var startedHere = false
        var startRegistered = false
        var startedPane: TmuxPaneAddress?
        let startedAt = Date()
        if resolved == nil, let startGone {
            switch startGone(target.sessionId) {
            case .started(let pane, let registered):
                startedHere = true
                startedPane = pane
                startRegistered = registered
                Coordinator.trace?("dispatch: \(target.sessionId.prefix(8)) had no process; "
                    + "started one for this reply (registered: \(registered))")
                // One look, no loop. The start function already waited for
                // the registration (`AgentStart.registrationWait`), and ruling
                // 1 (14 Nov 2026) allows one such wait. Until 16 Nov this
                // waited 30 s more for the answer the function had given.
                resolved = (agents.sessions() ?? [])
                    .preferringTmuxOwned(sessionId: target.sessionId, trace: Coordinator.trace)
                if resolved == nil, let codex = codexResolved(target.sessionId) {
                    resolved = codex
                    isCodex = true
                }
            case .notGone(let why):
                Coordinator.trace?("dispatch: \(target.sessionId.prefix(8)) not started: \(why)")
            case .refused(let why):
                Coordinator.trace?("dispatch: \(target.sessionId.prefix(8)) has no process and "
                    + "could not be started: \(why)")
                attachments.resolve(utteranceId: utterance.id, landed: false)
                utterance.status = .dispatchFailed
                utterance.lastError = "could not start: \(why)"
                try store.update(utterance: utterance)
                return .dispatchFailed(.couldNotStart(why), utteranceId: utterance.id)
            }
        }
        if startedHere, !startRegistered, resolved == nil {
            // Started, and it never registered. Not "try again in a moment":
            // the same start would end the same way, and the pane is where
            // the reason is. The start function's own event carries this
            // result (`started_unregistered`, via reply): one event, not two.
            attachments.resolve(utteranceId: utterance.id, landed: false)
            utterance.status = .dispatchFailed
            utterance.lastError = "started but never registered"
            try store.update(utterance: utterance)
            return .dispatchFailed(
                .couldNotStart("it started but did not come up within "
                               + "\(Int(AgentStart.registrationWait)) seconds"),
                utteranceId: utterance.id)
        }
        if resolved == nil {
            let deadline = Date().addingTimeInterval(readinessGrace)
            while resolved == nil, Date() < deadline {
                try? await Task.sleep(nanoseconds: 500_000_000)
                resolved = (agents.sessions() ?? [])
                    .preferringTmuxOwned(sessionId: target.sessionId, trace: Coordinator.trace)
            }
            if resolved != nil {
                Coordinator.trace?("dispatch: \(target.sessionId.prefix(8)) came back "
                    + "inside the readiness grace")
            }
        }
        guard let (fixedLive, resolvedPane) = resolved else {
            // Absent from `claude agents --json` means blocked on a dialog or gone.
            // Injecting would answer the dialog, so we refuse and keep the audio.
            // The files did not land either; back to the chips. A later
            // re-confirm of this utterance therefore goes without them — they
            // ride the next reply instead, which can never duplicate.
            attachments.resolve(utteranceId: utterance.id, landed: false)
            utterance.status = .ready
            try store.update(utterance: utterance)
            return .sessionNotReady(.notRegistered)
        }
        // Mutable only for the ownership-transfer branch below, which
        // re-resolves it after ending and replacing this exact process.
        var live = fixedLive

        // The transcript is resolved again here when the row has none. Delivery
        // is confirmed by watching our own text appear in it, so a missing path
        // is not a missing detail — it is a send that can only ever report
        // itself unconfirmed. Every event written by a hook carries one; the
        // one the APP writes (a launch greeting) is written before the session
        // has finished coming up, and a file that did not exist then usually
        // does by the time anyone replies.
        // A first-party background session has no tab and no supported input
        // channel (`claude --bg-pty-host`, PR #1). Typing at one routes into
        // nothing — Anthropic's own agent-teams shipped exactly that silent
        // drop (#58762) — so the refusal is loud and the reply stays queued.
        if live.isBackground {
            Coordinator.trace?("dispatch: \(target.sessionId.prefix(8)) is a background "
                + "session (no input channel); refusing")
            attachments.resolve(utteranceId: utterance.id, landed: false)
            utterance.status = .ready
            try store.update(utterance: utterance)
            return .sessionNotReady(.notRegistered)
        }

        // Ownership decides the transport, from live server inventory only.
        // The tty is recorded as an identity guard and a display fact; it is
        // never again an address (19 Aug misfire: dead Terminal windows held
        // a tty string the tmux server had recycled for this very pane).
        //
        // Reused from selection when duplicates forced a live lookup there —
        // a second `pane(forPid:)` call for the same pid, moments later, can
        // disagree with the first if a pane closes in between, and a row
        // chosen BECAUSE it was tmux-owned dispatching a beat later as
        // `.terminalApp` is the 19 Aug misfire's shape exactly. The common
        // single-row path never paid that lookup, so it resolves fresh here.
        var pane = resolvedPane
            ?? TmuxOwnership.pane(forSessionId: live.sessionId, pid: live.pid)
            // The pane the start itself returned: the same address, first-hand,
            // for the moment before the ownership lookup can see the new pid.
            ?? startedPane

        // No tmux-owned row for this sessionId at all: a hand-started session
        // TB has never touched, on its FIRST dispatch. Resume it under tmux
        // now (via the injected `resumeTwin`, never a bare static call — see
        // its own doc comment for why) rather than falling to AppleScript,
        // which types straight into whatever the user may be looking at in
        // their own terminal — the exact splice `TmuxTransport`'s floor check
        // exists to prevent, and `TerminalAppTransport` cannot check for at
        // all (22 Aug, 2026-08-22-tb-terminal-architecture: the AppleScript
        // fallback here was never a real design choice, just unfinished
        // wiring next to a mechanism — `resumeTmux` — that already does this
        // exact job and was already live for Codex).
        //
        // The ORIGINAL process IS signalled now — reversed 23 Aug, the same
        // day as the line above it was true: this used to leave the
        // hand-started process running dual-live beside the tmux twin, on
        // the premise that Claude Code's own Remote Control would keep the
        // two in sync. It does not, in practice — nothing was watching the
        // hand-started terminal any more once dispatch started answering the
        // twin instead, so every reply after the first routed somewhere the
        // human had no way to see (found live, sessionId f37aaddd, this very
        // session). `resumeTwin`'s default implementation now ends the
        // hand-started process and confirms it is gone before resuming under
        // tmux, so there is exactly one live process per session afterward.
        // The bar is still that dispatch WORKS — lands, gets answered, and
        // TB reads the state back — it just no longer accepts "somewhere a
        // human can't see" as satisfying that bar. Every dispatch after this
        // one finds the twin already live in `agents --json` and
        // `preferringTmuxOwned` picks it deterministically, so this only
        // ever runs once per session.
        // Codex-only: `codexResolved` already carries the ownership record's
        // pane, so this branch is not reached for Codex in the normal case —
        // but a record with no pane saved must still refuse rather than run
        // `resumeTwin`, which is Claude Code's hand-started-process-adoption
        // concept and has no Codex meaning (Codex sessions are always
        // tmux-launched from the start; see `TmuxTransport.swift`'s own
        // audit note on this, 26 Aug).
        // Never after a start made here: that process is already under tmux,
        // and a transfer ENDS the process it is handed before resuming it.
        if pane == nil, !isCodex, !startedHere, let cwd = live.cwd {
            pane = resumeTwin(target.sessionId, cwd,
                              isCodex ? CodexAdapter().id : ClaudeCodeAdapter().id)
            if pane != nil {
                // The transfer just ended `live.pid`'s process on purpose
                // (ownership TRANSFER, not a parallel twin — see resumeTwin's
                // own doc comment) and started a fresh one under tmux.
                // Everything downstream that still reads `live.pid` —
                // DispatchTarget's own pid, the utterance's targetPid, and
                // ultimately the panel's GO TO AGENT — would otherwise carry
                // the pid this call just deliberately killed (found live, 23
                // Aug: GO TO AGENT read "couldn't find a terminal for
                // process 21081 — it may have exited", which was true and
                // was also the point). Re-resolve so they carry the pid that
                // is actually live now.
                if let refreshed = (agents.sessions() ?? [])
                    .first(where: { $0.sessionId == target.sessionId }) {
                    live = refreshed
                } else {
                    Coordinator.trace?("dispatch: \(target.sessionId.prefix(8)) transferred "
                        + "to tmux but hasn't reappeared in agents --json yet — pid may "
                        + "be stale downstream")
                }
            }
            Coordinator.trace?(pane != nil
                ? "dispatch: \(target.sessionId.prefix(8)) had no tmux twin — resumed one"
                : "dispatch: \(target.sessionId.prefix(8)) has no tmux twin and resuming "
                    + "one failed")
        }
        // tmux is the ONLY transport (single-transport cut, 23 Aug, on the
        // operator's own instruction: "I don't know why tmux would ever be
        // not available... is there really a situation where tmux would not
        // be available for us to still need Terminal app transport?" —
        // there wasn't one worth building a whole second, far-less-tested
        // transport around). A hand-started session with no tmux twin and a
        // failed transfer refuses cleanly here, rather than silently
        // rerouting through AppleScript the way `TerminalAppTransport` once
        // did.
        guard let pane else {
            attachments.resolve(utteranceId: utterance.id, landed: false)
            utterance.status = .ready
            try store.update(utterance: utterance)
            // The reason, not the category (rule of 11 Sep). The ledger has
            // just been asked by the transfer; asking it again here is what
            // puts "elsewhere: in tmux session tb-68cf6fcf" on the failure
            // instead of a sentence that blames tmux.
            let location = AgentLedger.locate(sessionId: target.sessionId, pid: live.pid,
                                              harness: live.harness)
            return .dispatchFailed(
                .injectionFailed("no pane this app can type into: \(location.summary)"),
                utteranceId: utterance.id)
        }
        // Every field below `pane` used to default to Claude Code's own
        // shape (`readinessSource: .claudeAgents`, its `❯` glyph, its JSONL
        // transcript path) on EVERY dispatch, Codex included — there was no
        // branch here at all. Found live, 26 Aug, dispatching to a session
        // that had just registered and was sitting idle: `readiness(for:)`'s
        // `.claudeAgents` case asks `agents.sessions()`, which never carries
        // Codex, so it read `.notRegistered` and refused with "blocked on a
        // dialog or still starting up" — on a session that was neither. The
        // `.rolloutTail` case exists for exactly this and was already wired
        // through `TmuxTransport` and `tbase send`'s own CLI dispatch path
        // (`Sources/tbase/main.swift`); only THIS call site, the one real
        // voice-reply dispatch, never set it. `target.transcriptPath` is
        // Claude Code-shaped too (`TranscriptArchive`'s JSONL convention) and
        // is never trusted for Codex, matching `tbase send`'s own pattern —
        // `CodexRollout.rolloutPath` is computed fresh instead.
        let dispatchTarget = DispatchTarget(
            kind: .tmux,
            sessionId: target.sessionId,
            pid: live.pid,
            tty: ProcessProbe.tty(of: live.pid),
            pane: pane,
            transcriptPath: isCodex
                ? CodexRollout.rolloutPath(forSessionId: target.sessionId)
                : (target.transcriptPath
                    ?? TranscriptArchive.transcriptPath(forSessionId: target.sessionId)),
            // Same identity as the receipt and the grid — `live` is already
            // resolved here, so this costs nothing.
            label: GridAssembler.tabDisplayName(for: target, live: live),
            readinessSource: isCodex ? .rolloutTail : .claudeAgents,
            promptGlyph: isCodex ? CodexAdapter().capabilities.promptGlyph : "❯",
            idlePlaceholder: isCodex ? CodexAdapter().trustPrompt?.settledBannerNeedle : nil,
            pasteChip: isCodex ? CodexAdapter().capabilities.pasteChipPrefix : "[Pasted text #",
            // The screens this harness's launcher refuses to press through
            // are the screens this dispatch refuses to type into. Same list,
            // one owner (11 Sep: a reply typed into Codex's update chooser
            // chose "Update now").
            blockingPrompts: (isCodex ? CodexAdapter().trustPrompt : ClaudeCodeAdapter().trustPrompt)?
                .neverAutoAcceptNeedles ?? [])

        utterance.targetKind = dispatchTarget.kind
        utterance.targetSessionId = target.sessionId
        utterance.targetPid = live.pid
        utterance.targetTty = dispatchTarget.tty
        // The atomic claim was taken before entering dispatch. Record the
        // resolved endpoint while still dispatching; this update cannot grant
        // ownership and no other callback can reach it.
        try store.update(utterance: utterance)

        // The tray's fate rides the same exhaustive switch as the utterance's
        // status — one clear-site, not five. Landed (or possibly landed)
        // clears; everything else returns the files to the chips.
        if let failure = attachments.persistenceError { throw AccountConfigurationError.invalid(failure) }
        var sent = await tmuxTransport.send(text: text, to: dispatchTarget)
        if startedHere {
            // A process that registered a moment ago may not have its input
            // box up yet. `.deferred` is the transport's pre-flight answer and
            // nothing has been typed when it gives it, so asking again cannot
            // send twice. Every other answer stands: an unclear result is
            // never retried (`DispatchFailure.verificationTimedOut`).
            let deadline = Date().addingTimeInterval(startSettle)
            while case .deferred = sent, Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                sent = await tmuxTransport.send(text: text, to: dispatchTarget)
            }
            let landed: String
            switch sent {
            case .confirmed: landed = "sent"
            case .queued: landed = "queued"
            case .deferred: landed = "not_ready"
            case .failed(let failure): landed = failure.trackName
            }
            Track.record("reply_started_process", [
                "agent_id": Track.hash(target.sessionId),
                "outcome": .token(landed),
                "seconds": .int(Int(Date().timeIntervalSince(startedAt)))])
        }
        switch sent {
        case .queued:
            // Delivered into a session that is mid-turn. It will send itself when
            // that turn ends. Treated as answered, because it is: the words are in
            // the tab and nobody has to do anything else.
            attachments.resolve(utteranceId: utterance.id, landed: true)
            Coordinator.noteContinuation(text, sessionId: target.sessionId)
            utterance.status = .confirmed
            utterance.confirmedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            utterance.lastError = "queued behind the current turn"
            try store.update(utterance: utterance)

            // A delivered reply is what answers: both cursors advance, the row
            // unlights. Hearing alone never does this (read is not answered).
            try store.advanceCursor(sessionId: target.sessionId,
                                    heardThrough: target.latestId,
                                    dismissedThrough: target.latestId)
            return .queued(text: text, sessionId: target.sessionId, pid: dispatchTarget.pid)

        case .confirmed(let latencyMs):
            attachments.resolve(utteranceId: utterance.id, landed: true)
            Coordinator.noteContinuation(text, sessionId: target.sessionId)
            utterance.status = .confirmed
            utterance.confirmedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            try store.update(utterance: utterance)

            try store.advanceCursor(sessionId: target.sessionId,
                                    heardThrough: target.latestId,
                                    dismissedThrough: target.latestId)
            return .dispatched(text: text, latencyMs: latencyMs, sessionId: target.sessionId,
                              pid: dispatchTarget.pid)

        case .deferred(let readiness):
            attachments.resolve(utteranceId: utterance.id, landed: false)
            utterance.status = .ready
            try store.update(utterance: utterance)
            return .sessionNotReady(readiness)

        case .failed(let failure):
            // Verification timeouts stay `dispatchedUnconfirmed`: the text may have
            // landed, and a retry could duplicate it. A human decides.
            // The tray follows the same doctrine: a timeout's files count as
            // landed (keeping them staged would make the next reply a
            // possible double-send, and a duplicate is worse than a drop).
            if failure == .verificationTimedOut {
                attachments.markUncertain(utteranceId: utterance.id)
                // Probably landed, by the same doctrine. A name given to an
                // agent whose first message did not arrive costs nothing.
                Coordinator.noteContinuation(text, sessionId: target.sessionId)
            } else {
                attachments.resolve(utteranceId: utterance.id, landed: false)
            }
            utterance.status = failure == .verificationTimedOut ? .dispatchedUnconfirmed : .dispatchFailed
            utterance.lastError = "\(failure)"
            try store.update(utterance: utterance)
            return .dispatchFailed(failure, utteranceId: utterance.id)
        }
    }
}
