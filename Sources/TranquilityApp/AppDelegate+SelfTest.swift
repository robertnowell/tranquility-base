import AppKit
import TranquilityCore

/// AppDelegate's remaining self-test drills -- slow-transcription
/// recovery and the instant-arm battery (docs/instant-arm.md) -- split
/// out of main.swift (App-lane P7, 24 Aug); see AppDelegate+Permissions.
/// swift's doc comment for why.

/// A tiny thread-safe counter for the selftest's stream-ask ledger.
final class Counter: @unchecked Sendable {
    let lock = NSLock()
    var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// Holds the beat's preparation open for the `beatPileUp` drill, and counts
/// how many copies of the work came to wait on it.
final class DrillHold: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var open = false
    private var arrivals = 0
    var entered: Int { lock.lock(); defer { lock.unlock() }; return arrivals }
    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            arrivals += 1
            if open { lock.unlock(); continuation.resume(); return }
            waiters.append(continuation)
            lock.unlock()
        }
    }
    func release() {
        lock.lock()
        open = true
        let waiting = waiters
        waiters = []
        lock.unlock()
        waiting.forEach { $0.resume() }
    }
}

extension AppDelegate {
    // MARK: - The beat does not pile up (issue 833)

    /// The night of 10 Dec, in three seconds, on the real beat.
    ///
    /// One wait in the beat lasted 11 h 50 min. Each five-second tick queued
    /// another whole beat behind it, 8,519 of them, and when the wait ended
    /// every one ran a grid pass on the main thread: 97 seconds with no
    /// answer, and a force quit.
    ///
    /// The drill holds the beat's preparation open, fires 200 ticks through
    /// the app's own `intakeBeat`, and counts grid passes: while the work is
    /// held, and after it is let go. Counts of this drill's own making, not a
    /// flag: the five-second timer runs through the drill as it always does.
    func beatPileUpDrill() {
        guard let beat = intakeBeat else {
            SelfTest.skipped("beatPileUp", because: "the intake beat is not set up")
            return
        }
        SelfTest.expectLate("beatPileUp")
        let hold = DrillHold()
        let ticks = 200
        prepareForDrill = { await hold.wait() }
        prepareLimit = .milliseconds(500)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.prepareForDrill = nil
                self.prepareLimit = AppDelegate.prepareLimitDefault
                hold.release()
            }
            // The hold has to be the work in flight before the ticks mean
            // anything. A real preparation may be running at launch, and a
            // beat that finds it running starts nothing, so ask again until
            // the hold is reached. Fifteen seconds: the agents probe ahead of
            // it is allowed eight.
            beat()
            var reached = false
            for attempt in 0..<300 where !reached {
                try? await Task.sleep(for: .milliseconds(50))
                reached = hold.entered > 0
                if !reached, attempt % 40 == 39 { beat() }
            }
            guard reached else {
                SelfTest.report("beatPileUp", [("theHoldWasReached", false)])
                return
            }
            let before = self.gridPasses
            for _ in 0..<ticks { beat() }
            try? await Task.sleep(for: .milliseconds(1200))
            let whileHeld = self.gridPasses - before
            let copies = hold.entered
            hold.release()
            try? await Task.sleep(for: .milliseconds(1200))
            let afterRelease = self.gridPasses - before - whileHeld
            SelfTest.report("beatPileUp", [
                ("gridPaintsWhileTheWorkIsHeld", whileHeld >= 1),
                ("ticksDoNotQueuePasses", whileHeld <= 6),
                ("theWorkWasStartedOnce", copies == 1),
                ("releaseStartsNoBurst", afterRelease <= 6),
            ])
            Permissions.log("beatPileUp: ticks=\(ticks) passesWhileHeld=\(whileHeld) "
                + "passesAfterRelease=\(afterRelease) copiesOfTheWork=\(copies)")
        }
    }

    // MARK: - Slow transcription (sanctioned change: open issue #4)

    /// Cancel from the transcribing panel: drop the attempt and return to idle.
    ///
    /// Two mechanisms, both needed: the generation bump guarantees the result is
    /// dropped (reply path) or its send cancelled (readyToSend) even if the
    /// attempt cannot stop; the task cancel actually STOPS it where it can — a
    /// cancelled upload unwinds in milliseconds instead of holding its rung's
    /// full timeout. The audio row was durable before the network was touched,
    /// so nothing is lost: the row lands failed-with-audio, which is exactly
    /// what the recent-audio pane's per-row retry recovers from.
    func cancelTranscription() {
        replyGeneration += 1
        inFlightTranscription?.task?.cancel()
        inFlightTranscription = nil
        recordingDestination = nil
        lastStatusLine = "transcription cancelled, audio kept"
        Permissions.log("transcription: cancelled from the panel; audio is kept")
        // The user door out of the capture state — without it the arbiter would
        // refuse the idle repaint below and strand the panel.
        hud.endCapture(because: "transcription cancelled")
        showIdleGrid()
        rebuildMenu()
    }

    /// Retry from the transcribing panel: supersede the attempt on screen and run
    /// the SAME capture again, from the top of the chain.
    ///
    /// This button used to run the failed-rows sweep, which by construction could
    /// not touch the attempt the user was staring at — the 19 Aug 15:23 taps were
    /// received, re-transcribed some old clips, and changed nothing on screen.
    /// Now: the stalled attempt's result is disowned (generation), its network
    /// work told to stop (cancel), its row retired once it unwinds (so the
    /// recent-audio pane never grows a transcriptless twin), and a fresh attempt
    /// starts over the same audio with the same addressing. The re-entered
    /// transcribing face restarts the elapsed clock — the acknowledgment.
    func retryTranscriptionFromPanel() {
        guard let prior = inFlightTranscription else {
            // A stale tap as the face leaves, or a retry with nothing in
            // flight: sweep past failures, the one thing still worth doing.
            Permissions.log("transcription: retry with nothing in flight; sweeping failed rows")
            retryFailed()
            return
        }
        Permissions.log("transcription: retry from the panel — superseding "
            + "\(prior.utteranceId.prefix(8)) and rerunning the chain")
        replyGeneration += 1
        prior.task?.cancel()
        if let store, let superseded = prior.task {
            Task { @MainActor in
                _ = await superseded.value
                try? store.discardUtterance(id: prior.utteranceId,
                                            because: "superseded by the panel's retry")
            }
        }
        // Restore the addressing facts the superseded attempt consumed, so the
        // re-run resolves to the same session (or launch) the words were
        // spoken to — never a re-derivation (the HTML-button lesson).
        recordingDestination = prior.destination
        sendReply(prior.capture, isRetry: true)
    }

    func open(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Instant-arm selftest (docs/instant-arm.md, evals E2/E4/E5)

    /// Drives the arm window through the REAL handler — real recorder, real
    /// store — and asserts what the unit tests cannot: a tap after arming
    /// leaves zero durable residue (E2: no utterance row, no audio file, no
    /// stream session), the recorder is closed after every abort path (E4),
    /// and the grace-fire→render path stays within the latency budget (E5).
    func runArmSelftest() {
        guard micGranted else {
            Permissions.log("selftest-arm: SKIPPED — microphone not granted")
            return
        }
        guard let store else {
            Permissions.log("selftest-arm: SKIPPED — no store")
            return
        }
        func utteranceCount() -> Int { (try? store.utterances(limit: 10_000).count) ?? -1 }
        func audioFileCount() -> Int {
            (try? FileManager.default.contentsOfDirectory(
                at: QueueStore.audioDirectory, includingPropertiesForKeys: nil).count) ?? -1
        }
        // Stream sessions are counted, not opened: a nil-returning factory
        // proves WHEN the app asks for a stream without touching the network.
        let originalFactory = recorder.streamFactory
        defer { recorder.streamFactory = originalFactory }
        let streamAsks = Counter()
        recorder.streamFactory = { streamAsks.increment(); return nil }

        let rowsBefore = utteranceCount()
        let filesBefore = audioFileCount()

        // A clean stage first: --selftest-hud's pendingSend drill leaves the
        // panel owning the stage, which would (correctly) refuse both the
        // idle repaint and the arming face and turn this into a test of the
        // wrong thing.
        hud.endCapture(because: "selftest-arm setup")

        // E5: the grace-fire→render path, timed directly. The handler's own
        // ordering (render BEFORE recorder.start) is the review-level half,
        // documented in docs/instant-arm.md.
        showIdleGrid()
        let renderStart = Date()
        hud.showArming(target: "selftest")
        let renderMs = Date().timeIntervalSince(renderStart) * 1000
        hud.revertArming(because: "selftest E5 timing")
        Permissions.log(String(format:
            "selftest-arm E5: grace-fire→render %.1fms (budget 30ms) %@",
            renderMs, renderMs <= 30 ? "PASS" : "FAIL"))

        // E2 + E4, abort from the visible grid: arm, then tap-abort.
        handle(.armWindowOpened(pressedAt: Date()))
        let armedOk = recorder.isRecording && hud.state.name == "arming"
        handle(.armAborted)
        let gridAbort = !recorder.isRecording && streamAsks.value == 0
        Permissions.log("selftest-arm abort[grid]: armed=\(armedOk) "
            + "micClosed=\(!recorder.isRecording) streams=\(streamAsks.value) "
            + "state=\(hud.state.name) \(armedOk && gridAbort ? "PASS" : "FAIL")")

        // Abort from hidden: arming surfaced the panel; the revert re-hides.
        hud.hide()
        handle(.armWindowOpened(pressedAt: Date()))
        let surfaced = hud.isOnScreen && hud.state.name == "arming"
        handle(.armAborted)
        let rehidden = !hud.isOnScreen && hud.state.name == "hidden"
            && !recorder.isRecording
        Permissions.log("selftest-arm abort[hidden]: surfaced=\(surfaced) "
            + "rehidden=\(rehidden) \(surfaced && rehidden ? "PASS" : "FAIL")")

        // E4's other abort leg: arm → hold resolves (upgrade) → replyAborted.
        // The stream ask here is EXPECTED — hold-resolution is where streams
        // have always been created; the abort still leaves no residue. The
        // reply is addressed to a synthetic conversation so the selftest can
        // never markHeard a REAL waiting session (prod-data guard).
        showIdleGrid()
        activeConversation = ("selftest-arm", "selftest-arm", nil)
        defer { activeConversation = nil }
        handle(.armWindowOpened(pressedAt: Date()))
        handle(.replyBegan)
        let upgraded = recorder.isRecording && streamAsks.value == 1
        handle(.replyAborted)
        let replyAbortClean = !recorder.isRecording
        Permissions.log("selftest-arm abort[upgrade]: upgraded=\(upgraded) "
            + "micClosed=\(replyAbortClean) "
            + "\(upgraded && replyAbortClean ? "PASS" : "FAIL")")

        // E2's ledger: nothing durable moved across any of the above.
        let rowsAfter = utteranceCount()
        let filesAfter = audioFileCount()
        let clean = rowsAfter == rowsBefore && filesAfter == filesBefore
        Permissions.log("selftest-arm E2: utteranceRows \(rowsBefore)→\(rowsAfter) "
            + "audioFiles \(filesBefore)→\(filesAfter) "
            + "\(clean ? "PASS" : "FAIL")")
        showIdleGrid()
    }

    /// The drill for rule 9 on the badge path (incident 51344D00, thread 0).
    ///
    /// `refresh()` runs on a 1.5-second timer and used to reach
    /// `Coordinator.waitingCount()` inline, which spawns `claude agents --json`
    /// with an 8-second deadline. The crash report that caught the Speech trap
    /// also caught the main thread sitting in that wait. The repair is a
    /// snapshot sampled off-main; this is what holds it there.
    ///
    /// Three checks, because timing alone is not enough to tell the two designs
    /// apart — a warm 6-second cache makes the OLD code fast too, so a drill
    /// that only timed `refresh()` would pass on a broken build most runs.
    ///
    ///   `refreshIsCheap`      — the paint path itself never pays for a probe.
    ///   `probeRanOffMain`     — the replacement mechanism actually completes,
    ///                           so "fast" is not "fast because it does nothing".
    ///   `probeIsNotReentrant` — a second tick while one is in flight does not
    ///                           stack another child process behind it.
    func refreshIsCheapDrill() {
        var worst: TimeInterval = 0
        for _ in 0..<5 {
            let t0 = Date()
            refresh()
            worst = max(worst, Date().timeIntervalSince(t0))
        }

        // Counters, not the in-flight flag. The flag belongs to whichever probe
        // is current, and this app starts one every 1.5 seconds, so reading it
        // answers "is A probe running" and never "did MINE finish". Asserting
        // on it failed on the first deploy that ran this drill, on a build
        // whose repair was working perfectly: worstRefresh=4ms, badge=15, and
        // a flag that read true because the timer had started the next one.
        // A count that went up cannot be somebody else's.
        let startedBefore = waitingProbesStarted
        let completedBefore = waitingProbesCompleted
        refreshWaitingSnapshot()
        refreshWaitingSnapshot()          // second call, same instant
        let startedByTwoCalls = waitingProbesStarted - startedBefore

        let exitsStartedBefore = exitProbesStarted
        let exitsCompletedBefore = exitProbesCompleted
        let exitStart = Date()
        observeExits()
        observeExits()
        let exitRequestTime = Date().timeIntervalSince(exitStart)
        let exitsStartedByTwoCalls = exitProbesStarted - exitsStartedBefore

        // 15s, not 10: `sessions()` allows the CLI an 8-second deadline and
        // then two more seconds to drain its pipes, so 10 is exactly the worst
        // case it is meant to tolerate rather than comfortably past it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self else { return }
            SelfTest.report("refreshIsCheap", [
                ("paintNeverProbes", worst < 0.1),
                ("probeCompletedOffMain", self.waitingProbesCompleted > completedBefore),
                ("probeIsNotReentrant", startedByTwoCalls == 1),
                ("exitObservationNeverBlocksPaint", exitRequestTime < 0.1),
                ("exitObservationCompletedOffMain", self.exitProbesCompleted > exitsCompletedBefore
                    && self.exitProbeRanOffMain),
                ("exitObservationIsNotReentrant", exitsStartedByTwoCalls == 1),
            ])
            Permissions.log("refreshIsCheap: worstRefresh=\(Int(worst * 1000))ms "
                            + "badge=\(self.waitingCountSnapshot) "
                            + "exitRequest=\(Int(exitRequestTime * 1000))ms")
        }
    }

    /// A start that the account refused says so on a card about that agent
    /// (10 Dec 2026).
    ///
    /// A tap on an agent whose saved login could not be verified drew
    /// "Couldn't open … The command that starts it by hand is on your
    /// clipboard", under the name of the agent whose card was on stage
    /// before. The reason reached the log only. The card now names the agent
    /// that did not start and says the account's sentence.
    func refusedStartDrill() {
        let prior = Track.suppressed
        Track.suppressed = true
        defer { Track.suppressed = prior }
        hud.endCapture(because: "reset refused-start drill")
        _ = hud.showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("The last message of the first agent."),
            sessionId: "refused-start-first", pid: nil, project: "First agent", cwd: nil)
        let reason = "Could not verify the saved login. Reconnect this account before launching."
        let card = "Couldn't start Second agent. \(reason)"
        // An agent with nothing recorded: the reason is the card.
        showNotStarted(sessionId: "refused-start-second", name: "Second agent",
                       chip: Self.accountRefusedChip, card: card, hasMessage: false)
        hud.panel?.contentView?.layoutSubtreeIfNeeded()
        let title = hud.titleLabel.stringValue
        var checks: [(String, Bool)] = [
            ("theCardIsAboutTheAgentThatDidNotStart",
             hud.currentTarget?.sessionId == "refused-start-second"),
            ("itsTitleNamesThatAgent", title.contains("Second agent")),
            ("notTheAgentOfTheCardBefore", !title.contains("First agent")),
            ("itSaysTheAccountsSentence", hud.face.body.contains(reason)),
            ("itOffersNoCommandForATerminal", !hud.face.body.contains("clipboard")),
        ]

        // An agent with a recorded message (10 Dec 2026: "when I just wanna
        // see the message"). The card is the message, and the reason is the
        // chip. The drill shows the message itself, where the app asks the
        // announcer for it.
        hud.showIdle(rows: [])
        hud.clearReceipt()
        _ = hud.showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("The last message of the first agent."),
            sessionId: "refused-start-first", pid: nil, project: "First agent", cwd: nil)
        let message = "The last message of the third agent."
        var asked: [String] = []
        showNotStarted(
            sessionId: "refused-start-third", name: "Third agent",
            chip: Self.accountRefusedChip, card: "Couldn't start Third agent. \(reason)",
            hasMessage: true,
            showMessage: { [hud] id in
                asked.append(id)
                _ = hud.showAnnouncement(
                    spoken: SpokenTextSanitizer().sanitize(message),
                    sessionId: id, pid: nil, project: "Third agent", cwd: nil)
            })
        hud.panel?.contentView?.layoutSubtreeIfNeeded()
        let chip = hud.receiptChip?.stringValue ?? ""
        checks += [
            ("withAMessageTheCardIsTheMessage",
             asked == ["refused-start-third"] && hud.face.body == message),
            ("underThatAgentsName", hud.titleLabel.stringValue.contains("Third agent")
                && hud.currentTarget?.sessionId == "refused-start-third"),
            ("theReasonIsNotTheCard", !hud.face.body.contains("Couldn't start")),
            ("theReasonIsTheChip", hud.receiptIsShowing
                && chip.localizedCaseInsensitiveContains("needs a new sign-in")),
        ]
        SelfTest.report("refusedStart", checks)
        hud.clearReceipt()
        hud.showIdle(rows: [])
    }

    @discardableResult
    func transcriptionNoSpeechDrill() -> Bool {
        let prior = Track.suppressed
        Track.suppressed = true
        defer { Track.suppressed = prior }
        let failures = Failures.reportedCount
        let body = "Keep this agent's findings on this card."
        func showCard() {
            hud.endCapture(because: "reset no-speech drill")
            _ = hud.showAnnouncement(
                spoken: SpokenTextSanitizer().sanitize(body),
                sessionId: "no-speech-agent", pid: nil, project: "Original agent",
                cwd: nil, eventId: "no-speech-event", placard: "FINDINGS")
            hud.face.spokenUpTo = 7
            hud.render()
        }
        func sameCard() -> Bool {
            hud.state == .speaking(eventId: "no-speech-event")
                && hud.face.body == body && hud.face.title == "Original agent"
                && hud.face.placardOverride == "FINDINGS"
                && hud.face.spokenUpTo == 7
                && hud.currentTarget?.sessionId == "no-speech-agent"
        }
        showCard()
        _ = hud.showArming(target: "Original agent")
        hud.showListening(level: { 0 })
        hud.showTranscribing("Checking no-speech response", onCancel: {}, onRetry: {})
        finishWithoutRecognizedSpeech()
        var checks: [(String, Bool)] = [
            ("originalCardAndAgentPreserved", sameCard()),
            ("captureControlsClosed", !hud.state.ownsStage
                && hud.face.transcription == nil && hud.face.captureNote == nil),
            ("noFailureReported", Failures.reportedCount == failures),
            ("briefSpeechNotice", hud.notice == "No speech detected"),
            ("neutralNotice", hud.noticeLens.color == StateLegend.Lens.content.color),
        ]
        hud.noticeExpiry?.perform()
        checks.append(("expiryKeepsTheCard", sameCard() && hud.notice == nil))

        // The early short/quiet recording route must keep the card too.
        showCard()
        hud.showListening(level: { 0 })
        reportNothingHeard(because: "no-speech drill: short recording")
        checks.append(("earlySilenceKeepsTheCard", sameCard() && !hud.state.ownsStage))

        // With no card underneath, return to the grid rather than retain the
        // temporary "Transcribing" body as if it were an agent's message.
        hud.showIdle(rows: [])
        hud.showListening(level: { 0 })
        hud.showTranscribing("Temporary transcription text", onCancel: {}, onRetry: {})
        finishWithoutRecognizedSpeech()
        checks.append(("gridOriginReturnsToGrid", hud.state.name == "idle"
            && hud.face.body != "Temporary transcription text"))
        checks.append(("allEmptyPathsRemainNonFailures", Failures.reportedCount == failures))
        SelfTest.report("transcriptionNoSpeech", checks)
        hud.dismiss()
        return checks.allSatisfy(\.1)
    }

}

// MARK: - Keep-audio drill (ruling-an-open-microphone-is-a-promise)

/// Runs the keep-audio data-path drill (Core's `KeepAudioDrill`) and reports
/// each group through `SelfTest`. The logic lives in Core so `tbase keepdrill`
/// runs the same checks; this is only the reporting shim. No mic, no real
/// store, no global input — see `KeepAudioDrill`.
func runKeepAudioDrill() {
    do {
        for group in try KeepAudioDrill.run() {
            SelfTest.report(group.name, group.checks.map { ($0.name, $0.passed) })
        }
    } catch {
        SelfTest.report("keepAudio", [("drillRan", false)])
        Permissions.log("selftest keepAudio: FAIL — \(error)")
    }
}
