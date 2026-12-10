import AppKit
import CryptoKit
import TranquilityCore

/// AppDelegate's reply half -- dispatch, dismissal, the drop target, the
/// waiting badge -- split out of main.swift (App-lane P7, 24 Aug); see
/// AppDelegate+Permissions.swift's doc comment for why.

extension AppDelegate {
    /// Typed words, sent: the panel's Send and the manager's `send` tool are
    /// the same door. No undo window: the click (or the spoken request) is the
    /// consent. Returns how it ended, nil when it never reached a dispatch.
    /// `.developer` takes everything staged whichever agent it was staged for,
    /// the hands-free rule: the tray rides the next send (hf-12).
    @discardableResult
    func sendTyped(_ text: String, to sessionId: String,
                   tray: Coordinator.TrayScope = .session,
                   provider: String = "typed") async -> Coordinator.ReplyOutcome? {
        guard let coordinator else { return nil }
        do {
            let outcome = try await coordinator.submitTypedReply(
                text: text, to: sessionId, tray: tray, provider: provider)
            switch outcome {
            case .readyToSend(let utteranceId, _, let label, let sessionId):
                let answering = (try? coordinator.waiting())?
                    .first { $0.sessionId == sessionId }?.latestId
                delivering.began(sessionId: sessionId, answering: answering)
                hud.render()
                return await withCheckedContinuation { done in
                    send(utteranceId: utteranceId, label: label, sessionId: sessionId) { done.resume(returning: $0) }
                }
            case .noTarget:
                // Two different failures wore this one sentence. "Nothing typed
                // and nothing staged" is true when the line is empty, and a lie
                // when you typed a paragraph to a session the store cannot
                // resolve -- which is the case that loses words. They are kept
                // now (UnsentText), and the panel says which of the two it was.
                let kept = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                // No dash: the house copy rule refuses one in anything a person
                // reads, and the audit is right to. Two clauses, one full stop.
                lastStatusLine = kept ? "Couldn't find that agent. Your words are kept."
                                      : "nothing to send"
                Permissions.log(kept
                    ? "\(provider) send: \(text.count) chars had nowhere to go (session not known); kept in unsent-text.log"
                    : "\(provider) send: nothing typed and nothing staged")
                hud.render()
                return outcome
            default:
                Permissions.log("\(provider) send: unexpected outcome \(outcome)")
                return outcome
            }
        } catch {
            Permissions.log("\(provider) send threw: \(error)")
            Failures.report(.deliveryFailed, reason: "\(provider) send threw: \(error)")
            return nil
        }
    }

    /// Dispatch a transcript whose undo window has closed, and say exactly what
    /// happened. "Couldn't send it" hid a `try?` that swallowed the real outcome —
    /// including the one case that matters most, where the text may have landed but
    /// the read-back could not confirm it.
    /// `onOutcome`, when given, hears how it ended: the outcome, or nil when
    /// the send was superseded or threw. The hands-free manager's `send` tool
    /// waits on it to tell the bot whether the words landed (hf-12).
    func send(utteranceId: String, label: String, sessionId: String,
              onOutcome: (@MainActor (Coordinator.ReplyOutcome?) -> Void)? = nil) {
        guard let coordinator else { onOutcome?(nil); return }
        let mine = replyGeneration
        let captureID = (try? store?.utterance(id: utteranceId))?.captureId
        Task { @MainActor in
            await Track.$captureID.withValue(captureID) {
            await Track.$attemptID.withValue(utteranceId) {
            // The second half of the delivery window (see DeliveryInFlight):
            // the capture handed it to the countdown, the countdown handed it
            // here, and it closes on the outcome — EXCEPT where the outcome is
            // that the words landed, in which case the window changes hands
            // again rather than closing, to the agent's own first word.
            // Same discipline as the first half — one defer, not seven cases.
            var landedOnTheSession = false
            defer { if !landedOnTheSession { delivering.finished(sessionId: sessionId) } }
            var final: Coordinator.ReplyOutcome?
            defer { onOutcome?(final) }
            guard mine == replyGeneration else {
                // Superseded between the timer firing and this running.
                try? coordinator.cancelSend(utteranceId: utteranceId)
                return
            }
            // The countdown completing was the confirmation; a "Sending…" card
            // after it is a second wait the user already served. Ready comes back
            // immediately — you can talk again or move on while the dispatch and
            // its read-back verification run behind the scenes. Only repaint if
            // the stage is actually free: on a ⌃⌥ commit-and-advance the next
            // announcement is already preparing, and this must not stomp it.
            // The undo window closed, which is the moment the user CONFIRMED the
            // send. Ruled 18 Aug: "dispatch means turn done" — so this is the
            // closure cue, and it is the only falling figure in the set.
            Earcons.play(.dispatched, gate: earconGate())
            lastStatusLine = "sending to \(label)…"
            // The whisper (ruled 06 Aug): the words are on their way, said
            // without taking the stage from whatever is on it.
            hud.showReceipt(.sending(label))
            if hud.canSurfaceAmbiently {
                showIdleGrid()
            }
            // A dispatch that reaches any of the failure branches below (in the
            // switch or the catch) was typed at, or attempted against, a target
            // this app just talked to — `about`'s pid used to be structurally
            // absent (the tuple carried none), so GO TO AGENT could never grow
            // on a failure card even when the session was undeniably alive,
            // which is the ordinary case for `sessionNotReady`/
            // `verificationTimedOut`. One lookup, reused everywhere below;
            // naturally nil for the "tab is gone" branches, where nil is right.
            // `agents` alone missed a live Codex session every time (26 Aug) —
            // `liveNonRegistrySessions()` adds ownership's own answer for a
            // harness with no registry of its own.
            let pid = ((ClaudeAgentsCLI().sessions() ?? [])
                + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                .first(where: { $0.sessionId == sessionId })?.pid
            do {
                let outcome = try await coordinator.confirmAndSend(utteranceId: utteranceId)
                final = outcome
                Permissions.log("confirmAndSend -> \(outcome)")
                // The confirm round-trip can outlive the user's attention: they may
                // already be listening to the NEXT session when this lands. The
                // stage arbiter handles that now — a success receipt asking to
                // paint over live speech or a capture is refused inside
                // showResult, and the REFUSED transition log is its receipt.
                // Failures always surface: they are the case with work left to do.
                switch outcome {
                // Success says nothing: the countdown already confirmed, the
                // status line and log carry the receipt, and a third card for a
                // thing that went right was indistinguishable noise (user report,
                // 05 Aug — "two further states, all saying different things").
                case .queued(_, _, let dispatchedPid):
                    landedOnTheSession = true
                    Track.replyOutcome("queued", stage: "confirm", agent: sessionId)
                    hud.showReceipt(.queued)
                    lastStatusLine = "queued in \(label), sends when its turn finishes"
                    Permissions.log("send: queued in \(label)")
                    // A queued/dispatched reply can have gone through an
                    // ownership transfer (resumeTwin ends the hand-started
                    // process and resumes fresh under tmux) — the pid this
                    // outcome actually landed on is not necessarily the one
                    // the card was bound to when it was first shown. Syncs
                    // GO TO AGENT the same way `attachLivePid` already does
                    // for a revive that lands on a decision (found live, 23
                    // Aug: without this, the button kept pointing at the pid
                    // the transfer had just, on purpose, ended).
                    if let dispatchedPid {
                        hud.rebindLivePid(dispatchedPid, sessionId: sessionId)
                    }
                case .dispatched(_, let ms, _, let dispatchedPid):
                    landedOnTheSession = true
                    Track.replyOutcome("dispatched", stage: "confirm", agent: sessionId,
                                       extra: ["latency_ms": .int(ms)])
                    hud.showReceipt(.sent)
                    lastStatusLine = "sent to \(label)"
                    Permissions.log("send: confirmed to \(label)")
                    tellManagerStage(session: sessionId, name: label, goal: nil, via: "reply")
                    if let dispatchedPid {
                        hud.rebindLivePid(dispatchedPid, sessionId: sessionId)
                    }
                case .sessionNotReady(let readiness):
                    // Sanctioned change (b): the actual condition in plain words,
                    // not the enum case's name. Mapping documented in
                    // StateLegend.plainWords(for:).
                    Earcons.play(.needsYou, gate: earconGate())
                    hud.showResult(
                        "\(label) can't take this yet, \(StateLegend.plainWords(for: readiness)). "
                        + "Your words are kept. Try again in a moment.",
                        about: (sessionId: sessionId, pid: pid, label: label))
                // ── Every branch below is a FAILURE, and every one of them puts
                // the words on the clipboard. Ruled 25 Aug: "when dispatch to an
                // agent fails, it should copy transcript text to clipboard."
                // Two of these branches already did, and the reasoning written
                // for them — "kept must mean usable, not archived" — was never
                // specific to a missing tab. A person who has just spoken a
                // paragraph and been told it failed should be one ⌘V from
                // sending it by hand, whatever the failure was.
                case .dispatchFailed(.verificationTimedOut, _):
                    // Documented as ambiguous and never auto-retried: only a human
                    // can decide whether to repeat themselves. That is needs-you.
                    Track.replyOutcome("verification_timed_out", stage: "confirm", agent: sessionId)
                    Earcons.play(.needsYou, gate: earconGate())
                    let card = "Typed it into \(label), but couldn't confirm it landed. "
                        + "Check the tab before repeating yourself. "
                        + wordsKept(utteranceId: utteranceId)
                    Failures.report(.deliveryFailed, reason: "verification timed out", card: card,
                                    session: sessionId)
                    hud.showResult(card, about: (sessionId: sessionId, pid: pid, label: label))
                case .dispatchFailed(.tabNotFound, let utteranceId),
                     .dispatchFailed(.targetGone, let utteranceId):
                    // The destination no longer exists — "kept" must mean usable,
                    // not archived. The words go to the clipboard, plainly said.
                    Earcons.play(.needsYou, gate: earconGate())
                    let copied = copyTranscriptToClipboard(utteranceId: utteranceId)
                    Track.replyOutcome("tab_gone", stage: "confirm", agent: sessionId,
                                       extra: ["clipboard_rescue": .bool(copied)])
                    let card = StateLegend.tabGoneRescueMessage(label: label, copied: copied)
                    Failures.report(.deliveryFailed, reason: "tab not found or target gone", card: card,
                                    session: sessionId)
                    hud.showResult(card, about: (sessionId: sessionId, pid: pid, label: label))
                case .dispatchFailed(.couldNotStart(let why), _):
                    // The agent had no process and the reply could not start
                    // one. The reason is the card: a directory that is gone
                    // and a launch that exited are different things to fix.
                    Track.replyOutcome("could_not_start", stage: "confirm", agent: sessionId,
                                       extra: ["detail": .prose(why)])
                    Earcons.play(.needsYou, gate: earconGate())
                    let card = "Couldn't start \(label): \(why). "
                        + wordsKept(utteranceId: utteranceId)
                    Failures.report(.deliveryFailed, reason: "could not start: \(why)", card: card,
                                    session: sessionId)
                    hud.showResult(card, about: (sessionId: sessionId, pid: pid, label: label))
                case .dispatchFailed(let failure, _):
                    Track.replyOutcome("dispatch_failed", stage: "confirm", agent: sessionId,
                                       extra: ["failure": .token(failure.trackName),
                                               "detail": .prose("\(failure)")])
                    Earcons.play(.needsYou, gate: earconGate())
                    let card = "Couldn't type into \(label): \(failure). "
                        + wordsKept(utteranceId: utteranceId)
                    Failures.report(.deliveryFailed, reason: "dispatch failed: \(failure)", card: card,
                                    session: sessionId)
                    hud.showResult(card, about: (sessionId: sessionId, pid: pid, label: label))
                case .noTarget:
                    Track.replyOutcome("no_target", stage: "confirm", agent: sessionId)
                    Earcons.play(.needsYou, gate: earconGate())
                    let card = "That reply lost its agent. " + wordsKept(utteranceId: utteranceId)
                    Failures.report(.deliveryFailed, reason: "no target for the reply", card: card,
                                    session: sessionId)
                    hud.showResult(card, about: (sessionId: sessionId, pid: pid, label: label))
                case .duplicateSuppressed(let duplicateId):
                    // A stale timer is already a completed interaction. Its
                    // losing callback is audit information, not a new problem
                    // for the user to solve and therefore not a result card.
                    lastStatusLine = "duplicate send suppressed"
                    Track.replyOutcome("duplicate_suppressed", stage: "confirm", agent: sessionId)
                    Permissions.log("send: duplicate callback suppressed for "
                                    + duplicateId.prefix(8))
                default:
                    Track.replyOutcome("unexpected", stage: "confirm", agent: sessionId)
                    Earcons.play(.needsYou, gate: earconGate())
                    hud.showResult("Unexpected result: \(outcome). "
                                   + wordsKept(utteranceId: utteranceId),
                                   about: (sessionId: sessionId, pid: pid, label: label))
                }
            } catch {
                Permissions.log("confirmAndSend threw: \(error)")
                Track.replyOutcome("threw", stage: "confirm", agent: sessionId)
                Earcons.play(.needsYou, gate: earconGate())
                let card = "Send failed: \(error). " + wordsKept(utteranceId: utteranceId)
                Failures.report(.deliveryFailed, reason: "confirmAndSend threw: \(error)", card: card,
                                session: sessionId)
                hud.showResult(card, about: (sessionId: sessionId, pid: pid, label: label))
            }
            rebuildMenu()
            }
            }
        }
    }

    /// Dismiss whatever the panel is showing, through its latest event.
    func dismissCurrent(_ sessionId: String) {
        guard let coordinator else { return }
        guard let latest = try? coordinator.waiting().first(where: { $0.sessionId == sessionId })
        else { return }
        try? coordinator.dismiss(sessionId: sessionId, through: latest.latestId)
        Permissions.log("dismissed \(sessionId.prefix(8)) through event \(latest.latestId)")
        Track.record("turn_heard", ["agent_id": Track.hash(sessionId), "via": "dismiss"])
    }

    /// The reply's door to the one start function. The coordinator calls it
    /// when the agent a reply is for has no process.
    ///
    /// A function and not a closure written where the coordinator is made,
    /// so the live drill sends a reply through the same door the app does
    /// (3 Dec 2026: a drill with its own coordinator had no door at all, and
    /// the reply was refused).
    ///
    /// Blocks for the length of the start; the coordinator calls it off the
    /// main actor.
    nonisolated func startForReply(_ id: String) -> AgentStart.ForReply {
        // The moment a start begins, the panel says so: the same chip the
        // tap shows. Without it the words leave and nothing changes until
        // the agent is up.
        let outcome = AgentStart.ensureRunningJoining(sessionId: id, unasked: true) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hud.showReceipt(.sending(self.describe(session: id).label))
            }
        }
        AgentStartRecord.record(outcome, via: .reply, sessionId: id)
        return outcome.forReply
    }

    /// Who the next reply would go to, resolved BEFORE the microphone opens.
    ///
    /// Every mic-opening path runs through this, for two reasons. First, the panel
    /// must name the session and terminal while you talk — addressing you cannot
    /// see is addressing you cannot check, and one misroute already proved it.
    /// Second, if there is no target, the honest move is refusing to record, not
    /// transcribing a reply in order to discover it has nowhere to go.
    /// Where the words you are about to speak will go. The decision, and only
    /// the decision — `ReplyRouting.destination` in Core owns the ladder, is
    /// pure, and is unit tested; this supplies the three facts it reads.
    ///
    /// Called at mic-open and nowhere else. The send addresses what this
    /// returned; it never asks again. Re-deriving at send time is how the HTML
    /// button's reply reached the wrong session.
    /// The process starts when the microphone opens (ruled 11 Nov 2026; the
    /// fifth caller of the one start function, ruling 1).
    ///
    /// A start takes about 9 seconds (measured 30 Nov 2026: 8.7 s for one
    /// Claude Code agent). A reply by voice takes about as long to speak, so
    /// the process is usually up before the words are ready, and the reply
    /// that follows finds it running. When it is not up yet, the reply joins
    /// this start (`AgentStart.ensureRunningJoining`) and does not make a
    /// second one.
    ///
    /// It shows nothing and says nothing: whether a process exists is not
    /// the user's concern (ruling 7). A start that cannot happen is not
    /// reported here either. The reply that follows asks again and owns the
    /// card, so a refusal is said once, with the words kept.
    ///
    /// Off the main actor: the registry read and the start both block.
    ///
    /// Called by `beginCapture`, so the tap and the hold both reach it.
    func startWhileYouSpeak(_ destination: ReplyDestination) {
        guard case .session(let id) = destination else { return }
        // A remote agent runs somewhere else. Nothing on this Mac to start.
        guard agents?.snapshot.agent(id) == nil else { return }
        Task.detached {
            // The registry is read every tick and cached, and it already says
            // most agents are running. Ask it before the start function,
            // which walks the transcripts for a fresh answer.
            if let live = ClaudeAgentsCLI().sessions(),
               live.contains(where: { $0.sessionId == id }) { return }
            let began = Date()
            let outcome = AgentStart.ensureRunning(sessionId: id, unasked: true)
            if case .running = outcome { return }
            AgentStartRecord.record(outcome, via: .microphone, sessionId: id)
            let ms = Int(Date().timeIntervalSince(began) * 1000)
            Permissions.log("start: the microphone opened for \(id.prefix(8)): "
                + "\(outcome.word) after \(ms)ms"
                + (outcome.reason.map { ", \($0)" } ?? ""))
        }
    }

    func replyDestinationNow() -> ReplyDestination {
        ReplyRouting.destination(
            launch: pendingLaunch,
            conversationNow: activeConversation?.sessionId,
            lastHeard: lastHeardSessionId())
    }

    /// The reply target, with a throw that is at least audible.
    ///
    /// Two callers wanted the same swallowed `try?`, and a swallow written
    /// twice is a swallow nobody greps for.
    func replyTargetNow() -> WaitingSession? {
        do {
            return try coordinator?.replyTarget()
        } catch {
            Permissions.log("routing: replyTarget() threw (\(error))")
            return nil
        }
    }

    /// `replyTarget()` throws, and the throw used to be a bare `try?`.
    ///
    /// A store that could not answer therefore said "nobody is waiting on a
    /// reply", which is rung three of `ReplyRouting.destination` failing
    /// SILENTLY toward rung four — dictation, i.e. the clipboard. The
    /// behaviour is unchanged here on purpose (deciding what routing should
    /// do when the store is unreadable is a real design question, not a typo
    /// fix); what changes is that it stops being invisible. A misroute nobody
    /// can find in a log is the same class of bug as the three fixed
    /// alongside this one: ignorance that leaves no trace.
    private func lastHeardSessionId() -> String? {
        // The throw is logged by `replyTargetNow`; what this adds is what it
        // MEANS here, which is the consequential half: routing reads a nil as
        // "nothing is waiting on a reply" and falls through to dictation.
        guard let target = replyTargetNow() else {
            Permissions.log("routing: no reply target — if that was a throw, these "
                + "words may go to dictation instead of an agent")
            return nil
        }
        return target.sessionId
    }

    /// What we know about a session we have already decided to address.
    ///
    /// Split from the decision deliberately (24 Aug). This needs a subprocess
    /// probe, and tangling the probe with the choice is what kept the most
    /// consequential decision the app makes in the layer that has no unit tests.
    func describe(session id: String) -> (sessionId: String, pid: Int?, label: String, cwd: String?) {
        let live = ((ClaudeAgentsCLI().sessions() ?? [])
            + FileSessionOwnershipStore.shared.liveNonRegistrySessions()).first { $0.sessionId == id }
        if let conversation = activeConversation, conversation.sessionId == id {
            return (id, live?.pid, conversation.label, conversation.cwd)
        }
        guard let target = replyTargetNow(), target.sessionId == id else {
            // NOT `live?.name`. That is `agents --json`'s derived slug
            // ("robertnowell-90"), which `GridAssembler.tabTitle`'s own doc
            // comment says the tab never displays — so the capture card, the
            // one place you check who you are about to speak to, could show a
            // name that appears nowhere else in the app. The right resolution
            // is one call away and every grid row already uses it.
            return (id, live?.pid,
                    live.map { GridAssembler.tabDisplayName(live: $0, callsign: nil) } ?? id,
                    nil)
        }
        // One displayed identity (re-ruled 05 Aug): the tab's string,
        // checkable at a glance — see tabDisplayName.
        return (id, live?.pid, tabDisplayName(for: target, live: live), target.cwd)
    }

    /// Adopt a decided destination: paint it, remember it for the send, and
    /// start its process while you speak.
    ///
    /// The start lives here because this is the one function that every way
    /// of opening the microphone calls. It was a line at the hold's call site
    /// only, so the tap never started anything: on 9 Dec 2026 all 16 captures
    /// since the release were taps, the start ran 0 times, and a reply to an
    /// agent with no process waited 7 seconds after the send. A new way to
    /// open the microphone gets the start by calling this, not by
    /// remembering a second line.
    func beginCapture(to destination: ReplyDestination) {
        recordingDestination = destination
        startWhileYouSpeak(destination)
        var started: [String: TrackValue] = ["capture_id": Track.hash(recorder.reserveCaptureID()), "face_before": .token(hud.state.name),
                                             "waiting": .int(waitingNow())]
        switch destination {
        case .session(let id): started["destination"] = "session"; started["agent_id"] = Track.hash(id)
        case .launch: started["destination"] = "launch"
        case .dictation: started["destination"] = "dictation"
        }
        Track.record("capture_started", started)
        switch destination {
        case .session(let id):
            let d = describe(session: id)
            hud.adoptTarget(sessionId: d.sessionId, pid: d.pid, label: d.label, cwd: d.cwd)
        case .launch:
            // Nothing to adopt: the card is already the launch's, and the words
            // wait for the agent at submit time.
            break
        case .dictation:
            hud.dictationDestination = FocusedInput.focusedEditableApp()
                .map { StateLegend.destination($0) } ?? StateLegend.clipboardDestination
        }
    }

    /// Recompute who a dropped file would go to.
    ///
    /// Literally the same ladder your voice walks, not a copy of it — this
    /// comment used to claim "the same ladder `resolveReplyContext` walks"
    /// while walking a hand-written second one beside it. Two ladders that
    /// agree today is the arrangement that produced the 24 Aug misroute, so
    /// this calls the one in Core. A file must land where your voice would, or
    /// the panel is naming one destination and using another.
    ///
    /// A launch with no id yet stages under its own key (`PendingLaunch.
    /// stagingKey`) and the chips follow it to the real id when it registers.
    /// Until 6 Sep this case answered nil — honest, and strictly better than
    /// the answer before it (the agent you were talking to BEFORE you pressed
    /// + NEW AGENT) — but it meant the card refused screenshots for the five
    /// to nine seconds the agent took to come up, which is precisely the
    /// moment you have one to hand.
    func refreshDropTarget() {
        let before = dropTarget?.sessionId
        defer {
            // Only on a change, so the tick is silent and the next misroute
            // has a line to find: who the hands address, and since when.
            if dropTarget?.sessionId != before {
                Permissions.log("routing: hands address "
                    + (dropTarget.map { "\($0.sessionId.prefix(8)) (\($0.label))" } ?? "nobody"))
            }
        }
        switch replyDestinationNow() {
        case .session(let id):
            if let conversation = activeConversation, conversation.sessionId == id {
                dropTarget = (id, conversation.label)
            } else if let target = try? coordinator?.replyTarget() ?? nil, target.sessionId == id {
                dropTarget = (id, target.callsign ?? target.projectLabel)
            } else {
                dropTarget = (id, id)
            }
        case .launch(let launch):
            dropTarget = (launch.stagingKey, launch.label)
        case .dictation:
            dropTarget = nil
        }
    }

    /// A dragged image with no file behind it, written somewhere durable.
    ///
    /// Content-hashed rather than timestamped: dropping the same screenshot
    /// twice is one chip and one file, and a session that reads the path
    /// later finds the bytes it was told about. Beside the audio archive,
    /// under app support — a temp dir would be swept out from under a
    /// session that had not read it yet.
    static func persistDroppedImage(_ data: Data, ext: String) -> String? {
        let dir = QueueStore.supportDirectory.appendingPathComponent("dropped",
                                                                     isDirectory: true)
        try? PrivateStorage.createDirectory(at: dir)
        let digest = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }
            .joined().prefix(16)
        let url = dir.appendingPathComponent("drop-\(digest).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) { return url.path }
        do {
            try data.write(to: url, options: .atomic)
            return url.path
        } catch {
            Permissions.log("drop: write failed — \(error)")
            Failures.report(.persistFailed, reason: "dropped-image write failed: \(error)")
            return nil
        }
    }

    /// The badge, from the same predicate a keypress uses — but read from the
    /// snapshot, never probed inline. See `waitingCountSnapshot` for why the
    /// inline version was a main-thread subprocess wait on a 1.5s timer.
    func waitingNow() -> Int { waitingCountSnapshot }

    /// Resample the waiting count off the main thread and repaint on change.
    ///
    /// `Coordinator` is a `Sendable` struct and `waitingCount()` touches only
    /// the CLI probe and the store, so the whole call is safe to make from a
    /// detached task; only the repaint comes home.
    func refreshWaitingSnapshot() {
        guard !waitingProbeInFlight, let coordinator else { return }
        waitingProbeInFlight = true
        waitingProbesStarted += 1
        Task.detached(priority: .utility) {
            let count = (try? coordinator.waitingCount()) ?? 0
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.waitingProbeInFlight = false
                self.waitingProbesCompleted += 1
                guard count != self.waitingCountSnapshot else { return }
                self.waitingCountSnapshot = count
                self.updateTitle()
            }
        }
    }
}
