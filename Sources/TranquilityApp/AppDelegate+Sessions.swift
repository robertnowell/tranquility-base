import AppKit
import TranquilityCore

/// AppDelegate's deep-link handling and session lifecycle -- opening a
/// tranquilitybase:// URL, sending a reply, starting/reviving/going to a
/// session -- split out of main.swift (App-lane P7, 24 Aug). Named for
/// what it actually holds, not the old "Deep links" MARK it grew under:
/// that comment undersold it by the time this pass found it, sitting
/// alongside `sendReply`, `newSession`, `goToSession`, `revive` and the
/// rest of session management with no MARK of their own.

extension AppDelegate {
    // MARK: - Deep links

    /// tranquilitybase://discuss?session=ID&ref=PATH   open that agent
    /// tranquilitybase://hear?session=ID               speak that session's summary
    /// tranquilitybase://reply?session=ID              open the mic, route the reply there
    /// tranquilitybase://show                          raise the panel
    /// tranquilitybase://hub?url=HUB_URL               that hub page in the Hub window
    ///
    /// `discuss` is the one a generated page links to, and it is deliberately
    /// the calmest of the four: it puts you in front of the agent — panel up,
    /// its card, its last summary spoken — and stops there. Opening a
    /// microphone because someone clicked a link in a document would be the app
    /// deciding you had something to say; the card already carries the reply
    /// and the tab for when you do.
    ///
    /// This is what lets a local HTML page carry live buttons: an <a href> to a
    /// custom scheme needs no server and no CORS, and the browser confirms before
    /// launching the app, which is the guard against drive-by pages. A reply link
    /// only ever OPENS the microphone with the panel visibly listening — nothing
    /// records silently, and nothing sends without the usual undo window.
    func application(_ application: NSApplication, open urls: [URL]) {
        // LaunchServices may choose the installed Prod bundle while a Dev build
        // owns the shared app lock (or vice versa). `application(open:)` arrives
        // BEFORE `applicationDidFinishLaunching`, so acting here made the doomed
        // newcomer draw a card and then exit 50ms later. Queue first. The owner
        // handles these directly; a rejected newcomer forwards them to it before
        // exiting (see main.swift).
        pendingDeepLinks.append(contentsOf: urls)
        drainPendingDeepLinksIfReady()
    }

    /// Act only in the process that owns the panel, hotkey and queue.
    func drainPendingDeepLinksIfReady() {
        guard deepLinksReady, !pendingDeepLinks.isEmpty else { return }
        let urls = pendingDeepLinks
        pendingDeepLinks.removeAll()
        handleDeepLinks(urls)
    }

    private func handleDeepLinks(_ urls: [URL]) {
        for url in urls {
            // Parsing lives in Core, where it is tested. This layer only acts.
            let parsed = DeepLink.parse(url)
            let action = url.host ?? ""
            let session: String?
            let ref: String?
            switch parsed {
            case let .discuss(s, r): session = s; ref = r
            case let .home(s, r):    session = s; ref = r
            case let .hear(s):       session = s; ref = nil
            case let .reply(s):      session = s; ref = nil
            case let .rung(s, _):    session = s; ref = nil
            case let .say(s, _):     session = s; ref = nil
            case .mute:              session = nil; ref = nil
            case .show, .connect, .new, .hub, .unknown: session = nil; ref = nil
            }
            Permissions.log("deeplink: \(action) session=\(session?.prefix(8) ?? "-")")
            var link: [String: TrackValue] = ["action": Track.token(from: action),
                                              "names_agent": .bool(session != nil)]
            if let session { link["agent_id"] = Track.hash(session) }
            Track.record("deep_link", link)
            // A deeplink is an instruction that arrived and is being carried
            // out, so it reads as recognized — the same green a gesture gets.
            hud.acknowledge(.recognized)

            switch action {
            case "hub":
                // A page an agent opened with hq-open: offered, never forced.
                // With the window open it is left alone (ruled 29 Sep); with
                // none, it opens on the page. No address, or not the hub's:
                // the window's home, unless it is already showing something.
                if case let .hub(url) = parsed, let url, HubWindow.shared.offer(url) { break }
                if HubWindow.shared.window?.isVisible != true { HubWindow.shared.showHub() }
            case "discuss":
                discuss(session: session, ref: ref)
            case "hear":
                // Hands-free: the orb stays and the session speaks its stored brief;
                // the card is for hands. Prefixes resolve here, since the manager
                // often has only the first eight characters of an id.
                if managerIsOn, let session = resolveSession(session), let store,
                   let announcement = try? ManagerJSON.announcement(store: store, sessionId: session) {
                    speakForManager(session: session, spoken: announcement.spoken, placard: "HEAR")
                } else {
                    announceNext(only: resolveSession(session))
                }
            case "rung":
                // The manager asking for one rung of the ladder, in the
                // session's own voice. Speak-only, like `hear`.
                guard case let .rung(_, kind) = parsed, let session = resolveSession(session), let kind,
                      let store, let rung = try? ManagerJSON.rung(store: store, sessionId: session, kind: kind)
                else { hud.showResult("That rung is empty for this turn."); break }
                speakForManager(session: session, spoken: rung.spoken, placard: rung.kind.rawValue)
            case "mute":
                // Stop the voice, whoever is speaking. Nothing else changes.
                announceTask?.cancel()
                coordinator?.speech.stop()
                Permissions.log("manager: mute")
                if managerIsOn { hud.setManagerState(StatusHUD.orbState, line: "listening") }
            case "say":
                // The manager handing the session a line to say in its own
                // voice: a custom answer about its work. Capped and sanitized;
                // it reaches the synthesizer and nothing else.
                guard case let .say(_, text) = parsed, let session = resolveSession(session), let text else { break }
                let spoken = SpokenTextSanitizer().sanitize(text, allowing: [])
                speakForManager(session: session, spoken: spoken, placard: "SAY")
            case "reply":
                // A deep link may not record. It is the one rule this surface
                // has that the others do not need: any page in any browser can
                // fire one of these, and a link that opens a live microphone is
                // a page deciding you had something to say. The browser's
                // consent sheet is not consent to be recorded — it is consent
                // to open an app.
                //
                // So this lands you on the agent with the reply ARMED and waits
                // for a gesture you make yourself. One ⌥ tap and you are
                // speaking, which is the same gesture the card has always used;
                // the link's job ends at putting the target in front of you.
                _ = try? coordinator?.intake()
                // The page names its session; that is the whole point of the
                // button. Unknown id → say so, never fall back to a guess about
                // which agent your words belong to.
                guard let session,
                      let target = try? store?.allKnownSessions()
                          .first(where: { $0.sessionId == session }) else {
                    hud.showResult("That page's agent isn't in the log.")
                    break
                }
                guard !recorder.isRecording else { break }
                let live = ((ClaudeAgentsCLI().sessions() ?? [])
                    + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                    .first(where: { $0.sessionId == session })
                let name = tabDisplayName(for: target, live: live)
                hud.adoptTarget(sessionId: session, pid: live?.pid,
                                label: name, cwd: target.cwd)
                recordingDestination = .session(session)
                activeConversation = (session, name, target.cwd)
                showPanel()
                announceNext(only: session)
                if !micGranted {
                    // Said once, on arrival, rather than discovered at the press.
                    hud.note("The microphone isn't granted: Settings › Privacy › "
                             + "Microphone before you can reply.")
                }
            case "home":
                // The agent's own page. Written after every turn, so it exists
                // for any session that has ever been summarized; for one that
                // has not, there is nothing to show and the invitation is the
                // honest answer.
                if session.map({ openHub(session: $0) }) != true {
                    inviteNewSession(for: ref)
                }
            case "show":
                showPanel()
            case "new":
                // The same call the button and the menu item make; nothing
                // is decided here that they do not decide.
                let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first(where: { $0.name == "account" })?.value
                newSession(targetID: target)
            case "connect":
                // "Begin", and nothing else: the link carries no token and no
                // address, so this is the same flow the Setup row starts. The
                // panel comes up because the phrase to compare is on it.
                showPanel()
                HubConnect.shared.onChange = { [weak self] in
                    if let note = HubConnect.shared.note { self?.hud.note(note) }
                }
                HubConnect.shared.begin()
                if let note = HubConnect.shared.note { hud.note(note) }
            default:
                Permissions.log("deeplink: unknown action \(action)")
            }
        }
    }

    /// The one report this turn just wrote, if any: the newest recorded
    /// artifact, on disk, stamped after the PREVIOUS turn's brief — which is
    /// when this turn began. An artifact from an earlier turn is the hub's
    /// job. A page rewritten this turn counts: its stamp moves with every
    /// write (the hook's line, or the reconciler's since 23 Sep), and the
    /// newest stamp wins, not the last line.
    func freshReport(session: String) -> String? {
        guard let store else { return nil }
        // The rule lives in the store, where it is tested and drilled: newest
        // by stamp since the previous brief, not the last line (23 Sep).
        return ArtifactStore.freshReport(for: session, store: store,
                                         root: QueueStore.supportDirectory.path)
    }

    /// The hub, rewritten fresh and then shown. One code path for both of its
    /// doors — the card's second door and the `home` deep link — so the page
    /// the button opens and the page the link opens cannot drift. Returns
    /// false when the session has no briefs yet, and the caller decides what
    /// an absent hub means (the card hides the door; the deep link invites).
    @discardableResult
    func openHub(session: String) -> Bool {
        guard let store,
              let file = try? HomeBase.write(sessionId: session, store: store)
        else {
            Permissions.log("openHub: no briefs for \(session.prefix(8))")
            return false
        }
        // The local hub is still written (it is the offline export and what
        // the file:// footers reach); the door itself opens the agent in the
        // hub app when one is configured.
        let target = HubApp.openURL(session: session) ?? file
        if !HubWindow.shared.show(target), BrowserFocus.reveal(target, app: HubApp.baseURL) == .notFound {
            NSWorkspace.shared.open(target)
        }
        return true
    }

    /// "Discuss with agent", from a page that agent wrote.
    ///
    /// The same thing as tapping that agent's row in the grid (ruled 9 Sep,
    /// on a report whose Codex agent had finished and exited: the button
    /// opened a card, spoke it, and left the agent dead, while the grid's tap
    /// on that row would have revived it). So the rows are built HERE, by the
    /// one builder the grid and Past Agents share, the session's row is found
    /// in them, and the row's own verb runs through the same three calls
    /// `sessionRowTapped` makes. No second routing table to drift.
    ///
    /// Every outcome logs which way it went, including the card. The old
    /// card branch was the only one of three that wrote nothing, which is
    /// why tonight's click read as "it did nothing" when it had done exactly
    /// what it was told.
    func discuss(session: String?, ref: String?) {
        // Sweep first, for the same reason `reply` now does: a page can be
        // clicked before its own session has been filed.
        _ = try? coordinator?.intake()
        let rows = sessionRowsNow()
        // A footer may name the 8-character slug rather than the full session
        // id: an exact row wins, then a unique prefix.
        let row: SessionRow? = session.flatMap { id in
            if let exact = rows.first(where: { $0.id == id }) { return exact }
            let prefixed = rows.filter { $0.id.hasPrefix(id) }
            return prefixed.count == 1 ? prefixed[0] : nil
        }
        // No row: the store may still know it (out of the scan window, or a
        // headless session that never gets a row), and a recorded turn is a
        // card worth reading.
        let resolved: String? = row?.id ?? session.flatMap { id in
            if ((try? store?.latestStop(for: id)) ?? nil) != nil { return id }
            return (try? store?.sessionId(matching: id)) ?? nil
        }
        let known = resolved.flatMap { id in try? store?.latestStop(for: id) } ?? nil
        let action = row.map { SessionRow.action(for: $0) }
        let destination = DeepLink.discussDestination(rowAction: action,
                                                      lamp: row?.lamp,
                                                      hasCompletedTurn: known != nil)
        let who = resolved?.prefix(8) ?? session?.prefix(8) ?? "-"
        Permissions.log("deeplink: discuss, \(who) row="
            + (row.map { "\($0.lamp)" + ($0.revivable ? " revivable" : "") } ?? "none")
            + " turn=\(known != nil) -> \(destination)")
        var routed: [String: TrackValue] = ["to": Track.token(from: "\(destination)"),
                                            "has_row": .bool(row != nil)]
        if let resolved { routed["agent_id"] = Track.hash(resolved) }
        Track.record("discuss_routed", routed)
        switch destination {
        case .conversationCard:
            guard let resolved else { return }
            // The green row's own move: raise the panel, then read that
            // session's last summary onto the stage. `announceNext(only:)` is
            // deliberately outside the unheard filter, so this answers however
            // many times you click it.
            showPanel()
            announceNext(only: resolved)
        case .agentTerminal:
            guard let resolved else { return }
            goToSession(resolved)
        case .agentShell(let command, let directory):
            openShell(command, in: directory)
        case .agentPane(let name):
            attachPane(name)
        case .agentPage(let url):
            // The remote half of `agentTerminal`. `goToSession` focuses a pane
            // this Mac owns, and a remote agent has none; its provider already
            // told us where it lives. Same intent, different door, decided by
            // the row rather than by anything here asking what it is.
            NSWorkspace.shared.open(url)
        case .revive:
            guard let row else { return }
            // `revive` speaks the stored brief first and resumes behind it, so
            // the card you would have got anyway appears, with the agent coming
            // back under it. The panel is raised first: a row tap already has
            // the grid on stage, a link click may not.
            showPanel()
            revive(row.id, name: row.name)
        case .refused:
            guard let row else { return }
            // The grid's own refusal: unlit and unproven, or its directory is
            // gone. Said on the panel rather than swallowed.
            showPanel()
            hud.refuseRowTap(row.id)
        case .invitation:
            inviteNewSession(for: ref)
        }
    }

    /// The invitation. Without a `ref` there is nothing to open with and
    /// nothing to say about it, so this stays silent rather than offering a
    /// blank session — the grid's own NEW AGENT row is the door for that.
    func inviteNewSession(for ref: String?) {
        // A page can put any string in a URL; it cannot put a file on your
        // disk. Everything the invitation goes on to build — a directory, a
        // prompt, a shell command — is derived from a path that got past this,
        // which is why the check lives in Core with tests around it.
        guard let subject = DeepLink.subject(
            from: ref, exists: { FileManager.default.fileExists(atPath: $0) })
        else {
            Permissions.log("invitation: refused ref \(ref ?? "-")")
            hud.showResult("That page names an agent this Mac has no record of, "
                           + "and nothing this Mac can open instead.")
            return
        }
        hud.showNewSessionInvitation(
            artifact: subject.name,
            directory: abbreviatingHome(subject.directory),
            ref: subject.reference)
    }

    /// `~` back, for display only: an absolute home path eats the width the
    /// artifact's own name needs, and the grid abbreviates the same way.
    func abbreviatingHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// The one answer to every way a recording can come back with no words in
    /// it — the silence gate below, and the `nothingRecorded` throw in
    /// `.replyEnded`, which is the same event seen one layer down and used to be
    /// answered completely differently ("Nothing recorded." over the grid, or a
    /// failure card, depending on which threshold you happened to trip).
    ///
    /// Three tiers, and the axis is how long the microphone was OPEN — never how
    /// much audio came back. `Recorder.lastOpenSeconds` says why: a dead device
    /// reports a zero-length recording however long you held the key, so buffer
    /// length cannot tell a slip of the thumb from broken hardware.
    ///
    ///   under 2s           nothing at all. You tapped the key or changed your
    ///                      mind. You did not make an error, and a screen that
    ///                      appears for a slip teaches you to fear the key.
    ///   2s+, some signal   a neutral notice beneath the same card, on its own
    ///                      clock. The microphone closes; the card stays.
    ///   5s+, NO signal     a card. The one tier saying it again will not fix:
    ///                      the input is dead, the fix is a setting, so it holds
    ///                      the stage and offers the door out.
    func finishWithoutRecognizedSpeech() {
        // Robert, 09 Sep: "you should still be on the same card." The
        // recording is kept; only the capture controls leave the card.
        if !hud.endCaptureKeepingCard(because: "no speech detected") {
            showIdleGrid()
        }
        lastStatusLine = "No speech detected"
        hud.flashNotice(StateLegend.noWordsNotice, lens: .content,
                        seconds: 3, underCard: true)
    }

    func reportNothingHeard(because reason: String) {
        let held = recorder.lastOpenSeconds
        let signal = recorder.peakLevel > 0
        Track.record("capture_refused", [
            "reason": Track.token(from: reason),
            "capture_id": Track.hash(recorder.captureID),
            "seconds": .double((Double(held) * 100).rounded() / 100),
            "peak_bucket": .token(recorder.peakLevel < 0.005 ? "silent"
                                  : recorder.peakLevel < 0.05 ? "quiet" : "audible"),
        ])
        Permissions.log(String(format: "nothing heard (%@): held %.2fs, peak %.4f",
                               reason, held, recorder.peakLevel))
        let keptCard = hud.endCaptureKeepingCard(because: reason)
        if held >= Self.deviceFaultHold, !signal {
            let device = AudioInputDevice.resolve()
            lastStatusLine = "\(StateLegend.Glyph.needsYou) no audio from "
                + (device?.name ?? "the input device")
            hud.showDeviceFault(StateLegend.noAudioMessage(device: device))
        } else {
            lastStatusLine = "nothing heard"
            if !keptCard { showIdleGrid() }
            if held >= Self.notionalUtterance {
                hud.flashNotice(StateLegend.noWordsNotice, lens: .content,
                                seconds: 3, underCard: true)
            }
        }
        rebuildMenu()
    }

    /// Hold: transcribe and route the reply back to whichever session last
    /// spoke.
    ///
    /// `isRetry` marks a re-run of a capture the panel's Retry superseded: the
    /// silence gate is skipped (these bytes already passed it once, and the
    /// recorder's peak may belong to a later arm by now) and the face says
    /// "Retrying" — re-entering `.transcribing` restarts the elapsed clock,
    /// which is the visible acknowledgment the first Retry never had.
    /// Whether stopping the app now would lose words. Read by the in-flight
    /// guard every second and written to `CaptureMarker`, which the deploy
    /// scripts wait on. Every leg of the promise, in the order a reply takes
    /// it: mic open, transcribing, the read-back countdown, keystrokes in
    /// flight to a terminal.
    var utteranceInFlight: Bool { utteranceInFlightReason != "idle" }

    var utteranceInFlightReason: String {
        if recorder.isRecording { return "mic open" }
        if inFlightTranscription != nil { return "transcribing" }
        switch hud.state {
        case .transcribing: return "transcribing"
        case .pendingSend: return "read-back countdown"
        default: break
        }
        if !delivering.inFlightSessions().isEmpty { return "delivering" }
        return "idle"
    }

    /// Audio the app got back after losing it — a kept file adopted at boot
    /// or on abandon — is transcribed once, unasked, so the words are in
    /// Recents and not only the sound. Ruled 14 Sep 2026: "even if that
    /// happens, the transcription should be in Recents." One attempt per
    /// capture, through the ordinary chain; a row it cannot transcribe stays
    /// for a human's Retry, and the 13 Aug rule against re-spending on
    /// FAILED rows is untouched. Never delivered: the target it was spoken
    /// to is a restart ago, and a paste with no read-back is the one thing
    /// worse than a lost reply.
    func transcribeRecovered(_ ids: [String], because trigger: String) {
        guard let store, !ids.isEmpty else { return }
        Task { @MainActor in
            for id in ids {
                do {
                    guard let row = try await store.retryTranscription(utteranceId: id, trigger: trigger) else { continue }
                    let seconds = Int((row.audioDurationMs ?? 0) / 1000)
                    if let text = row.transcriptText, !text.isEmpty {
                        Permissions.log("recovered: \(id.prefix(8)) (\(seconds)s) → \(text.count) chars (\(row.transcriptProvider ?? "?"))")
                        hud.note("Recovered a \(seconds >= 60 ? "\(seconds / 60)m\(String(format: "%02d", seconds % 60))s" : "\(seconds)s") recording. Transcript in Recents.")
                    } else {
                        Permissions.log("recovered: \(id.prefix(8)) (\(seconds)s) → no transcript (\(row.transcriptionOutcome ?? "?")); Retry in Recents")
                    }
                    Track.record("audio_recovered", ["trigger": .token(trigger),
                                                     "outcome": row.transcriptText == nil ? "no_transcript" : "transcribed",
                                                     "audio_ms": .int(Int(row.audioDurationMs ?? 0))])
                } catch {
                    Permissions.log("recovered: \(id.prefix(8)) transcription failed: \(error)")
                }
            }
            hud.updateRecentAudio(events: recentAudioEvents())
        }
    }

    /// A capture ended by Dismiss (the button, the menu bar toggle, Escape's
    /// teardown): kept and transcribed into Recents, never sent. The durable
    /// half is `QueueStore.keepDismissedCapture`; this is the app's wrapper —
    /// the peak the recorder measured, the stream the recorder opened, the
    /// log line, and the pane refresh. Off the gesture's thread for the
    /// transcription, back on main for the paint (rule 9).
    func keepDismissedCapture(_ capture: Recorder.Capture, stream: StreamedUtterance?) {
        guard let store else { return }
        let seconds = Double(capture.pcm16.count) / 2.0 / 16_000.0
        let peak = recorder.peakLevel
        let id = UUID().uuidString
        Permissions.log(String(format: "dismiss: keeping %.1fs (peak %.4f) as ", seconds, peak)
                        + id.prefix(8) + ", transcribing")
        Task { @MainActor in
            do {
                let streamed = await stream?.finish()
                let row = try await Track.$captureID.withValue(capture.id) {
                    try await store.keepDismissedCapture(
                        pcm16: capture.pcm16, sampleRate: 16_000, peak: peak, chain: RecoveryChain(),
                        streamed: streamed, streamHadRecognizedText: stream?.hasRecognizedText ?? false,
                        streamNoSpeechProvider: stream?.noSpeechProvider,
                        preWritten: capture.fileURL, utteranceId: id)
                }
                if let row {
                    Permissions.log("dismiss: kept \(id.prefix(8)) → "
                        + "\(row.transcriptText.map { "\($0.count) chars" } ?? "no transcript") "
                        + "(\(row.transcriptProvider ?? "no provider"), \(row.status.rawValue))")
                } else {
                    Permissions.log("dismiss: room tone, nothing kept")
                }
            } catch {
                Permissions.log("dismiss: keep failed: \(error)")
                Failures.report(.transcriptionProvider, reason: "dismissed capture not kept: \(error)",
                                card: "Couldn't keep that recording. Audio kept.")
            }
            self.hud.updateRecentAudio(events: self.recentAudioEvents())
        }
    }

    func sendReply(_ capture: Recorder.Capture, isRetry: Bool = false) {
        guard let coordinator else { return }
        // Unpacked once, at the top, from the value stop() returned. Both of
        // these used to be read separately — the samples from the return, the
        // file from mutable state on the recorder — which is how a later capture
        // could have replaced one without the other.
        let pcm = capture.pcm16
        let capturedFile = capture.fileURL
        // This utterance's live stream, if one opened. finish() is nil on any
        // stream trouble, and the file path below recovers exactly as before.
        let liveStream = recorder.takeStream()
        // Silence gate. Whisper transcribes near-empty audio into training-data
        // boilerplate — a 765ms accidental capture became "MBC 뉴스 이덕영입니다."
        // and was SENT. A recording that is too short or never rose above the
        // noise floor is refused before any model touches it: hallucinated words
        // in a real terminal are worse than asking you to speak again.
        let seconds = Double(pcm.count) / 2.0 / 16_000.0
        if !isRetry, seconds < 0.5 || recorder.peakLevel < Recorder.silenceFloor {
            Permissions.log(String(format:
                "send: refused, silence gate (%.2fs, peak %.4f)", seconds, recorder.peakLevel))
            recordingDestination = nil
            if seconds < 0.5 {
                // Refused here, the write-ahead file has no row and never
                // will; left alone it sits as `.wav.live` — the shape of a
                // kept capture — until the 72h reap. Thirteen of them were on
                // disk on 14 Sep. Under half a second is room tone: cleanup.
                if let capturedFile { try? FileManager.default.removeItem(at: capturedFile) }
            } else if let store {
                // Long enough to be words, too quiet to send unread. Ruled
                // 14 Sep 2026: salvageable audio is salvaged. A row with Play
                // and Retry, no provider spent unasked.
                if let row = try? store.keepUntranscribed(pcm16: pcm, sampleRate: 16_000,
                                                           preWritten: capturedFile, because: "silence_gate") {
                    Permissions.log("send: quiet capture kept untranscribed as \(row.id.prefix(8))")
                    Track.record("capture_kept", ["reason": "silence_gate", "outcome": "kept_untranscribed",
                                                  "audio_ms": .int(Int(seconds * 1000))])
                    hud.updateRecentAudio(events: recentAudioEvents())
                }
            }
            reportNothingHeard(because: seconds < 0.5 ? "too short" : "below signal threshold")
            return
        }
        let mine = replyGeneration
        // Pre-minted so the attempt's row is addressable BEFORE the attempt
        // resolves — the panel's Retry retires it by this id (issue: the two
        // 19 Aug retry taps that could not reach the capture on screen).
        let attemptId = UUID().uuidString
        inFlightTranscription = InFlightTranscription(
            capture: capture, utteranceId: attemptId,
            destination: recordingDestination, task: nil)
        lastStatusLine = "transcribing…"
        // Sanctioned change (open issue #4): the transcribing panel shows elapsed
        // seconds, and past 20s offers Cancel and Retry rather than looking hung.
        hud.showTranscribing(isRetry ? "Retrying transcription…" : "Transcribing your reply…",
                             onCancel: { [weak self] in self?.cancelTranscription() },
                             onRetry: { [weak self] in self?.retryTranscriptionFromPanel() })
        rebuildMenu()

        let attempt = Task { @MainActor in
            await Track.$captureID.withValue(capture.id) {
            await Track.$attemptID.withValue(attemptId) {
            // The attempt clears its own tracking on the way out — unless a
            // retry already replaced it with a newer attempt's record.
            defer {
                Track.record("capture_processing_finished", ["outcome": mine == replyGeneration ? "current" : "superseded"])
                if self.inFlightTranscription?.utteranceId == attemptId {
                    self.inFlightTranscription = nil
                }
            }
            do {
                // Address exactly what the panel showed while you spoke — captured
                // at mic-open, consumed here. Re-deriving at send time is how the
                // HTML button's reply reached the wrong session, so a recording
                // with no captured address REFUSES rather than falling back to a
                // derivation: the audio is kept, and nothing is guessed.
                if case .dictation = recordingDestination {
                    // Dictation: transcribe, copy, done. No terminal is touched.
                    recordingDestination = nil
                    hud.showTranscribing(isRetry ? "Retrying transcription…" : "Transcribing…",
                                         onCancel: { [weak self] in self?.cancelTranscription() },
                                         onRetry: { [weak self] in self?.retryTranscriptionFromPanel() })
                    guard let store = self.store else { return }
                    let streamed = await liveStream?.finish()
                    let utterance = try await store.captureAndTranscribe(
                        pcm16: pcm, sampleRate: 16_000, chain: RecoveryChain(), eventId: nil,
                        streamed: streamed, streamHadRecognizedText: liveStream?.hasRecognizedText ?? false,
                        streamNoSpeechProvider: liveStream?.noSpeechProvider,
                        preWritten: capturedFile, utteranceId: attemptId)
                    // Cancelled (or replaced) while transcribing: the words must not
                    // be pasted anywhere. The audio row is durable and stays.
                    guard mine == replyGeneration else {
                        Permissions.log("dictation: superseded or cancelled mid-transcription; dropped")
                        Track.record("dictation", ["destination": "none", "outcome": "superseded"])
                        return
                    }
                    guard let text = utterance.transcriptText, !text.isEmpty else {
                        if utterance.transcriptionOutcome == TranscriptionDisposition.noSpeechDetected.rawValue {
                            Track.record("dictation", ["outcome": "no_speech_detected", "destination": "none"])
                            finishWithoutRecognizedSpeech()
                            return
                        }
                        Failures.report(.transcriptionProvider, reason: "dictation: \(utterance.transcriptionOutcome ?? "unresolved")",
                                        card: "Couldn't transcribe that. Audio kept.")
                        hud.showResult("Couldn't transcribe that. Audio kept.")
                        return
                    }
                    // Wispr's rule: a focused text field wins; clipboard otherwise.
                    // Dictation success shows its RECEIPT (ui-pass-7, ruling 5
                    // — re-ruled from the blanket Sent-face deletion): the card
                    // tells you where the words went, which nothing else does.
                    // Reply-send success stays silent as ruled. The receipt
                    // dwells, then the grid returns on ruling 14's clock.
                    if let app = FocusedInput.focusedEditableApp() {
                        FocusedInput.paste(text)
                        Permissions.log("dictation: typed \(text.count) chars into \(app)")
                        Track.record("dictation", ["destination": "field", "chars": .int(text.count),
                                                   "words": .int(Track.wordCount(text))])
                        lastStatusLine = "typed into \(app)"
                        hud.showDictationReceipt("Typed into \(app).")
                    } else {
                        if !FocusedInput.trusted { FocusedInput.requestTrustOnce() }
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(text, forType: .string)
                        Permissions.log("dictation: copied \(text.count) chars to clipboard")
                        Track.record("dictation", ["destination": "clipboard", "chars": .int(text.count),
                                                   "words": .int(Track.wordCount(text))])
                        lastStatusLine = "copied to clipboard"
                        hud.showDictationReceipt(
                            "Copied to clipboard: \u{201C}\(text.prefix(80))\u{201D}")
                    }
                    scheduleReturnToGrid()
                    rebuildMenu()
                    return
                }
                // The words wait for the agent they were spoken to.
                //
                // A capture that began on a greeting card carries the LAUNCH,
                // not a session id, because there was no session when you
                // started talking. By the time a reply has been spoken and
                // transcribed the agent has almost always registered — five to
                // nine seconds, against a reply that takes at least as long —
                // so this usually returns instantly. When it does not, waiting
                // is still the right answer: the alternative that shipped was
                // typing your words into the previous agent without saying so.
                let spokenTo: String
                switch recordingDestination {
                case .session(let id):
                    spokenTo = id
                case .launch(let launch):
                    lastStatusLine = "waiting for \(launch.label) to come up…"
                    rebuildMenu()
                    let arrived = await launch.session(timeout: 30)
                    let waited = Int(Date().timeIntervalSince(launch.startedAt))
                    Permissions.log("launch: reply waited \(waited)s for \(launch.label) — "
                        + (arrived.map { "went to \($0.prefix(8))" } ?? "never came up"))
                    Track.record("reply_waited_for_launch", [
                        "seconds": .int(waited), "arrived": .bool(arrived != nil),
                    ])
                    guard let arrived else {
                        // A newer launch can win while an answer to the old
                        // greeting is still closing. The old promise correctly
                        // answers nil, but that is supersession, not evidence
                        // that the newly opened chat failed. Keep the recording
                        // and the log; never paint the loser's error over the
                        // winner's live card (the 9:22 false failure).
                        guard self.pendingLaunch === launch else {
                            recordingDestination = nil
                            lastStatusLine = "older launch reply superseded"
                            Permissions.log("send: obsolete launch failure suppressed for "
                                            + launch.label)
                            rebuildMenu()
                            return
                        }
                        // The agent is genuinely absent — the one failure this
                        // path exists for. The words go where you can still get
                        // at them rather than into somebody else's tab.
                        recordingDestination = nil
                        Permissions.log("send: \(launch.label) never registered; nothing sent")
                        Track.replyOutcome("launch_never_registered", stage: "capture")
                        let card = "\(launch.label) never came up, nothing was sent. "
                            + "Your words are kept; check Terminal for a prompt."
                        Failures.report(.launchNeverRegistered,
                                        reason: "launch never registered within 30s",
                                        card: card)
                        hud.showResult(card)
                        rebuildMenu()
                        return
                    }
                    spokenTo = arrived
                case .dictation, .none:
                    // `.dictation` was handled above and cannot reach here;
                    // `.none` is a capture that lost its address, which refuses
                    // rather than falling back to a derivation.
                    Permissions.log("send: recording has no captured address; refusing")
                    Track.replyOutcome("no_address", stage: "capture")
                    hud.showResult("This recording lost its address. Audio kept; nothing sent.")
                    rebuildMenu()
                    return
                }
                recordingDestination = nil
                // The delivery window opens HERE — at the capture's close, not
                // at the dispatch — because this is the moment the words become
                // ours to deliver, and every second from here to the outcome is
                // a second the grid used to call that session idle.
                // Which turn this answers, read at the capture's close rather
                // than at dispatch: the whole point is to be right about the
                // row DURING the wait, and a turn that lands while the user is
                // still talking must not be swallowed by their reply to the
                // previous one.
                let answering = (try? coordinator.waiting())?
                    .first { $0.sessionId == spokenTo }?.latestId
                delivering.began(sessionId: spokenTo, answering: answering)
                // Words typed while the microphone was open ride this
                // dictation too: staged as a chip BEFORE Core snapshots the
                // tray onto the utterance below.
                hud.flushTypedLineIntoTray()
                // One clear-site, not eight. Every exit below closes the window
                // — the supersede return, the six terminal outcomes, the catch —
                // except `.readyToSend`, which hands the delivery to the undo
                // countdown and `send()` to finish. Enumerating exits is how a
                // lamp gets stuck on; a defer keyed to the single hand-off
                // cannot miss one.
                var handedToCountdown = false
                // The SECOND hand-off, same discipline as the first and for the
                // same reason: the window does not end here, it changes hands.
                // A dispatch that landed gives the lamp to the agent's own first
                // word — `lampAndReason` takes it the moment the transcript or
                // the process says anything — so clearing here would put the row
                // back to quiet for the seconds in between, which is exactly the
                // gap that evicted it from the grid (29 Aug).
                var landedOnTheSession = false
                defer {
                    if !handedToCountdown, !landedOnTheSession {
                        delivering.finished(sessionId: spokenTo)
                    }
                }
                let streamed = await liveStream?.finish()
                let outcome = try await coordinator.submitReply(
                    pcm16: pcm, to: spokenTo, streamed: streamed,
                    streamHadRecognizedText: liveStream?.hasRecognizedText ?? false,
                    streamNoSpeechProvider: liveStream?.noSpeechProvider,
                    preWritten: capturedFile, utteranceId: attemptId)

                // You started saying it again while this was still transcribing.
                // Drop it rather than offering it: the words you replaced must never
                // reach the session, and they must not queue up behind the new ones.
                if mine != replyGeneration {
                    if case .readyToSend(let staleId, _, _, _) = outcome {
                        try? coordinator.cancelSend(utteranceId: staleId)
                    }
                    lastStatusLine = "replaced by a newer reply"
                    Track.replyOutcome("superseded", stage: "capture", agent: spokenTo)
                    rebuildMenu()
                    return
                }

                switch outcome {
                // Success says nothing on the panel (ruled — the Sent face is
                // dead): status line + log, straight back to the grid.
                case .dispatched(let text, let ms, let dispatchedSessionId, let dispatchedPid):
                    landedOnTheSession = true
                    Track.replyOutcome("dispatched", stage: "capture", agent: spokenTo, text: text,
                                       extra: ["latency_ms": .int(ms)])
                    lastStatusLine = "\(StateLegend.Glyph.sent) sent (\(ms)ms): \(text.prefix(48))"
                    if let dispatchedPid {
                        hud.attachLivePid(dispatchedPid, sessionId: dispatchedSessionId)
                    }
                    hud.endCapture(because: "sent")
                    showIdleGrid()
                case .queued(let text, let dispatchedSessionId, let dispatchedPid):
                    // Queued counts: the words are the session's now, they are
                    // simply behind a turn that has not finished. The row is
                    // honestly working until the agent's own output says so.
                    landedOnTheSession = true
                    Track.replyOutcome("queued", stage: "capture", agent: spokenTo, text: text)
                    lastStatusLine = "\(StateLegend.Glyph.sent) queued: \(text.prefix(48))"
                    if let dispatchedPid {
                        hud.attachLivePid(dispatchedPid, sessionId: dispatchedSessionId)
                    }
                    hud.endCapture(because: "queued")
                    showIdleGrid()
                case .noTarget:
                    Track.replyOutcome("no_target", stage: "capture", agent: spokenTo)
                    lastStatusLine = "nothing to reply to yet"
                    hud.showResult("Nothing to reply to yet. "
                                   + "Tap ⌃ Ctrl + ⌥ Option to hear one first.")
                case .readyToSend(let utteranceId, let text, let coreLabel, let sessionId):
                    // Core resolves the identity now — through the same
                    // `tabDisplayName` the grid uses — so this no longer
                    // second-guesses it with a DB callsign that is only minted
                    // at a session's first successful summary and is absent
                    // for exactly the freshly-launched sessions most likely to
                    // be replied to. The old fallback chain ended at the raw
                    // cwd basename, which is how "arc-work" reached a card.
                    let label = coreLabel
                    Track.replyOutcome("ready_to_send", stage: "capture", agent: sessionId, text: text)
                    // Sending is the default. The window exists to stop it, not to
                    // permit it: approving every correct transcript is a toll.
                    lastStatusLine = "sending to \(label)…"
                    // The countdown and the send own the window from here.
                    handedToCountdown = true
                    hud.showPendingSend(
                        utteranceId: utteranceId, text: text, label: label, seconds: 4,
                        send: { [weak self] in
                            self?.send(utteranceId: utteranceId, label: label,
                                       sessionId: sessionId)
                        },
                        cancel: { [weak self] restartListening in
                            guard let self else { return }
                            // The recording is kept, just taken out of the sendable
                            // set — you rejected these words, not the audio.
                            try? self.coordinator?.cancelSend(utteranceId: utteranceId)
                            // Nothing is on its way any more: the lamp goes back
                            // to whatever the transcript honestly says.
                            self.delivering.finished(sessionId: sessionId)
                            guard restartListening else { return }
                            // Straight back to listening: you stopped it because the
                            // words were wrong, so the next thing you want is to say
                            // them again, not to hunt for a button.
                            self.hud.showListening(level: { [weak self] in self?.recorder.level ?? 0 })
                            if self.micGranted, !self.recorder.isRecording {
                                try? self.recorder.start()
                                self.isBusy = true
                                self.updateTitle()
                            }
                        })
                case .sessionNotReady(let readiness):
                    // Sanctioned change (b): plain words for the actual condition.
                    let why = StateLegend.plainWords(for: readiness)
                    Track.replyOutcome("session_not_ready", stage: "capture", agent: spokenTo,
                                       extra: ["readiness": Track.token(from: "\(readiness)")])
                    lastStatusLine = "can't send, \(why); audio kept"
                    hud.showResult("Can't send yet, \(why). Recording kept. Try again shortly.")
                case .transcriptionFailed(let utteranceId):
                    // The disposition is a fixed enum value (no_speech_detected,
                    // provider_error, authentication_failed, ...), never the
                    // transcript, so it is safe to log and is the one thing that
                    // says WHY the transcription failed instead of a bare count.
                    let disposition = (try? self.store?.utterance(id: utteranceId))?
                        .transcriptionOutcome
                    if disposition == TranscriptionDisposition.noSpeechDetected.rawValue {
                        Track.replyOutcome("no_speech_detected", stage: "capture", agent: spokenTo)
                        finishWithoutRecognizedSpeech()
                        break
                    }
                    Track.replyOutcome("transcription_failed", stage: "capture", agent: spokenTo)
                    lastStatusLine = "couldn't transcribe, audio kept"
                    Failures.report(.transcriptionProvider,
                                    reason: "transcription failed (\(disposition ?? "unknown")); audio kept",
                                    card: "Couldn't transcribe that. The audio is saved. Retry from the menu.",
                                    session: spokenTo)
                    hud.showResult("Couldn't transcribe that. The audio is saved. Retry from the menu.")
                case .dispatchFailed(.verificationTimedOut, _):
                    Track.replyOutcome("verification_timed_out", stage: "capture", agent: spokenTo)
                    lastStatusLine = "\(StateLegend.Glyph.needsYou) unconfirmed. Check the tab before resending"
                    let card = "Sent, but never confirmed. It may or may not have landed. "
                        + "check the tab before resending."
                    Failures.report(.deliveryFailed, reason: "verification timed out", card: card,
                                    session: spokenTo)
                    hud.showResult(card)
                case .dispatchFailed(.tabNotFound, let utteranceId),
                     .dispatchFailed(.targetGone, let utteranceId):
                    // This path painted nothing at all before — a silently lost
                    // reply. Same rescue as the confirm path: clipboard + card.
                    let copied = copyTranscriptToClipboard(utteranceId: utteranceId)
                    Track.replyOutcome("tab_gone", stage: "capture", agent: spokenTo,
                                       extra: ["clipboard_rescue": .bool(copied)])
                    lastStatusLine = copied ? "tab gone, words on the clipboard"
                                            : "tab gone, words kept in the log"
                    let card = StateLegend.tabGoneRescueMessage(label: nil, copied: copied)
                    Failures.report(.deliveryFailed, reason: "tab not found or target gone", card: card,
                                    session: spokenTo)
                    hud.showResult(card)
                case .dispatchFailed(let failure, _):
                    Track.replyOutcome("dispatch_failed", stage: "capture", agent: spokenTo,
                                       extra: ["failure": .token(failure.trackName),
                                               "detail": .prose("\(failure)")])
                    lastStatusLine = "send failed: \(failure), audio kept"
                    // This branch paints no card at all, which is exactly the
                    // kind of failure a maintainer never hears about. Recorded
                    // even though the panel says nothing.
                    Failures.report(.deliveryFailed, reason: "dispatch failed: \(failure)",
                                    session: spokenTo)
                case .duplicateSuppressed(let utteranceId):
                    Track.replyOutcome("duplicate_suppressed", stage: "capture", agent: spokenTo)
                    lastStatusLine = "duplicate send suppressed"
                    Permissions.log("send: duplicate callback suppressed for "
                                    + utteranceId.prefix(8))
                }
            } catch {
                Track.replyOutcome("threw", stage: "capture")
                // File the reason, the way the confirm-stage twin already does.
                // Without this the exception lived only in a local status
                // string, invisible remotely.
                Failures.report(.deliveryFailed, reason: "capture stage threw: \(error)")
                lastStatusLine = "reply failed: \(error)"
            }
            rebuildMenu()
            }
            }
        }
        inFlightTranscription?.task = attempt
    }

    /// A reply that cannot be delivered goes to the clipboard — the one place the
    /// user can immediately use it. Deliberately NOT FocusedInput.paste (which
    /// restores the previous clipboard after 0.7s); this is a handoff, not a paste.
    /// What a failure card says about the words the user just spoke — after
    /// putting them somewhere the user can actually use them.
    ///
    /// "Your words are kept" was true and useless: kept in a log the reader
    /// has no path to from a card. The clipboard is the one place "kept"
    /// means "one paste away", and it costs a pasteboard write on a path
    /// that has already failed.
    func wordsKept(utteranceId: String) -> String {
        copyTranscriptToClipboard(utteranceId: utteranceId)
            ? "Copied your words to the clipboard."
            : "Your words are kept in the log."
    }

    func copyTranscriptToClipboard(utteranceId: String) -> Bool {
        guard let text = (try? store?.utterances(limit: 500))?
                .first(where: { $0.id == utteranceId })?.transcriptText,
              !text.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        Permissions.log("dispatch rescue: copied \(text.count) chars to clipboard")
        return true
    }

    /// Say what to do, not just that something broke.
    ///
    /// "Try again" is false comfort when the input is Bluetooth: those devices
    /// re-rate themselves the moment the mic opens, so the next press fails
    /// identically, and what the user learns is that the app is unreliable rather
    /// than that the earbuds are. Name the device, name the fix.
    func micFailureMessage(_ error: Error) -> String {
        // Only advise the built-in mic if capture has not already tried it. Once
        // the open loop has retreated there and STILL failed, telling the user to
        // switch to the device that just failed is worse than no advice.
        if recorder.fellBackToBuiltIn {
            return "Couldn't open the built-in microphone either, try again. (\(error))"
        }
        if let device = AudioInputDevice.resolve(), device.isBluetooth {
            return "Couldn't open \(device.name). Bluetooth mics change their own "
                + "sample rate when they open, switch to the built-in mic under "
                + "Microphone in the menu bar."
        }
        return "Couldn't open the microphone, try again. (\(error))"
    }

    @objc func chooseInput(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preference = AudioInputPreference(rawValue: raw) else { return }
        AudioInputPreference.current = preference
        let resolved = AudioInputDevice.resolve(preference)
        lastStatusLine = "mic: \(resolved?.name ?? preference.title)"
        Track.record("setting_changed", ["key": "microphone", "value": Track.token(from: preference.rawValue)])
        Permissions.log("mic: preference \(preference.rawValue) "
            + "→ \(resolved?.name ?? "engine default")")
        // Rebuild now rather than on the next press, for the same reason launch
        // does: a preference change means a new device, and a gesture is the
        // one place that cannot absorb the unit rebuild. Still the single code
        // path — warmUp prepares the unit and remains the only thing that
        // decides which device is live (and it retires any built-in retreat).
        recorder.warmUp()
        rebuildMenu()
    }

    @objc func editKey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let key = Secrets.Key(rawValue: raw) else { return }
        KeySheet.prompt(for: key) { status, _ in
            // The menu is gone by the time a verdict lands, so it goes to the
            // HUD, which is where this app already says things that outlive the
            // click that caused them.
            Permissions.log("keys: \(key.rawValue) -- \(status)")
            Track.record("api_key_set", ["key": Track.token(from: key.rawValue),
                                         "status": Track.phrase(status), "detail": .prose(status)])
        }
    }

    /// Ask every provider whether the key it has still works.
    ///
    /// Keys rot without any local symptom: revoked in a console months later,
    /// or expired on a plan change. Until this existed the first sign was the
    /// away-channel going quiet, or the system voice arriving where the good one
    /// should have been -- both of which read as the app being broken rather
    /// than a credential having lapsed.
    @objc func checkAllKeys() {
        let stored = Secrets.Key.allCases.filter { Secrets.read($0) != nil }
        guard !stored.isEmpty else {
            hud.note("No API keys are stored yet.")
            return
        }
        hud.note("Checking \(stored.count) key\(stored.count == 1 ? "" : "s")...")
        Task.detached {
            var lines: [String] = []
            for key in stored {
                let outcome = await KeyCheck.verifyStored(key)
                let summary = outcome?.summary ?? "not set"
                Permissions.log("keys: \(key.rawValue) -- \(summary)")
                // Only the bad news is worth a line: a list of four "working"
                // is a notification nobody reads twice.
                if outcome?.isBad == true { lines.append("\(key.provider): \(summary)") }
            }
            Track.record("keys_checked", ["stored": .int(stored.count), "bad": .int(lines.count)])
            await MainActor.run {
                self.hud.note(lines.isEmpty
                    ? "All \(stored.count) keys are working."
                    : lines.joined(separator: "  ·  "))
            }
        }
    }

    @objc func chooseVoice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        // Two catalogues, two settings. Writing a macOS identifier into
        // `selectedVoiceId` would store it where only ElevenLabs reads, so the pick
        // would appear to take and change nothing audible — the same class of silent
        // no-op as the preview that played one voice for every row.
        if SystemVoiceCatalog.isSystemVoice(id) {
            SystemVoiceCatalog.choose(id)
            // No rebuild needed: SystemSpeechProvider resolves the preference per
            // utterance, so the next announcement uses it.
        } else {
            VoiceCatalog.selectedVoiceId = id
        }
        lastStatusLine = "voice: \(sender.title)"
        Track.record("voice_changed", ["provider": SystemVoiceCatalog.isSystemVoice(id) ? "system" : "elevenlabs",
                                       "via": "menu"])
        rebuildMenu()

        // Hear it now. Choosing from a list of names is guesswork otherwise.
        Task { @MainActor in
            hud.showWorking("Voice set to \(sender.title).")
            self.coordinator?.speech.stop()
            guard let chain = self.coordinator?.speech else { return }
            _ = await chain.speak(SpokenTextSanitizer().sanitize(self.previewText()))
            showIdleGrid()
        }
    }

    /// A turn came back. Decide whether to raise the panel for it.
    ///
    /// Silently, always: showing up IS the signal, and a voice starting on its own
    /// while you are mid-sentence in another session is what gets an app deleted.
    ///
    /// The gate is consulted here for the first time. Until now it only ever vetoed
    /// a keypress, which is backwards — you cannot interrupt someone who just asked
    /// for something. Interrupting is exactly what this does, so this is where a
    /// veto belongs.
    func surfaceArrival(rows: [SessionRow], waiting: Int,
                                newlyWaiting: Bool) {
        let decision = gate.evaluate()
        guard decision.allowed else {
            // Held, not dropped. The count is still right the moment the panel is
            // next shown, and nothing was lost by staying quiet.
            Permissions.log("ambient: held (\(decision.reason))")
            Track.record("panel_held", ["reason": Track.token(from: decision.reason), "waiting": .int(waiting)])
            gateLog.record(decision, context: "arrival")
            // A hail held because the device is busy looks exactly like an agent
            // that never came back, so this one refusal explains itself. Every
            // other veto stays in the log: a locked screen needs no note, and
            // nobody is reading the panel anyway. `flashNotice` paints only in
            // `.idle`, so a dismissed panel is not raised by this — which is the
            // ruling, and is structural rather than remembered.
            return
        }
        // The hail path. Without the overlay the frontmost-tab check below is
        // run against the session you just answered rather than the one that
        // actually arrived — the same defect as ⌃⌥, wearing a different symptom.
        let target = try? coordinator?.nextToAnnounce(excluding: delivering)
        // The frontmost-tab skip needs three subprocesses (osascript, the
        // claude CLI, ps), and it used to run them ON MAIN, synchronously —
        // issue 14's smaller resident: with Terminal frontmost AND busy, one
        // Apple event here could hold the app for minutes, on every arrival.
        // Terminal-not-frontmost is the common case and stays fully
        // synchronous: no probe, no reordering, identical behavior.
        let terminalIsFront = NSWorkspace.shared.frontmostApplication?
            .bundleIdentifier == "com.apple.Terminal"
        guard terminalIsFront, let target else {
            finishArrival(rows: rows, waiting: waiting, newlyWaiting: newlyWaiting)
            return
        }
        // Terminal IS frontmost: probe off-main, newest arrival wins. A newer
        // call bumps the generation, so a stale probe returns to find its
        // moment gone and stays silent — the newer one carries the chime.
        arrivalProbeGeneration += 1
        let generation = arrivalProbeGeneration
        pendingArrival = (rows, waiting, newlyWaiting)
        let sessionId = target.sessionId
        Task.detached(priority: .userInitiated) { [weak self] in
            let front = await Self.frontmostTerminalTabTty()
            let pid = front == nil ? nil : ((ClaudeAgentsCLI().sessions() ?? [])
                + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                .first(where: { $0.sessionId == sessionId })?.pid
            let onScreen = pid.flatMap { ProcessProbe.tty(of: $0) }
            let skip = front != nil && onScreen == front
            await MainActor.run { [weak self] in
                guard let self, generation == self.arrivalProbeGeneration,
                      let pending = self.pendingArrival else { return }
                self.pendingArrival = nil
                if skip {
                    // You are looking straight at the tab that just finished.
                    // Announcing it is telling you something you can already
                    // see — no panel, no hail: showing up is enough, and here
                    // you are already there.
                    Permissions.log("ambient: skipped, that session is the frontmost tab")
                    return
                }
                self.finishArrival(rows: pending.rows, waiting: pending.waiting,
                                   newlyWaiting: pending.newlyWaiting)
            }
        }
    }

    /// The away-channel tail of an arrival, after the gates have spoken.
    func finishArrival(rows: [SessionRow], waiting: Int,
                               newlyWaiting: Bool) {
        // RULING 1: an arrival changes what the panel SAYS, never whether it is
        // on screen or how wide it is. A panel you put away stays away.
        //
        // The count in the menu bar is what carries the news to a dismissed
        // panel — refreshed every tick and unable to go stale (WS-B,
        // `menuBarCount`) — plus the chime below, which is the away-channel and
        // does not need a window. Nothing is lost by not summoning one.
        //
        // This is the last unimplemented half of
        // docs/rulings/ruling-an-arrival-does-not-move-the-panel.md: `showIdle` raises
        // the panel, and `allowsAmbientSurface` is true for `.hidden`, so every
        // arriving turn re-opened a panel the user had dismissed.
        guard hud.isOnScreen else {
            Permissions.log("ambient: \(waiting) waiting, panel stays dismissed")
            if newlyWaiting { Earcons.play(.returned, gate: earconGate()) }
            return
        }
        Permissions.log("ambient: surfaced for \(waiting) waiting")
        Track.record("panel_shown", ["via": "ambient", "waiting": .int(waiting)])
        hud.showIdle(rows: rows)
        // The arrival makes a SOUND, not a sentence.
        //
        // The spoken callsign is dead (ruled 10 Aug). It was the most expensive
        // thing in the app — it needed the interrupt gate, then a courtesy check,
        // then a microphone and a recogniser to decide whether saying one word
        // was rude — and in the whole time it shipped it never once announced
        // successfully. A chime carries the same information ("something came
        // back") at none of that cost, and the panel already carries WHICH.
        // Sound only on a session JOINING the waiting set — see `lastWaitingIds`.
        // The panel repaint above is unconditional and stays that way: currency is
        // not attention, and a lamp on screen must be true even when nothing
        // announces itself.
        if newlyWaiting {
            Earcons.play(.returned, gate: earconGate())
        } else {
            Permissions.log("earcon: no returned — \(waiting) waiting, none of them new")
        }
    }


    /// The tty of Terminal's selected tab. One Apple event, bounded: against a
    /// busy Terminal an unbounded event blocks its thread for up to the
    /// two-minute default timeout, so the deadline is what keeps this callable
    /// at all. Callers check who is frontmost first — that part is free.
    nonisolated private static func frontmostTerminalTabTty() async -> String? {
        let script = "tell application \"Terminal\" to return tty of selected tab of front window"
        guard case .success(let out) = await AppleScript.run(script: script, timeout: 2)
        else { return nil }
        let tty = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return tty.isEmpty ? nil : tty
    }

    /// The most recent thing it actually said, so a voice is judged on real work.
    func previewText() -> String {
        let recent = (try? store?.events(limit: 200))?
            .compactMap { $0.summaryText }
            .first(where: { !$0.isEmpty })
        return recent ?? "No sessions have finished yet, so this is what I sound like "
            + "reading nothing in particular."
    }

    func openSettings(tab: SettingsTab = .voices) {
        // Paid voices first, then the free ones the machine already has. Without the
        // second half this pane read "15 of 0 on roster" whenever no ElevenLabs key
        // was configured — an empty list on a Mac with forty voices installed, and no
        // hint that free ones exist at all.
        // Installed voices, then the good ones that are a download away. A picker
        // that shows only what you have cannot tell you what you are missing, and
        // what you are missing is the best of them.
        let paid = VoiceCatalog.cached()
        // The cached snapshot, same as the menu tick. The 1.5 s tick keeps it
        // no staler than ~15 s, and a sync read here is the same TTS-daemon
        // semaphore that froze the tick (issue 14) — a pane open must not
        // gamble on the daemon's mood either.
        let rows = SystemVoiceCatalog.cachedRows()
        let free = rows.catalogue
        let getMore = rows.downloads

        // One line. This was four sentences of explanation — a wall of prose where a
        // control belonged. The "Free · Get" rows below ARE the instruction now, so
        // the note only has to say what the list is.
        // Two rosters, so the note says what the pair IS rather than counting a
        // total across both. Every agent draws one voice from each list;
        // ElevenLabs is what speaks whenever it is available.
        let note = paid.isEmpty
            ? "No ElevenLabs key, so agents speak in their system voice."
            : "Every agent gets a voice from each list. ElevenLabs speaks; "
              + "the system voice is its fallback."

        hud.showSettings(voices: paid + free + getMore,
                         roster: AppDelegate.checkedVoices(), note: note, tab: tab)
    }

    /// The settings state's second pane (ruled 13 Aug): every capture over a
    /// second, newest first, with the transcript it has or the absence it
    /// doesn't, and a per-row manual retry. The log IS the utterances table;
    /// this only projects it.
    func showRecentAudio() {
        hud.showRecentAudio(events: recentAudioEvents(),
                            note: "Captures over a second, newest first.")
    }

    /// A second is the noise floor: shorter rows are key-slips and arm
    /// discards, and a log that lists them buries the recordings a human
    /// might actually want back.
    static let recentAudioFloorMs: Int64 = 1_000
    static let recentAudioRowCap = 12

    func recentAudioEvents(retrying: String? = nil) -> [AudioEventRow] {
        guard let store else { return [] }
        let stamp = DateFormatter()
        stamp.dateFormat = "MMM d HH:mm"
        return ((try? store.utterances(limit: 200)) ?? [])
            .filter { ($0.audioDurationMs ?? 0) >= Self.recentAudioFloorMs }
            .prefix(Self.recentAudioRowCap)
            .map { u in
                let seconds = Int((u.audioDurationMs ?? 0) / 1000)
                let text = u.transcriptText?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return AudioEventRow(
                    id: u.id,
                    timeLabel: stamp.string(
                        from: Date(timeIntervalSince1970: Double(u.createdAtMs) / 1000)),
                    durationLabel: seconds >= 60
                        ? "\(seconds / 60)m\(String(format: "%02d", seconds % 60))s"
                        : "\(seconds)s",
                    transcript: (text?.isEmpty ?? true) ? nil : text,
                    playing: u.id == utterancePlayer.playingId,
                    retrying: u.id == retrying)
            }
    }

    @objc func showPanel() {
        showIdleGrid()
    }

    /// Start a fresh agent under whichever harness Settings has as default
    /// (Claude Code unless changed — see `AgentDefaults.defaultHarness`). Its
    /// turns enter the loop — and the grid — as soon as the session first
    /// stops.
    func newSession(targetID: String? = nil) {
        let selected = targetID ?? AgentDefaults.defaultTarget
        let selectedBackend = SavedAccountStore.shared.backend(selected)

        // A PROVIDER FIRST. Settings offers OpenCode and crobot as tiles, and
        // until 15 Sep picking one and pressing New Agent looked the tile up as
        // a terminal harness, found none, and `KnownHarnesses.adapter(for:)`
        // fell back to Claude Code without a word. The tile promised one agent
        // and the button started another. An agent the registry can drive is
        // started through it, in the workspace, with no terminal at all (#374).
        if let registry = providerRegistry, let provider = registry.provider(selected) {
            startProviderAgent(provider)
            return
        }

        // Then a terminal harness, and ONLY one that exists. `adapter(for:)`
        // fails open to Claude Code for callers that predate a third harness;
        // this one has just checked the registry and the harness table both,
        // so an id neither knows is a card, never a different agent.
        guard KnownHarnesses.all.contains(where: { $0.id == selectedBackend }) else {
            let card = "No launcher for \(selected): it is not an installed agent or a terminal harness."
            Failures.report(.launchFailed, reason: card, card: card)
            hud.showResult(card)
            return
        }
        let adapter = KnownHarnesses.adapter(for: selectedBackend)
        newSession(directory: AgentDefaults.directory(for: selected),
                   command: AgentDefaults.load(for: selected),
                   adapter: adapter, account: SavedAccountStore.shared.account(selected))
    }

    /// A provider agent, started the way a terminal one is: the greeting card
    /// FIRST, spoken in the voice the agent is about to be given, then the
    /// start, then the session bound underneath it. Same pieces as the local
    /// path above (`showGreeting`, `GreetingCache`, `LaunchGreeting.record`,
    /// `activeConversation`, `bindGreeting`), because the promise is the
    /// same: the next thing you say goes to the agent you just started.
    ///
    /// Robert pressed New Agent → OpenCode on 15 Sep and got a card that said
    /// "opencode is up. Say something to it." with nowhere for the words to
    /// go: the row existed, the reply target did not move, and the card wore
    /// another session's title. A remote agent becomes a reply target the way
    /// a local one does, by a greeting turn in the store under its id, and
    /// the dispatcher already routes an id the poller has seen to its
    /// provider (`RemoteDispatchTransport`).
    ///
    /// No `PendingLaunch`: a protocol start is sub-second (0.8 s measured),
    /// so words spoken before the id exists are a window too small to build
    /// a promise for. A failure is a card with the provider's reason, because
    /// a silent no-op after pressing New Agent is the defect this replaces.
    ///
    /// `brief` is empty for New Agent and carries the handoff fragment when a
    /// row's "Continue work with" picked this provider (12 Oct): the provider
    /// sends it as the session's first message, which is what the staged
    /// fragment is for a terminal launch.
    private func startProviderAgent(_ provider: any AgentProvider, brief: Brief = Brief(prompt: "")) {
        // **The door, if the provider has one.** One verb, one place: an agent
        // that begins in its own UI (crobot, in a web page) is opened there,
        // and `start` is not called. Its first question — which repository? —
        // is answered where every later question would be, on the agent's own
        // surface, so New Agent never renders a provider's questions itself
        // (ruled 15 Sep). A local harness returns nil here and is begun below.
        if let compose = provider.composeURL(for: brief) {
            Permissions.log("new agent: \(provider.id) opens its own compose page")
            Track.record("new_agent_compose", ["provider": .token(provider.id)])
            NSWorkspace.shared.open(compose)
            return
        }
        let dir = AgentDefaults.directory(for: provider.id)
        let label = (dir as NSString).lastPathComponent
        let line = LaunchGreeting.nextLine()
        let voice = (try? store?.nextVoiceInRotation(roster: VoiceRoster.load())) ?? nil
        let conversationAtLaunch = activeConversation?.sessionId
        if hud.showGreeting(line: line, label: label) {
            Task.detached(priority: .userInitiated) {
                await GreetingCache.speak(line, voiceId: voice)
            }
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let id = try await provider.start(brief)
                Permissions.log("new agent: \(provider.id) started \(id)")
                // A provider's continuation never passes through local
                // dispatch: the handoff IS the brief, and the id exists now.
                // So it is filed and named here, as `onContinuationSent` does
                // for a terminal launch at its first message.
                self.noteProviderContinuation(id, brief: brief)
                self.agents?.kick()
                // The destination follows the launch, unless you moved on
                // since pressing the button (ruled 19 Aug, same rule as above).
                if LaunchAdoption.claimsTheReply(
                    isNewestLaunch: true,
                    conversationAtLaunch: conversationAtLaunch,
                    conversationNow: self.activeConversation?.sessionId) {
                    self.activeConversation = (id, label, dir)
                    Permissions.log("launch: replies now go to \(id.prefix(8))")
                } else {
                    Permissions.log("launch: \(id.prefix(8)) started, but you moved on — "
                        + "replies stay where you put them")
                }
                // The durable half: a row, a reply target, a turn the agent's
                // own first turn supersedes.
                if let store = self.store {
                    do {
                        if try LaunchGreeting.record(sessionId: id, directory: dir, line: line,
                                                     voice: voice, store: store) != nil {
                            Permissions.log("greeting: recorded for \(id.prefix(8)) in \(dir)")
                        }
                    } catch {
                        Permissions.log("greeting: not recorded for \(id.prefix(8)): \(error)")
                    }
                }
                if self.hud.bindGreeting(sessionId: id, pid: nil, label: label, cwd: dir) {
                    Permissions.log("greeting: bound \(id.prefix(8)) to the card")
                } else {
                    Permissions.log("greeting: NOT bound \(id.prefix(8)) — card moved on; replies still go to it")
                }
            } catch {
                let reason = "\(provider.id) could not start: \(error)"
                Failures.report(.launchFailed, reason: reason, card: reason)
                self.hud.markLaunchFailed()
                self.hud.showResult(reason)
            }
        }
    }

    /// The grid's handoff is deliberately an ordinary New Agent launch with
    /// one staged message fragment. Everything that can wait — the live probe,
    /// archive lookup, and rollout walk — stays off the main actor; the UI half
    /// receives only resolved strings and enters the launch once.
    ///
    /// `harness` is whichever agent the submenu picked (12 Oct), so the source
    /// may be a terminal session or a provider agent, and the destination may
    /// be either too — a terminal harness enters `newSession` with the
    /// fragment staged; a provider is started with the fragment as its brief,
    /// the way New Agent would start it. The source's own kind is allowed,
    /// which makes this a fork of the work into a fresh context.
    func continueWork(from sourceSessionId: String, name sourceName: String, to harness: String) {
        // Read on the main actor, where they live; only values cross.
        let provider = agents?.snapshot.agent(sourceSessionId)
        let destinationProvider = providerRegistry?.provider(harness)
        Task.detached(priority: .userInitiated) { [weak self] in
            let sourceHarness: String
            let directory: String?
            if let provider {
                sourceHarness = provider.provider
                directory = provider.directory
            } else {
                let live = (ClaudeAgentsCLI().sessions() ?? [])
                    + FileSessionOwnershipStore.shared.liveNonRegistrySessions()
                guard let source = live.first(where: { $0.sessionId == sourceSessionId }) else {
                    await MainActor.run {
                        self?.hud.showResult("That agent is no longer available to hand off.")
                    }
                    return
                }
                sourceHarness = source.harness
                directory = source.cwd
            }
            var isDirectory: ObjCBool = false
            guard let directory,
                  FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                await MainActor.run {
                    self?.hud.showResult("That agent's working directory is no longer available.")
                }
                return
            }
            guard destinationProvider != nil
                    || KnownHarnesses.all.contains(where: { $0.id == SavedAccountStore.shared.backend(harness) }) else {
                await MainActor.run {
                    self?.hud.showResult("No launcher for \(harness): it is not an installed agent or a terminal harness.")
                }
                return
            }

            let logLocation: String
            if sourceHarness == CodexAdapter().id {
                logLocation = CodexRollout.rolloutPath(forSessionId: sourceSessionId)
                    ?? CodexRollout.sessionsDirectory.path
            } else if sourceHarness == ClaudeCodeAdapter().id {
                logLocation = TranscriptArchive.transcriptPath(forSessionId: sourceSessionId)
                    ?? SessionAccountStore.shared.binding(sourceSessionId).map {
                        URL(fileURLWithPath: $0.configDirectory).appendingPathComponent("projects").path
                    } ?? TranscriptArchive.projectsDirectory.path
            } else if let provider {
                // A provider's transcript is not a file of ours; its own
                // id, named, is what the destination can look up.
                logLocation = "the \(AgentHandoff.sourceLabel(for: sourceHarness)) session "
                    + "\(provider.providerID) (its own transcript; not a file on disk)"
            } else {
                logLocation = TranscriptArchive.projectsDirectory.path
            }
            let reportsDirectory = HomeBase.existingPage(sessionId: sourceSessionId)
                .map { ($0 as NSString).deletingLastPathComponent }
            let command = AgentDefaults.load(for: harness)
            let adapter = KnownHarnesses.adapter(for: SavedAccountStore.shared.backend(harness))
            // The conversation itself, one of two ways (ruled 14 Nov). The
            // same harness on the same store forks the session, and the new
            // agent holds what the old one holds. Anything else gets the end
            // of the log in its first message and `hq-log` for the rest.
            let carry: AgentHandoff.Carry = destinationProvider != nil ? .pastedLog
                : AgentHandoff.carry(
                    sourceBackend: sourceHarness, destination: adapter,
                    sourceSessionId: sourceSessionId,
                    sourceConfigDirectory: SessionAccountStore.shared.binding(sourceSessionId)?.configDirectory,
                    destinationConfigDirectory: SavedAccountStore.shared.account(harness)?.configDirectory)
            var fragments: [String] = []
            var launchCommand = command
            var pastedCharacters = 0
            switch carry {
            case .nativeFork(let arguments):
                launchCommand = ([command] + arguments.map(SessionLauncher.shellQuoted))
                    .joined(separator: " ")
            case .pastedLog:
                let recentLog = FileManager.default.fileExists(atPath: logLocation)
                    ? AgentHandoff.recentLog(logPath: logLocation) : nil
                pastedCharacters = recentLog?.count ?? 0
                fragments = [AgentHandoff.fragment(
                    sourceName: sourceName,
                    sourceHarness: sourceHarness,
                    sourceSessionId: sourceSessionId,
                    directory: directory,
                    logLocation: logLocation,
                    recentLog: recentLog,
                    reportsDirectory: reportsDirectory)]
            }
            Permissions.log("handoff: \(sourceSessionId.prefix(8)) to \(harness), "
                + (fragments.isEmpty ? "native fork" : "pasted log, \(pastedCharacters) characters"))

            await MainActor.run { [weak self] in
                Track.record("agent_handoff_requested", [
                    "source_agent_id": Track.hash(sourceSessionId),
                    "source_harness": .token(sourceHarness),
                    "destination_harness": .token(SavedAccountStore.shared.backend(harness)),
                    "has_reports": .bool(reportsDirectory != nil),
                    "carry": .token(fragments.isEmpty ? "native_fork" : "pasted_log"),
                    "pasted_characters": .int(pastedCharacters),
                ])
                if let destinationProvider {
                    self?.startProviderAgent(destinationProvider, brief: Brief(prompt: fragments.first ?? ""))
                } else {
                    self?.newSession(directory: directory, command: launchCommand,
                                     adapter: adapter, initialFragments: fragments, account: SavedAccountStore.shared.account(harness),
                                     continuing: AgentHandoff.Continuation(
                                        sourceName: sourceName, sourceSessionId: sourceSessionId))
                }
            }
        }
    }

    /// Bring back a session whose process has ended.
    ///
    /// The row already checked that this session is gone and that its directory
    /// exists — but that check is as old as the last grid refresh, and the one
    /// thing that must not happen is resuming a session that came back to life
    /// in between. `claude --resume` on a live session adds a second process
    /// under the same id, and that crashed the app twice. So the guard is taken
    /// AGAIN here, on a fresh probe, at the moment of the act.
    ///
    /// Off-main because it drives Terminal through AppleScript.
    /// The graveyard, built once and handed over whole.
    ///
    /// Every interactive session in the window, live ones included: the job is
    /// "I don't know which tab that workstream is in", and a session you left
    /// running in a tab you have lost is exactly as hard to find as a dead one.
    /// The verb differs — a live row goes to its tab, a dead one comes back —
    /// and the row already knows which it is.
    ///
    /// Off-main because the scan can walk the archive, then applied on the main
    /// actor in one shot.
    func openPastAgents() {
        let warm = SessionDiscovery.hasScanned()
        let rows = warm ? sessionRowsNow() : []
        let initial = pastAgentItems(StatusHUD.pastAgents(rows))
        hud.pastList?.archiveRead = warm
        hud.showPastAgents(items: initial)
        guard case .pastAgents = hud.state, let list = hud.pastList else { return }
        let opening = list.openingGeneration
        let index = pastAgentSearch
        // The search answers at once, from the index on disk. Nothing is
        // prepared here: the index is kept up to date in the background, and
        // an opening only asks it questions (ruled 15 Nov 2026).
        let owners = PastAgentOwners()
        list.installSearch({ query, order, everyExcerpt in
            // A family folds into one row, so a page of rows can need a few
            // more passages than it has rows.
            let found = try index.search(query, order: order, limit: PastAgentsList.searchLimit,
                                         excerpts: everyExcerpt ? .max : PastAgentsList.resultPage * 2)
            return SessionKeywordIndex.merge(found, order: order, owner: owners.owner)
        }, opening: opening)
        list.indexProgress(pastAgentIndexProgress)
        if warm { Track.record("past_agents_opened", ["rows": .int(initial.count)]) }
        refreshPastAgentIndex()

        pastAgentPreparation?.cancel()
        pastAgentPreparation = Task.detached(priority: .userInitiated) { [weak self] in
            if !warm {
                _ = SessionDiscovery.discover()
                guard !Task.isCancelled else { return }
            }
            // What a search may answer with, beyond the list itself: the
            // agents the grid is showing, and agents older than thirty days.
            let archive = SessionDiscovery.discoverArchive().sessions
            let lineage = SessionLineage.current()
            guard !Task.isCancelled else { return }
            let all: [PastAgentsList.Item]? = await MainActor.run {
                guard let self, case .pastAgents = self.hud.state,
                      self.hud.pastList.openingGeneration == opening else { return nil }
                let rows = warm ? rows : self.sessionRowsNow()
                if !warm {
                    let items = self.pastAgentItems(StatusHUD.pastAgents(rows))
                    self.hud.pastList.finishArchive(items: items, opening: opening)
                    Track.record("past_agents_opened", ["rows": .int(items.count)])
                }
                return self.pastAgentItems(rows)
            }
            guard let all else { return }
            var owner: [String: String] = [:]
            for item in all {
                for member in SessionLineage.family(of: item.row.id, in: lineage) + [item.row.id]
                where owner[member] == nil { owner[member] = item.row.id }
            }
            // One conversation, one row: a session that continues an agent
            // already listed is that agent, not a second result.
            var older: [SessionDiscovery.Session] = []
            for session in archive where owner[session.sessionId] == nil && session.liveness != .live {
                let family = SessionLineage.family(of: session.sessionId, in: lineage) + [session.sessionId]
                if let taken = family.compactMap({ owner[$0] }).first {
                    owner[session.sessionId] = taken
                    continue
                }
                older.append(session)
                for member in family { owner[member] = session.sessionId }
            }
            owners.set(owner)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, case .pastAgents = self.hud.state else { return }
                self.hud.pastList.setSearchable(all + self.pastAgentItems(archived: older),
                                                opening: opening)
            }
        }
    }

    /// Keep the search index current, off the main thread, one pass at a time.
    ///
    /// Called at launch and then about once a minute. A pass walks every log
    /// on disk, reads the bytes each one has grown by, and appends them. The
    /// first pass on a machine reads everything; measured on 15 Nov 2026 that
    /// was 86,295 messages from 791 sessions in 13 seconds. After that a pass
    /// is a `stat` for each log that has not moved.
    func refreshPastAgentIndex() {
        guard pastAgentIndexing == nil else { return }
        pastAgentIndexKicked = Date()
        let index = pastAgentSearch
        let store = store
        let unchangedSince = pastAgentIndexedAt
        let began = Date()
        let progress: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            guard done % 10 == 0, done < total else { return }
            Task { @MainActor in
                guard let self, self.pastAgentIndexing != nil else { return }
                self.pastAgentIndexProgress = (done, total)
                if case .pastAgents = self.hud.state {
                    self.hud.pastList.indexProgress((done, total))
                }
            }
        }
        pastAgentIndexing = Task.detached(priority: .utility) { [weak self] in
            let pass = await Self.pastAgentIndexPass(index: index, store: store,
                                                     unchangedSince: unchangedSince, progress: progress)
            await MainActor.run {
                guard let self else { return }
                self.pastAgentIndexing = nil
                self.pastAgentIndexProgress = nil
                if let result = pass.refresh {
                    // A minute of overlap, so a session that moved while the
                    // pass ran has its summary read again on the next one.
                    self.pastAgentIndexedAt = began.addingTimeInterval(-60)
                    // Quiet passes are not news: one line when something was
                    // read, or the log would gain a line a minute for ever.
                    if result.filesRead > 0 || result.unreadableSources > 0 {
                        Permissions.log(pass.line)
                    }
                } else {
                    Permissions.log(pass.line)
                }
                if case .pastAgents = self.hud.state { self.hud.pastList.indexProgress(nil) }
            }
        }
    }

    /// One pass of the index, entirely off the main thread.
    nonisolated private static func pastAgentIndexPass(
        index: SessionKeywordIndex, store: QueueStore?, unchangedSince: Date?,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> (line: String, refresh: SessionKeywordIndex.Refresh?) {
        do {
            // The index this one replaced: 62 MB, four fifths of it free
            // pages left by deleting and reinserting every row per opening.
            for suffix in ["", "-journal"] {
                try? FileManager.default.removeItem(at: QueueStore.supportDirectory
                    .appendingPathComponent("session-search.sqlite" + suffix))
            }
            let before = try? index.counts()
            let first = (before?.messages ?? 0) == 0
            let archive = SessionDiscovery.discoverArchive().sessions
            let book = ProjectStore.shared.current
            let sources = try SessionKeywordIndex.sources(
                discovered: archive, store: store, reportsRoot: HomeBase.root,
                unchangedSince: first ? nil : unchangedSince,
                folder: { book.folder(of: $0, origin: SessionLineage.lastKnownOrigin)?.name })
            let refresh = try await index.refresh(sources: sources, progress: first ? progress : nil)
            let counted = try? index.counts()
            let sessions = counted?.sessions ?? 0, messages = counted?.messages ?? 0
            let line = "past agents index: \(sessions) sessions, \(messages) messages; read "
                + "\(refresh.filesRead) files, +\(refresh.messagesAdded) messages, "
                + "\(refresh.unreadableSources) unreadable, "
                + String(format: "%.1fs (logs %.1fs, pages %.1fs, writes %.1fs)", refresh.seconds,
                         refresh.readSeconds, refresh.reportSeconds, refresh.writeSeconds)
                + (first ? " (first build)" : "")
            if first || refresh.messagesAdded > 0 || refresh.seconds > 2 {
                Track.record("past_agents_index_refreshed", [
                    "sessions": .int(sessions), "messages": .int(messages),
                    "files_read": .int(refresh.filesRead),
                    "messages_added": .int(refresh.messagesAdded),
                    "milliseconds": .int(Int(refresh.seconds * 1000)),
                    "first_build": .bool(first)])
            }
            return (line, refresh)
        } catch is CancellationError {
            return ("past agents index: refresh cancelled", nil)
        } catch {
            return ("past agents index: refresh failed: \(error)", nil)
        }
    }

    /// Use the grid's own partition and names. The archive and index never
    /// invent a competing set of row identities or navigation actions.
    private func pastAgentItems(_ rows: [SessionRow]) -> [PastAgentsList.Item] {
        let scanned = SessionDiscovery.discoverIfScanned()?.sessions ?? []
        let byID = Dictionary(scanned.map { ($0.sessionId, $0) },
                              uniquingKeysWith: { first, _ in first })
        let now = Date()
        let book = ProjectStore.shared.current
        return rows.map { row in
            let session = byID[row.id]
            let folder = book.folder(of: row.id, origin: SessionLineage.lastKnownOrigin)?.name
            // The folder's name is searchable: typing "mirai" finds every
            // agent that was filed under Mirai.
            let haystack = [row.name, row.id, session?.cwd ?? "", folder ?? ""].joined(separator: " ")
            let moved = session?.lastActivityAt ?? row.lastActivity
            let when = moved.map { SessionActivity.lastMovedLabel($0, now: now) }
            let hover = [SessionRow.hoverText(for: row), SessionRow.shortId(row.id)]
                .compactMap { $0 }.joined(separator: "\n")
            return PastAgentsList.Item(row: row, revivable: row.revivable,
                                       haystack: haystack, aux: when, tooltip: hover,
                                       folder: folder)
        }
    }

    /// Rows for agents older than the grid's thirty days, which only a search
    /// can reach. Built the way the grid builds a row for a session that is
    /// not awake, so an old agent looks and revives like any other dead one.
    private func pastAgentItems(archived sessions: [SessionDiscovery.Session]) -> [PastAgentsList.Item] {
        let now = Date()
        let book = ProjectStore.shared.current
        return sessions.map { found in
            let row = SessionRow(
                id: found.sessionId,
                name: GridAssembler.tabDisplayName(discovered: found.title, sessionId: found.sessionId,
                                                   callsign: nil, cwd: found.cwd),
                aux: found.activity?.shortReason ?? SessionRow.shortId(found.sessionId),
                lamp: .unlit, revivable: found.revivable,
                detail: found.activity?.fullReason
                    ?? (found.harness == CodexAdapter().id ? "Codex session" : nil),
                harness: found.harness, lastActivity: found.lastActivityAt)
            let folder = book.folder(of: row.id, origin: SessionLineage.lastKnownOrigin)?.name
            let hover = [SessionRow.hoverText(for: row), SessionRow.shortId(row.id)]
                .compactMap { $0 }.joined(separator: "\n")
            return PastAgentsList.Item(
                row: row, revivable: row.revivable,
                haystack: [row.name, row.id, found.cwd ?? "", folder ?? ""].joined(separator: " "),
                aux: SessionActivity.lastMovedLabel(found.lastActivityAt, now: now),
                tooltip: hover, folder: folder)
        }
    }

    /// Focus a live session — tmux attach, or a Terminal.app tab for a
    /// hand-started one — from the list. Same door `StatusHUD.goToSession()`
    /// uses from the card; this one is reached from a session id rather than
    /// from the card's current target.
    /// GO TO AGENT, from a grid row.
    ///
    /// This used to be a SECOND implementation of the verb, and a lesser one:
    /// it found the tty and asked Terminal to raise a tab, full stop. The
    /// card's version has, since 23 Aug, done the thing that actually works
    /// for a session nobody started under tmux — end it and resume it in a
    /// pane — and the grid's never learned it. So tapping an amber row for a
    /// hand-started session searched Terminal for a tab that was not there,
    /// logged `tab not found`, and returned. Nothing moved, nothing was said.
    ///
    /// Reported 26 Aug: *"I clicked on default launcher here and it didn't go
    /// to the agent, it didn't do anything, no error just nothing, absolutely
    /// terrible experience. It should end manual session and open tmux —
    /// we've fixed this issue before already."* Both halves of that are right:
    /// it is the fix that already exists, on the other copy of the verb.
    ///
    /// The two copies now DO the same thing. They are still two copies —
    /// `StatusHUD.goToSession()` keeps its own body because the launch
    /// self-tests pin its in-flight guard and its "Opening that session's
    /// tab…" paint, and collapsing them is a change worth making on its own
    /// rather than inside a fix for the behaviour. That collapse is the
    /// follow-up; until it happens, a change to this verb has to be made
    /// twice, and this comment is the warning that it does.
    ///
    /// Ask claude itself why a launch could not come up, off the main thread,
    /// and log the verdict so we can tell for sure. Not shown to the user
    /// (non-technical, ruled 10 Sep): the app repairs what it safely can and
    /// this is the record for us. Fire-and-forget, so a failure card is never
    /// delayed by the probe's deadline. Claude-only: the probe is a claude
    /// startup, so it is skipped for other harnesses.
    nonisolated func diagnoseClaudeHealth(adapter: any HarnessAdapter, because reason: String) {
        guard adapter.id == ClaudeCodeAdapter().id else { return }
        Task.detached {
            let verdict = ClaudeHealth.check()
            Permissions.log("claude-health (\(reason)): \(verdict.kind.rawValue): "
                + verdict.summary
                + (verdict.evidence.isEmpty ? "" : " :: " + verdict.evidence))
            Track.record("claude_health", [
                "kind": .token(verdict.kind.rawValue),
                "because": .token(reason),
                "detail": .prose(verdict.summary
                    + (verdict.evidence.isEmpty ? "" : ", " + verdict.evidence))])
        }
    }

    /// Go to Agent for an agent whose interface is a program on this Mac:
    /// a Terminal window running it in the agent's directory. OpenCode's TUI
    /// opens the same session the protocol provider is driving
    /// (`opencode --session`), so what you see there is what you have been
    /// talking to. Off the main thread, like every other AppleScript here.
    func openShell(_ command: String, in directory: String) {
        let line = SessionLauncher.manualLaunch(directory: directory, command: command)
        Permissions.log("door: shell in \(directory): \(command)")
        Task.detached(priority: .userInitiated) {
            // Every dynamic piece goes through `quoted form of`, never
            // Swift-side escaping (the rule `TerminalTabFocus` records).
            let literal = line.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let script = """
                tell application "Terminal"
                  activate
                  do script "\(literal)"
                end tell
                """
            if case .failure(let error) = AppleScript.run(script: script) {
                Failures.report(.launchFailed, reason: "shell door: \(error)",
                                card: "Couldn't open a Terminal for that agent: \(error)")
            }
        }
    }

    /// Go to Agent for a screen that lives in a named pane on our tmux socket
    /// (an OpenCode agent's TUI). Raise the window already showing it, or
    /// attach one; never a second copy of the same screen.
    func attachPane(_ name: String) {
        Permissions.log("door: pane \(name)")
        Task.detached(priority: .userInitiated) {
            let outcome = await TerminalTabFocus.focus(tmuxSession: name)
            Permissions.log("door: pane \(name) -> \(outcome)")
            if case .failed(let reason) = outcome {
                Failures.report(.launchFailed, reason: "pane door: \(reason)",
                                card: "Couldn't open that agent's window: \(reason)")
            }
        }
    }

    /// And every outcome speaks. Four of the five exits used to be a log line
    /// and a silent return, which on a control you just pressed is
    /// indistinguishable from the app being broken, the exact complaint.
    ///
    /// `reviveIfGone`: a dead agent is revived and then opened, in that order,
    /// rather than reported. Ruled 11 Sep, after the card said "That agent
    /// isn't running any more. Revive it from Past Agents." to a person who
    /// had just watched it die: *"Well no shit it's no longer running. Like,
    /// restart it if it's no longer running. What the fuck is that supposed
    /// to do?"* The verb is GO TO AGENT; an agent that has to be brought
    /// back first gets brought back first. `false` on the hop the revive
    /// itself makes afterwards, so a session that came back without a
    /// findable process is said so once, never chased in a loop.
    func goToSession(_ sessionId: String, reviveIfGone: Bool = true) {
        let began = Date()
        // **A provider agent's door first** (12 Oct). The walk below knows
        // terminal sessions only, so an OpenCode agent reached from the Past
        // Agents list or a row menu was "not live any more, and nothing on
        // disk can bring it back", on a card whose own GO TO AGENT button
        // would have opened its pane: the card asks the snapshot for the
        // door and this function never did. The row and the card already
        // take `AgentSession.door`; this is the third copy of that verb,
        // made the same.
        if let agent = agents?.snapshot.agent(sessionId) {
            switch agent.door {
            case .page(let url):
                Permissions.log("goTo: \(sessionId.prefix(8)) is a \(agent.provider) agent; opening its page")
                NSWorkspace.shared.open(url)
                hud.finishGoToSession(nil, about: sessionId)
                return
            case .shell(let command, let directory):
                openShell(command, in: directory)
                hud.finishGoToSession(nil, about: sessionId)
                return
            case .pane(let name):
                attachPane(name)
                hud.finishGoToSession(nil, about: sessionId)
                return
            case .terminal, .none:
                break
            }
        }
        // `detail` is the transfer failure's reason (the app's own words, an
        // AppleScript error, why a resume did not restart), never the user's,
        // and until now it reached app.log only. Scrubbed and bounded by .prose.
        let report: @Sendable (String, String?) -> Void = { outcome, detail in
            var props: [String: TrackValue] = [
                "agent_id": Track.hash(sessionId), "outcome": .token(outcome),
                "ms": .int(Int(Date().timeIntervalSince(began) * 1000))]
            if let detail { props["detail"] = .prose(detail) }
            Track.record("go_to_agent", props)
        }
        Task.detached { [weak self] in
            // `agents` alone made GO TO AGENT a permanent no-op for every
            // Codex session (26 Aug) — silently logged and returned, never
            // navigated, because Codex has no registry to appear in here.
            // The registry first; then the one shape the registry cannot
            // witness, a Claude Code pane this app launched that is alive on
            // its tty and stopped on a dialog, so it has not registered and
            // will not until somebody answers. That somebody is the person
            // pressing this button; refusing them with "isn't running any
            // more" and a revive that the guard then refuses (21 Sep) is a
            // door painted on a wall.
            guard let live = ((ClaudeAgentsCLI().sessions() ?? [])
                + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                .first(where: { $0.sessionId == sessionId })
                ?? FileSessionOwnershipStore.shared.unregisteredButAlive(sessionId: sessionId)
            else {
                let short = sessionId.prefix(8)
                // The card's guard comes down HERE, before anything else is
                // looked up. The 12 Aug contract is that the button never
                // blocks on a walk, and the walk below is a discovery scan:
                // 5 s on a cold cache at launch, measured 11 Sep by the
                // launch self-test, whose 3 s round trip failed on the first
                // deploy of this branch. Whatever follows paints for itself:
                // the revive its receipt, the refusal its own result card.
                await MainActor.run { [weak self] in self?.hud.releaseGoToSessionGuard() }
                // Not running, but on disk and revivable: bring it back, then
                // come back here with `reviveIfGone: false` to open it.
                if reviveIfGone,
                   let known = SessionDiscovery.discover().sessions
                       .first(where: { $0.sessionId == sessionId })
                       ?? SessionDiscovery.archived(sessionId: sessionId),
                   known.revivable {
                    let name = known.title
                        ?? CodexThreadNames.all()[sessionId]
                        ?? short.uppercased()
                    Permissions.log("goTo: \(short) is not live any more — reviving \(name) "
                        + "first, then opening it")
                    report("not_live_reviving", nil)
                    await MainActor.run { [weak self] in
                        self?.revive(sessionId, name: name, thenGoTo: true)
                    }
                    return
                }
                Permissions.log("goTo: \(short) is not live any more"
                    + (reviveIfGone ? ", and nothing on disk can bring it back"
                                    : ", even after its revive"))
                report("not_live", nil)
                await MainActor.run { [weak self] in
                    self?.hud.finishGoToSession(reviveIfGone
                        ? "That agent isn't running any more, and I can't find its history "
                          + "to bring it back from."
                        : "That agent came back, but I can't find its process to open. "
                          + "Try again in a moment.", about: sessionId)
                }
                return
            }

            // Ruled 10 Sep ("recovery on tap"): a row waiting at the agent
            // view is a conversation that Claude Code moved into a background
            // job when the left arrow was pressed. Raising its window lands
            // on the agent view, and the app keeps refusing to type into a
            // background job. Robert: "when I click on an Amber row that's
            // been backgrounded, I want it to be foregrounded." Measured the
            // same morning on a scratch session: the job's transcript carries
            // the conversation, `claude stop <job>` then `--resume <job>`
            // keeps every word, and resuming the ORIGINAL id instead silently
            // forks a stale branch. So the tap brings the conversation back as
            // an ordinary session under this app's own pane, and the rest of
            // this function never sees it.
            if live.waitingFor == Readiness.agentView, let job = live.parkedJob {
                await self?.recoverParkedSession(sessionId, live: live, job: job, report: report)
                return
            }

            // Already in a pane? Then this is only a matter of raising a
            // window. Registry first — a tty is two stale hops from the truth.
            //
            // The ledger's whole answer is read here, not its nil-collapsed
            // view: on 15 Sep a TEST build read "not on my server" as
            // "hand-started", ended two live agents and moved them where the
            // real app could not follow. `.elsewhere` and `.unknown` are
            // answers, and neither is a transfer.
            let location = AgentLedger.locate(sessionId: sessionId, pid: live.pid, harness: live.harness)
            let tty: String
            switch location {
            case .here(let owned, _):
                tty = owned.paneTty
            case .elsewhere(let why):
                Permissions.log("goTo: \(sessionId.prefix(8)) is \(why); nothing to do from here")
                report("elsewhere", why)
                await MainActor.run { [weak self] in
                    self?.hud.finishGoToSession("That agent is running under another Tranquility "
                        + "Base instance (\(why)). Nothing was closed.", about: sessionId)
                }
                return
            case .unknown(let why):
                Permissions.log("goTo: \(sessionId.prefix(8)) location unknown: \(why)")
                report("location_unknown", why)
                await MainActor.run { [weak self] in
                    self?.hud.finishGoToSession("I can't tell where that agent is right now "
                        + "(\(why)). Nothing was closed. Try again in a moment.", about: sessionId)
                }
                return
            case .gone:
                Permissions.log("goTo: \(sessionId.prefix(8)) is gone by the ledger's account")
                report("gone", nil)
                await MainActor.run { [weak self] in
                    self?.hud.finishGoToSession("That agent isn't running any more.", about: sessionId)
                }
                return
            case .unhosted:
                // Hand-started: end it and bring it up under tmux, which is
                // the only way a human and this app can both reach it. Same
                // mechanism the card uses, with the session's OWN harness.
                Permissions.log("goTo: \(sessionId.prefix(8)) is hand-started — "
                    + "transferring to tmux")
                let attempt = SessionLauncher.OwnershipTransfer.attempt(
                    sessionId: sessionId,
                    launch: HarnessLaunch.forExistingSession(sessionId))
                guard let moved = attempt.moved else {
                    let message: String
                    switch attempt {
                    case .endedButNotRestarted(let why, _, let manual):
                        Permissions.log("goTo: transfer ended but did not restart "
                            + "\(sessionId.prefix(8)) — \(why)")
                        report("transfer_ended_not_restarted", why)
                        await MainActor.run {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(manual, forType: .string)
                        }
                        message = "That session was closed and couldn't be reopened here. "
                            + "Copied the manual revival command to your clipboard. "
                            + "Paste it in a terminal."
                    case .refused(let why):
                        Permissions.log("goTo: transfer refused \(sessionId.prefix(8)) — \(why)")
                        // A refusal because ANOTHER process already holds this
                        // id is not a dead end: that process is the session
                        // the reader was asking for. Naming its pid and
                        // stopping there is correct and useless — the button
                        // was pressed to look at something, so raise the pane
                        // it is sitting in rather than reporting a conflict
                        // and leaving them nowhere.
                        //
                        // Only when every holder is an orphan with no pane is
                        // there genuinely nowhere to go, and then the card has
                        // to say so plainly instead of pretending otherwise.
                        let holders = ResumeGuard.check(sessionId: sessionId).holders
                        if !holders.isEmpty,
                           let pane = ResumeGuard.routablePane(among: holders) {
                            Permissions.log("goTo: routing to the process already holding "
                                + "\(sessionId.prefix(8)) at \(pane.paneTty)")
                            let outcome = await TerminalTabFocus.focus(
                                tty: pane.paneTty, sessionId: sessionId)
                            if case .focused = outcome {
                                report("focused_other_holder", nil)
                                await MainActor.run { [weak self] in
                                    self?.hud.finishGoToSession(nil, about: sessionId)
                                }
                                return
                            }
                            Permissions.log("goTo: could not raise \(pane.paneTty) — \(outcome)")
                            Failures.report(.deliveryFailed,
                                            reason: "goTo: could not raise \(pane.paneTty): \(outcome)")
                        }
                        // Copy per the house rule: no em dashes on a card
                        // (`scripts/check-house-copy.sh`, landed with the
                        // locale fix). The no-holders wording is main's.
                        message = holders.isEmpty
                            ? "Couldn't move that session under tmux. It is still running "
                                + "in its own terminal, and nothing was closed."
                            : "That session is already running elsewhere and its window "
                                + "could not be raised. Nothing was closed."
                    case .moved:
                        message = ""
                    }
                    report("transfer_refused", message)
                    await MainActor.run { [weak self] in self?.hud.finishGoToSession(message, about: sessionId) }
                    return
                }
                await MainActor.run { [weak self] in
                    self?.hud.attachLivePid(moved.pid, sessionId: sessionId)
                }
                tty = moved.pane.paneTty
            }

            let outcome = await TerminalTabFocus.focus(tty: tty, sessionId: sessionId)
            // What was actually raised, not what we asked for. The old line
            // printed the PANE tty while the script raised a Terminal tab it
            // had found by a different tty entirely, so twelve wrong windows
            // in a row logged as twelve successes and the record could not be
            // used to tell a hit from a corpse (13 Sep). The window id here
            // is only as honest as the raise that just used it: on 17 Sep the
            // table held a stranger's id and four "focused … window 725"
            // lines agreed with it. `TerminalTabFocus` now refuses to raise a
            // window whose name does not carry this session, so an id that
            // reaches this line has been checked against the window itself.
            let landedOn = TmuxOwnership.pane(forSessionId: sessionId, pid: nil)
                .map { pane in
                    TerminalWindows.windowId(for: pane.sessionName)
                        .map { "\(pane.sessionName) in Terminal window \($0)" }
                        ?? pane.sessionName
                } ?? tty
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch outcome {
                case .focused:
                    Permissions.log("goTo: focused \(landedOn)")
                    report(location.pane == nil ? "focused_after_transfer" : "focused", nil)
                    self.hud.finishGoToSession(nil, about: sessionId)
                case .tabGone:
                    Permissions.log("goTo: tab not found for \(tty)")
                    report("tab_gone", nil)
                    self.hud.finishGoToSession("That agent's window isn't open any more.", about: sessionId)
                case .timedOut(let seconds):
                    Permissions.log("goTo TIMEOUT after \(seconds)s for \(tty)")
                    report("timed_out", nil)
                    self.hud.finishGoToSession("Terminal didn't answer within \(seconds) seconds. "
                                        + "The session is fine. Try again in a moment.", about: sessionId)
                case .failed(let message):
                    Permissions.log("goTo FAILED: \(message)")
                    report("failed", nil)
                    self.hud.finishGoToSession("Couldn't control Terminal: \(message)", about: sessionId)
                }
            }
        }
    }

    /// Bring a parked conversation back as an ordinary session.
    ///
    /// The steps, in order, each of them a documented CLI command or the
    /// app's own revive path, and each measured on a scratch session on
    /// 10 Sep before this was written:
    ///
    ///   1. A busy job is mid-turn; stopping it would lose the turn. Raise
    ///      the window and say so. Nothing else happens.
    ///   2. Decide which id carries the conversation. The job does, once
    ///      Claude Code has copied the history into its transcript (on first
    ///      use). A job killed before that has a bare transcript, and then the
    ///      origin is the only copy of the history. Resuming the wrong one
    ///      forks the conversation, which is the measured failure mode, so
    ///      this is decided from the file, never assumed.
    ///   3. `claude stop <8-char job id>`. A job that is already gone answers
    ///      "No job matching", which is fine.
    ///   4. End the original's shell. It is showing the agent view and holds
    ///      no conversation. Ctrl+C twice, which is what its own screen says
    ///      quits; SIGTERM if it ignores that; and a refusal card if it
    ///      survives even that, with nothing else changed.
    ///   5. Resume the chosen id through `revive`, which speaks the brief,
    ///      launches under this app's tmux, records ownership, and puts GO TO
    ///      AGENT on the card. From here on it is a session like any other.
    ///
    /// Off-main throughout: every step is a subprocess or a wait. The panel
    /// is touched only through `MainActor.run`.
    nonisolated func recoverParkedSession(_ sessionId: String, live: LiveSession,
                                          job: LiveSession.ParkedJob,
                                          report: @Sendable (String, String?) -> Void) async {
        let short = String(sessionId.prefix(8))
        let name = GridAssembler.tabDisplayName(live: live, callsign: nil)
        let pane = TmuxOwnership.pane(forSessionId: sessionId, pid: live.pid)

        if job.status == "busy" {
            Permissions.log("recover: \(short) is parked and its job \(job.jobId) is busy; raising the window only")
            report("parked_busy", nil)
            if let pane { _ = await TerminalTabFocus.focus(tty: pane.paneTty, sessionId: sessionId) }
            await MainActor.run {
                self.hud.finishGoToSession("\(name) is still working in the background. "
                    + "Tap again when it goes idle and it will come back as a normal session.",
                    about: sessionId)
            }
            return
        }
        await MainActor.run { self.hud.showReceipt(.reviving(name)) }

        var resumeId = SessionLineage.origin(of: sessionId)
        if let jobFull = job.sessionId, let cwd = job.cwd ?? live.cwd {
            let path = TranscriptTitles.defaultPath(cwd: cwd, sessionId: jobFull)
            let since = job.startedAt.map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantFuture
            if SessionLineage.carriesHistory(transcript: URL(fileURLWithPath: path), before: since) {
                resumeId = jobFull
            } else {
                Permissions.log("recover: job \(job.jobId) never received the history "
                    + "(stopped before first use?); resuming the origin \(resumeId.prefix(8)) instead")
            }
        }

        let accountLaunch = HarnessLaunch.forExistingSession(sessionId)
        if let reason = accountLaunch.resolutionError {
            await MainActor.run { self.hud.finishGoToSession(reason, about: sessionId) }
            return
        }
        var environment = ProcessInfo.processInfo.environment
        if let account = accountLaunch.account {
            do { _ = try SavedAccountIdentity.read(account: account, directory: live.cwd.map { URL(fileURLWithPath: $0) }) }
            catch {
                await MainActor.run { self.hud.finishGoToSession(error.localizedDescription, about: sessionId) }
                return
            }
            for key in SavedAccount.authenticationOverrides { environment.removeValue(forKey: key) }
            environment["CLAUDE_CONFIG_DIR"] = account.root.path
            do { try SessionAccountStore.shared.bind(resumeId, targetID: account.id, root: account.root) }
            catch {
                await MainActor.run { self.hud.finishGoToSession(error.localizedDescription, about: sessionId) }
                return
            }
        }
        if let binary = ClaudeAgentsCLI.resolveBinary() {
            switch Subprocess.run(binary, ["stop", job.jobId], environment: environment, timeout: 20) {
            case .success(let out):
                Permissions.log("recover: claude stop \(job.jobId): "
                    + out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
            case .failure(let error):
                Permissions.log("recover: claude stop \(job.jobId) failed: \(error.message.prefix(160))")
                Failures.report(.reviveFailed,
                                reason: "recover: claude stop \(job.jobId) failed: \(error.message.prefix(160))",
                                session: job.sessionId)
            }
        }
        if let jobFull = job.sessionId {
            var tries = 0
            while tries < 20, !ResumeGuard.check(sessionId: jobFull).holders.isEmpty {
                try? await Task.sleep(nanoseconds: 500_000_000); tries += 1
            }
            if !ResumeGuard.check(sessionId: jobFull).holders.isEmpty {
                Permissions.log("recover: job \(job.jobId) still has a process after stop; the resume guard will refuse")
            }
        }

        if ProcessProbe.isAlive(live.pid) {
            if let pane {
                _ = Tmux.run(["send-keys", "-t", pane.paneId, "C-c"], socket: pane.socketName)
                try? await Task.sleep(nanoseconds: 400_000_000)
                _ = Tmux.run(["send-keys", "-t", pane.paneId, "C-c"], socket: pane.socketName)
            }
            var tries = 0
            while tries < 16, ProcessProbe.isAlive(live.pid) {
                try? await Task.sleep(nanoseconds: 500_000_000); tries += 1
            }
            if ProcessProbe.isAlive(live.pid) {
                Permissions.log("recover: shell pid \(live.pid) ignored ctrl+c twice; sending SIGTERM")
                kill(pid_t(live.pid), SIGTERM)
                tries = 0
                while tries < 10, ProcessProbe.isAlive(live.pid) {
                    try? await Task.sleep(nanoseconds: 500_000_000); tries += 1
                }
            }
            if ProcessProbe.isAlive(live.pid) {
                Permissions.log("recover: shell pid \(live.pid) would not exit; stopping here")
                report("shell_would_not_exit", nil)
                await MainActor.run {
                    self.hud.showReceipt(.notRevived(
                        "the old shell (pid \(live.pid)) would not exit; nothing else was changed"))
                }
                return
            }
        }

        Permissions.log("recover: \(short): job \(job.jobId) stopped, shell \(live.pid) ended, "
            + "resuming \(resumeId.prefix(8))")
        report(resumeId == sessionId ? "recovered_origin" : "recovered_job", nil)
        await MainActor.run { self.revive(resumeId, name: name) }
    }

    /// `thenGoTo`: GO TO AGENT on a dead row lands here, and once the session
    /// is confirmed live it goes on to open it (11 Sep). Only on a CONFIRMED
    /// pid: a revive whose process never registered has nothing to open, and
    /// says so instead of hopping.
    func revive(_ sessionId: String, name: String, thenGoTo: Bool = false) {
        Track.record("agent_revive_requested", ["agent_id": Track.hash(sessionId)])
        // The door claims the id HERE, before discovery and the announce,
        // not at `resumeTmux` where the guard's own claim begins. A second
        // tap 3.6 s after the first (21 Sep) ran the whole flow again: its
        // announce cancelled the first tap's brief mid-sentence, and its
        // resume reached the guard only to be refused, which the card then
        // rendered as "Couldn't reopen … paste the manual revival command"
        // over a resume that landed three seconds later. A second tap is
        // the same receipt the first one already showed, and nothing else.
        guard ResumeGuard.beginIntent(sessionId) else {
            Permissions.log("revive: \(sessionId.prefix(8)) tapped again while the first "
                + "tap is still reopening it; nothing started, nothing announced")
            hud.showReceipt(.reviving(name))
            return
        }
        hud.showReceipt(.reviving(name))
        Task.detached {
            defer { ResumeGuard.endIntent(sessionId) }
            // An agent older than the grid's thirty days is reached only by a
            // Past Agents search, and only the archive walk knows it.
            let fresh = SessionDiscovery.discover(ttl: 0).sessions
                .first { $0.sessionId == sessionId }
                ?? SessionDiscovery.archived(sessionId: sessionId)
            // BRANCH ON THE HARNESS, never on absence.
            //
            // This read `guard let fresh else { ...Codex... }`, which worked
            // only while `discover()` returned Claude Code alone: a Codex id
            // was missing from that list, and missing meant "try Codex". The
            // 31 Aug unification put both harnesses in one list, so every
            // Codex session is now FOUND, the guard stopped firing, and Codex
            // revives fell through to the Claude Code path.
            //
            // That path launches the command and then waits for a NEW thread
            // id to appear (`awaitCodexRegistration`), which is right for a
            // fresh launch and impossible for a resume: the thread already
            // exists, its lock file is already there, and only its mtime
            // moves. So the pane came up correctly, Codex ran, and the panel
            // said "started but hasn't come back yet" and handed over a manual
            // command. Measured: the lock for 01a05338 is stamped 15:03,
            // exactly the moment of the revive that reported failure.
            //
            // A nil that meant "not Claude Code" quietly became a nil that
            // means "not found at all". Asking the row what harness it is
            // cannot rot that way.
            guard let fresh, fresh.harness == ClaudeCodeAdapter().id else {
                // Codex, or a session no list knows: check Codex history
                // before refusing outright. A genuinely different mechanism below,
                // not a reimplementation: Codex attach goes through
                // `attemptCodexResume`, never `SessionLauncher.resume`,
                // because Codex's own single-writer lock is what answers
                // "already live", not a probe run beforehand (the settled
                // design, 2026-08-22-tb-codex-hand-started-adoption — the
                // same branch `tbase revive` already has and already
                // proved live).
                let codexFound = fresh ?? SessionDiscovery.discover().sessions
                    .filter { $0.harness == CodexAdapter().id }
                    .first { $0.sessionId == sessionId }
                guard let codexFound, codexFound.revivable, let cwd = codexFound.cwd else {
                    Permissions.log("revive: refused \(sessionId.prefix(8)) — "
                        + (codexFound == nil ? "no longer on disk"
                           : "its directory is gone"))
                    await MainActor.run { [weak self] in
                        self?.hud.showReceipt(.notRevived(
                            codexFound == nil ? "no longer on disk" : "its directory is gone"))
                    }
                    return
                }
                await MainActor.run { [weak self] in self?.announceNext(only: sessionId) }
                let outcome = SessionLauncher.attemptCodexResume(
                    sessionId: sessionId, directory: cwd)
                if case .success(.attached) = outcome {
                    Permissions.log("revive: attached codex \(sessionId.prefix(8))")
                    // The same finish as Claude's branch, by the same call: the
                    // card that says RESUMED needs the pid to grow its door.
                    let pid = await self.confirmRevivedPid(sessionId: sessionId)
                    if pid == nil {
                        Permissions.log("revive: codex \(sessionId.prefix(8)) attached but "
                            + "never showed up as a live process — the card keeps its "
                            + "receipt and loses its door")
                    }
                    await MainActor.run { [weak self] in
                        self?.hud.showReceipt(.revived(name))
                        if thenGoTo, pid != nil { self?.goToSession(sessionId, reviveIfGone: false) }
                    }
                    return
                }
                // The pane came up and STOPPED on a screen only a person
                // answers (the hooks-review consent, the update chooser). It
                // is alive, it is ours, and it is not resumed. Until 11 Sep
                // this was a `.failure`, which fell through to the adoption
                // below: the process on the chooser was adopted as RESUMED,
                // the next dictation was typed into the menu, and its Return
                // chose "Update now". Show the pane and say what it asks;
                // never adopt it.
                if case .success(.stoppedOnPrompt(let says, let screen, let pane)) = outcome {
                    Permissions.log("revive: codex \(sessionId.prefix(8)) is waiting on a "
                        + "question, not resumed. Its screen says: " + screen)
                    let opened = SessionLauncher.showPane(
                        pane: pane,
                        why: "the revive stopped on a question only a person answers")
                    await MainActor.run { [weak self] in
                        self?.hud.showResult(
                            "\(name) is waiting for you. \(says)"
                            + (opened ? " I opened its terminal."
                                      : " I couldn't open its terminal; it is in tmux pane "
                                        + pane.paneId + "."))
                    }
                    return
                }
                // Both remaining answers mean "already running", and BOTH of
                // them used to end here in a receipt that told Robert to go
                // find a terminal. He had already done the only thing that
                // could have worked: the process was alive the whole time, TB
                // had simply never recorded where. Adopt it. (31 Aug: pid
                // 46356 running for thirteen minutes behind a "COULDN'T
                // ATTACH", the record still naming yesterday's dead pid.)
                if let pane = SessionLauncher.adoptRunningCodex(
                    sessionId: sessionId, cwd: cwd) {
                    Permissions.log("revive: adopted running codex "
                                    + "\(sessionId.prefix(8)) at \(pane.paneId)")
                    // Adoption has just written the ownership record, so this
                    // finds the pid on its first look — but it is the same call
                    // either way, because two ways to finish a revive is how
                    // one of them ends up missing a door.
                    let pid = await self.confirmRevivedPid(sessionId: sessionId)
                    await MainActor.run { [weak self] in
                        self?.hud.showReceipt(.revived(name))
                        if thenGoTo, pid != nil { self?.goToSession(sessionId, reviveIfGone: false) }
                    }
                    return
                }
                switch outcome {
                case .success(.alreadyLive):
                    Permissions.log("revive: refused \(sessionId.prefix(8)) — already live elsewhere")
                    await MainActor.run { [weak self] in
                        self?.hud.showReceipt(.notRevived(
                            "it's already running somewhere I don't control. End it in that terminal"))
                    }
                case .success(.exitedWithoutResuming(let lastScreen)):
                    // The answer that used to be spelled "already running
                    // somewhere I don't control". It sent Robert to hunt for
                    // a terminal three times in three minutes on 1 Sep, for
                    // three sub-agent threads that had never had one — while
                    // Codex's actual reason sat on a pane nobody captured.
                    // A card, not a chip: the reason is a sentence, and the
                    // chip truncates at about thirty characters.
                    let why = lastScreen.map { SessionLauncher.pointOfFailure(in: $0) }
                    Permissions.log("revive: codex \(sessionId.prefix(8)) exited without "
                        + "resuming — " + (why ?? "nothing on its screen to read"))
                    await MainActor.run { [weak self] in
                        self?.hud.showResult(why.map {
                            "\(name) didn't come back. Codex said: \($0)"
                        } ?? "\(name) didn't come back, and Codex exited without leaving "
                            + "anything on screen to explain why.")
                    }
                case .failure(let error):
                    Permissions.log("revive: failed codex \(sessionId.prefix(8)) — \(error.message)")
                    Failures.report(.reviveFailed,
                                    reason: "revive failed (codex): \(error.message)",
                                    harness: "codex", session: sessionId)
                    await MainActor.run { [weak self] in
                        self?.hud.showReceipt(.notRevived("couldn't attach"))
                    }
                default:
                    break
                }
                return
            }
            guard let command = fresh.reviveCommand else {
                // One receipt per reason (18 Aug). `alreadyAwake` used to answer
                // for all four, and it is only true for the first — so the
                // panel's single word on a refusal was false in the three cases
                // that are not "it came back on its own". That was survivable
                // while REVIVE was a hover verb on a list; it is not, now that
                // the lamp is the switch and this is what the switch says back.
                let why = fresh.liveness
                Permissions.log("revive: refused \(sessionId.prefix(8)) — liveness \(why.rawValue)")
                await MainActor.run { [weak self] in
                    switch why {
                    case .live:
                        self?.hud.showReceipt(.alreadyAwake)
                    // `gone` with no revive command means the one other thing
                    // `revivable` tests: the launch directory is no longer there,
                    // so `--resume` would land nowhere.
                    case .gone:
                        self?.hud.showReceipt(.notRevived("its directory is gone"))
                    case .unknown:
                        self?.hud.showReceipt(.notRevived("can't tell if it's running"))
                    }
                }
                return
            }
            // Say what it was doing, the moment you ask for it back (ruled
            // 18 Aug: "revive likewise should basically work the same — if
            // you're reviving, it should reopen the agent message").
            //
            // Announced BEFORE the resume rather than after, and not waiting on
            // it: unlike a launch, a revived session already has a brief, so
            // there is nothing to synthesize and nothing to wait for. The same
            // door a launch greeting uses, which means the same voice — this
            // session's own, assigned long ago — and the same reply routing,
            // under the same id, because `--resume` keeps it.
            //
            // A reply that beats the process back is not lost: dispatch checks
            // readiness and says "can't take this yet, your words are kept."
            await MainActor.run { [weak self] in self?.announceNext(only: sessionId) }
            // The session's OWN harness, not the default one. `resume` and
            // `manualRevival` both default to Claude Code, and a Codex session
            // reviving through that default gets Claude Code's flag spelling
            // with Codex's binary: `codex --dangerously-bypass-… --resume <id>`,
            // which Codex rejects outright ("unexpected argument '--resume'
            // found" — it is `codex resume <id>`, a subcommand). The pane then
            // exits inside a second and the launch survival check reports it as
            // "gone within a second", which is true and says nothing about why.
            //
            // Measured 26 Aug on f83191a4. The same default made the RESCUE
            // wrong in the same breath: the command copied to the clipboard was
            // the same unusable spelling, so the card said "copied the manual
            // revival command" and handed over something that could not work
            // for that agent. One default, two lies.
            let launch = HarnessLaunch.forExistingSession(sessionId)
            switch SessionLauncher.resume(sessionId: sessionId, directory: command.cwd,
                                          launch: launch) {
            case .success(let revivedPane):
                // The receipt waits for the session to actually come back.
                // It used to fire here, the instant `resume` returned — which
                // means only that a command was issued and its pane did not
                // die within a second. Measured 26 Aug: a revive said
                // "✓ RESUMED" and the process it started sat five minutes
                // without ever registering — no live row, no Go to Agent, no
                // correction. "Revived" has to mean "confirmed live".
                // The announce fired before this resume even started (see
                // `attachLivePid`'s doc comment) — by the time `resume` has
                // returned, the process has been up for however long the
                // trust-prompt watch took, so `claude agents --json` should
                // already know it. A few short retries, not a bare single
                // shot, because that registration is still a separate
                // process's own timing, not this call's.
                // `agents` alone never carries a revived Codex session either
                // (26 Aug) — attemptCodexResume already writes an ownership
                // record on a successful attach, so liveNonRegistrySessions()
                // has it from the first iteration, no retries needed for that
                // harness, but the loop still costs nothing to share.
                let registered = await self.confirmRevivedPid(sessionId: sessionId) != nil
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if registered {
                        self.hud.showReceipt(.revived(name))
                        if thenGoTo { self.goToSession(sessionId, reviveIfGone: false) }
                    } else {
                        // It launched and it is not answering. Say so, and
                        // hand over the line that does not need us — the same
                        // rescue the failure branch offers, for the same
                        // reason: this is the state where the app cannot help.
                        // What the pane SAYS, not merely that it said nothing
                        // to us. The 27 Aug lesson applied to the second path
                        // that has it: a revive stuck on an update prompt, an
                        // auth screen, or a resume-depth question is a pane
                        // with the answer on it, and this branch used to log
                        // only the absence — the shape that cost an afternoon
                        // on the launch path.
                        // Unconditional, for the same reason the launch path
                        // is: `paneState` asked whether the harness's banner
                        // was up, and for Claude Code that question always
                        // answered yes — `settledBannerNeedle` is the word
                        // "Claude", which every dialog it can stop on
                        // contains. So `.stopped` was unreachable here too,
                        // and a revive that landed on the Bypass Permissions
                        // gate fell through to the clipboard branch below and
                        // told the reader to paste a command, over a pane
                        // that was one keypress from running.
                        //
                        // Registration already failed. That is the finding.
                        // Show the pane and quote it, whatever is on it.
                        //
                        // And NAME the question when the adapter knows it,
                        // and carry the pid, because a card that says "needs
                        // you" with no door and no question is the card
                        // Robert got three times on 21 Sep: "needs me what?"
                        // The pid is on the pane's own tty; registration is
                        // what failed, not the process. With it the card
                        // grows GO TO AGENT, and `goToSession` accepts an
                        // unregistered-but-alive pane for the same reason.
                        let asked = SessionLauncher.paneQuestion(pane: revivedPane,
                                                                 adapter: launch.adapter)
                        let screen = asked.tail
                        let pid = ProcessProbe.pid(onTty: revivedPane.paneTty,
                                                   containing: sessionId)
                        Permissions.log("revive: \(sessionId.prefix(8)) launched but never "
                            + "registered (pid \(pid.map(String.init) ?? "unknown")). "
                            + (asked.says.map { "It is on a question this app knows: \($0) " }
                               ?? "")
                            + "Opening a window. Its screen says: "
                            + (screen.isEmpty ? "(nothing readable)" : screen))
                        let opened = SessionLauncher.showPane(
                            pane: revivedPane,
                            why: "the revive never registered, and its screen is the only "
                                + "thing that knows why")
                        // The clipboard rescue survives, but as the FALLBACK
                        // it always should have been: it is what you need when
                        // no window could be opened, not the first thing a
                        // reader is handed while a live pane sits there with
                        // the answer on it.
                        if !opened {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                SessionLauncher.manualRevival(
                                    sessionId: sessionId, directory: command.cwd, launch: launch),
                                forType: .string)
                        }
                        // The card states what was MEASURED and shows what
                        // was seen. Not "is asking you a question": the
                        // measurement is a live process that never started
                        // and stopped redrawing, which is also what an auth
                        // screen, an update prompt, or a hang looks like. A
                        // recognised needle names the screen in the log; the
                        // card carries the screen itself, which is true for
                        // every harness and every dialog nobody has named
                        // yet (ruled 21 Sep: "how is that gonna work for
                        // every kind of question"). No pid means the process
                        // is gone, which is the other card entirely.
                        self.hud.showResult(
                            (pid == nil
                             ? "\(name) didn't start; its process is gone."
                             : "\(name) is up but hasn't started. It's waiting on this:")
                            + (screen.isEmpty ? "" : " " + screen)
                            + (opened || pid == nil ? ""
                               : " I couldn't open its terminal; the manual revival "
                                 + "command is on your clipboard."),
                            about: (sessionId: sessionId, pid: pid, label: name))
                    }
                }
            case .failure(let error) where error.duplicateResume:
                // The other tap owns it and will report; see `beginIntent`
                // above for why this is nearly unreachable now. Not a
                // failure, not a clipboard.
                Permissions.log("revive: \(sessionId.prefix(8)) — \(error.message)")
                await MainActor.run { [weak self] in self?.hud.showReceipt(.reviving(name)) }
            case .failure(let error) where !error.alreadyRunning.isEmpty:
                // The guard's refusal is the OPPOSITE of a launch failure:
                // the session is up, in a pane, one keypress from whatever
                // it is waiting on. Until 21 Sep this took the branch below
                // and told Robert to paste a command, twice, over pid 31293
                // sitting on a dialog. The reader is sent to the session
                // that exists, which is what the guard's own doc says the
                // caller's job is, and the card carries the pid so GO TO
                // AGENT is there for the next time.
                let holders = error.alreadyRunning
                let pane = ResumeGuard.routablePane(among: holders)
                let asked = pane.map { SessionLauncher.paneQuestion(pane: $0, adapter: launch.adapter) }
                    ?? (says: nil, tail: "")
                let opened = pane.map {
                    SessionLauncher.showPane(pane: $0, why: "a revive found it already running")
                } ?? false
                Permissions.log("revive: \(sessionId.prefix(8)) is already running as pid "
                    + "\(holders[0].pid)"
                    + (pane.map { " at \($0.paneTty)" } ?? ", in no pane this app can raise")
                    + (asked.says.map { ". It is on a question: \($0)" } ?? "")
                    + (asked.tail.isEmpty ? "" : ". Its screen says: \(asked.tail)"))
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.hud.showResult(
                        "\(name) is already running"
                        + (asked.tail.isEmpty ? "." : " and its screen shows this: \(asked.tail)")
                        + (pane == nil ? " I can't find its terminal to open." : ""),
                        about: (sessionId: sessionId, pid: holders[0].pid, label: name))
                }
            case .failure(let error):
                // The cause is a log line, not a card: an exit status means
                // nothing to the person holding the mouse. What they get is
                // the command that does not depend on this app's environment
                // — which is exactly the axis the 24 Aug failure lived on,
                // where every in-app launch died and this line worked all
                // morning — and a retry offer only when a retry could differ.
                Permissions.log("revive: failed \(sessionId.prefix(8)) — \(error.message)")
                Failures.report(.reviveFailed,
                                reason: "revive failed: \(error.message)", session: sessionId)
                let manual = SessionLauncher.manualRevival(
                    sessionId: sessionId, directory: command.cwd, launch: launch)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(manual, forType: .string)
                    self.hud.showResult(
                        "Couldn't reopen \(name) here. Copied the manual revival command to "
                        + "your clipboard. Paste it in a terminal."
                        + (error.worthRetrying ? " Or tap it again." : ""))
                }
            }
        }
    }

    /// Wait for a just-resumed session to become visible as a live process,
    /// and hand its pid to the card on stage so GO TO AGENT appears.
    ///
    /// `revive()` announces the session's stored brief BEFORE resuming it
    /// (ruled 18 Aug: a recap has nothing worth waiting on), so the live-pid
    /// lookup inside that announce runs against a session that has not been
    /// relaunched yet and the card paints without its door. Something has to
    /// come back afterwards and finish the job.
    ///
    /// The Claude branch had this loop inline and its own comment said it
    /// served both harnesses — "attemptCodexResume already writes an
    /// ownership record on a successful attach, so liveNonRegistrySessions()
    /// has it from the first iteration". True, and unreachable: the Codex
    /// branch returns several hundred lines earlier and never arrived here.
    /// Robert, 31 Aug, on a card reading "01A05338 · RESUMED": "go to agent
    /// never appeared". So it is one function that both branches call, rather
    /// than one branch's loop that the other is documented to share.
    ///
    /// Twenty tries at 400ms. Registration is another process's timing, not
    /// this call's, and two seconds was a deadline chosen when nothing
    /// depended on it.
    @discardableResult
    func confirmRevivedPid(sessionId: String, tries: Int = 20) async -> Int? {
        for _ in 0..<tries {
            if let pid = ((ClaudeAgentsCLI().sessions() ?? [])
                + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                .first(where: { $0.sessionId == sessionId })?.pid {
                await MainActor.run { [weak self] in
                    self?.hud.attachLivePid(pid, sessionId: sessionId)
                }
                return pid
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return nil
    }

    /// The invitation's other half: a fresh agent in the artifact's own
    /// directory, opening with the artifact.
    ///
    /// The prompt is handed over twice on purpose. The clipboard copy is
    /// unconditional and cannot fail; the command-line copy is the one that
    /// makes the session start already holding the file, and it is skipped for
    /// any path carrying a quote, because that path would be interpolated
    /// through AppleScript into a shell and both layers quote differently. A
    /// session that opens blank with the prompt one ⌘V away is a small loss; a
    /// mangled `do script` is a window full of shell errors as the first thing
    /// a new user sees.
    func newSession(forArtifact path: String) {
        // Re-resolved rather than trusted: the card has been on screen for as
        // long as the user took to decide, and the string that reaches the
        // shell should be checked at the moment it is used, not the moment it
        // was displayed.
        guard let subject = DeepLink.subject(
            from: path, exists: { FileManager.default.fileExists(atPath: $0) })
        else {
            hud.showResult("That page's subject is no longer there. Nothing started.")
            return
        }
        let directory = subject.directory
        let opening = DeepLink.openingPrompt(for: subject)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(opening, forType: .string)
        let inline = DeepLink.openingCommand(base: SessionLauncher.defaultCommand,
                                             prompt: opening)
        let command = inline ?? SessionLauncher.defaultCommand
        Permissions.log("invitation: launching in \(directory) "
                        + "(prompt \(inline == nil ? "clipboard only" : "inline"))")
        Track.record("agent_launch_requested", ["via": "invitation", "prompt": inline == nil ? "clipboard" : "inline",
                                                "directory_id": Track.hash(directory)])
        // No greeting here. This session was started FOR something and the card
        // that offered it already said what; asking "how would you like to get
        // started?" over the top of an answered question is the app talking to
        // itself.
        newSession(directory: directory, command: command, greet: false, adapter: HarnessLaunch.settingsDefault.adapter, account: HarnessLaunch.settingsDefault.account)
    }

    /// Off-main like `revive()`: `launch()` drives Terminal through AppleScript
    /// and then watches the new tab for the trust prompt — its own doc says
    /// "call off-main". Until 12 Aug this ran on the main actor, and every
    /// NEW AGENT click beach-balled the app for the watcher's full 30s
    /// (app.log 22:00:24→22:00:59: launched, then "no trust prompt seen
    /// within 30s", with the main thread asleep in between).
    /// `greet` is false for the one launch that arrives already knowing what it
    /// is for — the artifact invitation, which hands the session its opening
    /// prompt. Everywhere else the greeting is the point: a launched agent is a
    /// waiting agent, and it says so.
    func newSession(directory dir: String, command: String, greet: Bool = true,
                    adapter: any HarnessAdapter = ClaudeCodeAdapter(),
                    initialFragments: [String] = [], account: SavedAccount? = nil,
                    continuing: AgentHandoff.Continuation? = nil) {
        // A continuation's card says what it is (ruled 2 Dec 2026): its own
        // name where a new agent has its directory, and its source in the
        // line. The name is chosen now, since everything it depends on is
        // already known, and it is the name the agent keeps.
        let continuationName = continuing.map { nameForContinuation(of: $0.sourceName) }
        let label = continuationName ?? (dir as NSString).lastPathComponent
        let line = continuing.map { LaunchGreeting.continuationLine(sourceName: $0.sourceName) }
            ?? LaunchGreeting.nextLine()
        let spokenLine = continuing == nil ? line : LaunchGreeting.continuationSpoken
        Track.record("agent_launch_requested", ["via": greet ? "new_agent" : "invitation",
                                                "harness": .token(adapter.id),
                                                "directory_id": Track.hash(dir)])
        let requestedAt = Date()

        // The card, FIRST — before Terminal is asked to do anything (ruled
        // 18 Aug). Painting after the launch meant painting after a window
        // opened, a CLI came up, a trust watcher settled and an id appeared in
        // `claude agents --json`: seconds of nothing, in answer to a button.
        // None of that is a precondition for asking the question, so none of it
        // is waited on. The session is attached underneath when it exists.
        // The voice this agent is about to be given, asked for before it has an
        // id to be given it under (ruled 18 Aug: "it should be the actual voice
        // for the agent, not a temporary one-off"). The greeting used the app's
        // own narrator, so a session introduced itself as one person and came
        // back as another the first time you pressed ⌃⌥. The peek is bound to
        // the session at registration, so the two cannot diverge.
        let voice = (try? store?.nextVoiceInRotation(roster: VoiceRoster.load())) ?? nil
        // The promise the card's answer waits on. Created with the card, because
        // the whole point of the card is that you may answer it before there is
        // an agent to answer — see PendingLaunch for what that cost before.
        // Where your attention was when the button was pressed, so the
        // adoption below can tell "still here" from "moved on". Read BEFORE the
        // launch is built and carried ON it (24 Aug): the microphone needs this
        // fact too, and as a local here it could not see it.
        let conversationAtLaunch = activeConversation?.sessionId
        let launch = greet ? PendingLaunch(label: label, directory: dir,
                                           conversationAtLaunch: conversationAtLaunch) : nil
        if let launch {
            do { try LaunchRecoveryStore.shared.save(LaunchRecoveryRecord(
                id: launch.stagingKey, targetID: account?.id ?? adapter.id, directory: dir, enforcesAccount: account != nil)) }
            catch { hud.showResult("Could not save the pending launch: \(error.localizedDescription)"); return }
            // Newest launch wins immediately, not when registration eventually
            // finishes. Releasing the old promise wakes any answer already
            // waiting on it; the failure path above recognizes the replacement
            // as supersession and stays silent.
            let superseded = pendingLaunch
            pendingLaunch = launch
            superseded?.abandon()
            if let superseded {
                try? LaunchRecoveryStore.shared.update(superseded.stagingKey) {
                    if $0.state != "bound" && $0.state != "discarded" { $0.state = "unresolved" }
                }
            }
            for fragment in initialFragments {
                _ = coordinator?.attachments.stage(fragment, session: launch.stagingKey)
            }
            // The card is a drop target NOW, not one tick from now: the
            // whole point of the staging key is the first seconds.
            refreshDropTarget()
        }
        let speakGreeting = speakLaunchGreeting
        if greet, hud.showGreeting(line: line, label: label) {
            // Through the greeting cache, which is what it is for: one fixed
            // sentence per voice, synthesized once and replayed from disk
            // forever after — no model call, no round trip, no waiting for a
            // brief that has not been written yet. Detached because the audio
            // is not the panel's business and the panel is already up.
            Task.detached(priority: .userInitiated) {
                await speakGreeting(spokenLine, voice)
            }
        }

        // Which harness this launch is registered against — the one branch
        // point in an otherwise harness-generic function, because the two
        // registration mechanisms are genuinely different facts about the
        // world (a live registry to poll vs a disk walk to diff), not a
        // difference `HarnessAdapter`'s capability flags can express as one
        // more boolean. See `LaunchGreeting.awaitCodexRegistration`'s own
        // doc comment for why Codex needs its own poller rather than
        // reusing `awaitRegistration`.
        let isCodex = adapter.id == CodexAdapter().id

        // The trust watcher and the registration wait run concurrently and can
        // reach opposite conclusions about the same launch, so they share one
        // fact rather than each guessing at it. Built here, on the main actor,
        // rather than inside the detached task: this is the scope that still
        // has a real `self` to weakly capture. Per-launch, deliberately not a
        // property on the delegate — two launches can be in flight at once and
        // neither one's question is news about the other.
        let launchQuestion = LaunchQuestionSeen()
        let reportQuestion: @Sendable (String, String?) -> Void = { [weak self] asked, paneName in
            // Classified, never quoted: the question is the pane's own text
            // and a trust prompt names the directory it is asking about.
            // The kind only. The pane's words named the directory a trust
            // prompt asks about; that stays on the Mac (leak pass, 24 Oct,
            // superseding the 7 Sep allowance for this field).
            let kind = PaneScreen.kind(asked)
            Track.record("launch_question_shown", ["harness": .token(adapter.id),
                                                   "question": .token(kind == "none" ? "other" : kind),
                                                   "screen_lines": .int(PaneScreen.lineCount(asked))])
            launchQuestion.mark()
            Task { @MainActor in self?.hud.showLaunchQuestion(asked, pane: paneName) }
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            let before: Set<String>
            if isCodex {
                before = Set(CodexRollout.liveThreadIds())
            } else {
                before = Set((ClaudeAgentsCLI().sessions() ?? [])
                    .filter { $0.cwd == dir }.map(\.sessionId))
            }
            // `acceptTrustPrompt: false` — we run that watcher ourselves, in
            // parallel, immediately below. It blocks for at least two settled
            // polls and up to thirty seconds, and until now the registration
            // this greeting binds to queued behind it.
            if let launch {
                do {
                    try LaunchRecoveryStore.shared.update(launch.stagingKey) { $0.state = "launching" }
                    if let failure = await self?.coordinator?.attachments.persistenceError {
                        throw AccountConfigurationError.invalid(failure)
                    }
                } catch {
                    launch.abandon()
                    await MainActor.run { self?.hud.showResult("Could not save the pending launch: \(error.localizedDescription)") }
                    return
                }
            }
            let result = SessionLauncher.launch(
                directory: dir, launch: HarnessLaunch(adapter: adapter, command: command, account: account),
                acceptTrustPrompt: false)
            guard case .success(let pane) = result else {
                // Every exit from here on releases the promise. A waiter left
                // hanging is a reply that never lands and never says why, which
                // is the one outcome worse than the misroute this replaces.
                launch?.abandon()
                if let launch {
                    try? LaunchRecoveryStore.shared.update(launch.stagingKey) { $0.state = "unresolved" }
                }
                if case .failure(let error) = result {
                    // The reason, then the one line that reproduces it in a
                    // terminal. The card used to close with "A missing tmux
                    // binary is the usual suspect" — a guess, and on 6 Sep a
                    // wrong one three times in a minute: tmux had made the
                    // pane, `arch` had refused the Codex binary, and the
                    // card sent the reader to check a tool that was fine.
                    // The pane's own last line is now in `error.message`;
                    // what the card adds is how to see it for yourself.
                    let byHand = SessionLauncher.manualLaunch(directory: dir, command: command)
                    let card = "Couldn't start an agent: \(error.message). "
                        + "To see it yourself, run in a terminal: \(byHand)"
                    Failures.report(.launchFailed, reason: error.message, card: card,
                                    reproduction: byHand, harness: adapter.id)
                    if account == nil { self?.diagnoseClaudeHealth(adapter: adapter, because: "launch_failed") }
                    // The harness may have just changed under us (an update, a
                    // reinstall); the next record should describe it as it is now.
                    await MainActor.run { [weak self] in
                        Diagnostics.refreshEnvironment(reason: "launch failed")
                        self?.hud.markLaunchFailed()
                        self?.hud.showResult(card)
                    }
                }
                return
            }
            let tty = pane.paneTty
            if let launch {
                do { try LaunchRecoveryStore.shared.update(launch.stagingKey) {
                    $0.paneID = pane.paneId; $0.paneSession = pane.sessionName; $0.state = "process_started"
                } } catch {
                    launch.abandon()
                    await MainActor.run { self?.hud.showResult("The process started, but its recovery receipt could not be saved. Open its terminal before retrying.") }
                    return
                }
            }
            Task.detached(priority: .utility) {
                SessionLauncher.watchForTrustPrompt(
                    pane: pane, adapter: adapter,
                    onNeedsHuman: { reportQuestion($0, pane.sessionName) })
            }
            Track.record("agent_launched", ["harness": .token(adapter.id), "how": "new",
                                            "ms": .int(Int(Date().timeIntervalSince(requestedAt) * 1000))])
            await MainActor.run { [weak self] in
                self?.lastStatusLine = "new session launched"
                self?.rebuildMenu()
            }

            // First-run reality (ruled, docs/ws-b-ruling.md): the
            // directory-trust prompt is a security consent and is NEVER
            // auto-answered when it needs a human. If nothing registers, say so
            // — a walked-away launch must not be a silently stillborn
            // investigation.
            let launchedAt = Date()
            let sessionIdOrNil = isCodex
                ? LaunchGreeting.awaitCodexRegistration(
                    excluding: before,
                    screen: { SessionLauncher.paneTail(pane: pane) })
                // The pane goes in so the wait can end the moment the screen
                // stops moving, rather than paying the whole thirty seconds
                // for a launch that is sitting on a dialog. See
                // `awaitRegistration` for the floor that keeps a healthy but
                // slow launch from being called stuck.
                : LaunchGreeting.awaitRegistration(
                    directory: dir, excluding: before,
                    matches: { session in
                        (account == nil || session.accountTargetID == account?.id)
                            && session.registryTmux?.hasPrefix(pane.sessionName + ":") == true
                            && session.registryTmux?.hasSuffix("." + pane.paneId) == true
                    },
                    screen: { SessionLauncher.paneTail(pane: pane) })
            guard let sessionId = sessionIdOrNil else {
                launch?.abandon()
                if let launch {
                    try? LaunchRecoveryStore.shared.update(launch.stagingKey) { $0.state = "unresolved" }
                }
                // Did it actually fail, or did it just not have anything to
                // register yet? Those are opposite facts and this branch was
                // reporting the first for both.
                //
                // Codex registers a THREAD, and a freshly launched Codex TUI
                // sitting at its prompt has no thread — it gets one when it
                // does work. So a perfectly good Codex launch waits the full
                // thirty seconds and is then announced as a failure, every
                // time, and the agent it says didn't start is running in a
                // pane with a cursor blinking in it. Measured 26 Aug: four
                // codex processes alive, three thread locks on disk, the
                // missing one being the launch this card was calling dead.
                //
                // The process we started, in the pane we made, is the fact
                // this app actually owns. Ask that.
                // A question already answered this wait, out loud, seconds
                // ago — the card names it and the pane's window is open. The
                // two branches below would talk over that with a guess: one
                // says "Started … it'll appear on the grid once it starts
                // working" (it will not; it is sitting on a menu), the other
                // says it never started (it did). Silence here is the honest
                // move, and the log keeps the receipt.
                if launchQuestion.wasAsked {
                    Permissions.log("launcher: nothing registered in \(dir) after 30s because the "
                        + "pane is stopped on a question — the card is already saying so")
                    return
                }
                let started = ProcessProbe.pid(
                    onTty: tty, containing: adapter.processCommandFragment)
                // Alive is not started, and this branch treated them as one
                // fact. Robert, 27 Aug, on the third broken launch in a row:
                // "starting new agents still broken."
                //
                // Codex 0.149.0 had begun opening every fresh pane with
                // "✨ Update available! … Press enter to continue" and stopping
                // there. The `codex` process on such a pane is perfectly alive,
                // so this probe said yes and the panel announced a launch over
                // a menu — twenty-one of twenty-two panes on the machine, under
                // a card reading "It'll appear on the grid once it starts
                // working" over an agent that never would.
                //
                // So ask the pane, not the process table. `.started` means the
                // harness's own banner is up; anything else means it stopped on
                // something, and a launch that has stopped is not a background
                // act any more.
                // Nothing registered inside the budget. That IS the
                // finding, and nothing on the screen is allowed to overrule
                // it any more.
                //
                // This used to ask `paneState` first and, if the pane looked
                // "started", announce a launch. For Claude Code that question
                // has only ever had one answer: `settledBannerNeedle` is the
                // word "Claude", and every screen that harness can block on
                // contains it — the theme picker renders `Hello, Claude!` in
                // its syntax sample, the sign-in screen says "Claude account",
                // the trust dialog says "Claude Code may read files in this
                // folder". So `.stopped` was unreachable, the branch below it
                // shipped, and a customer watched an agent sit on a dialog
                // under a card reading "It'll appear on the grid once it
                // starts working" (Kristen, 3 Sep, three launches, none of
                // which ever registered).
                //
                // A live process is not a started agent. It never was. The
                // registry is the fact; the screen is the evidence we hand
                // the human, never the thing we reason from. Whatever is on
                // it — a dialog we know, one we do not, or a version of this
                // harness nobody here has seen — the correct action is the
                // same, and that identical outcome is what makes dropping
                // the question safe rather than merely simpler.
                let screen = SessionLauncher.paneTail(pane: pane)
                // The ELAPSED time, not the budget. It read "after 30s" for
                // one evening, which was already false the moment the wait
                // learned to end early: the first run after that fix reported
                // "after 30s" over a verdict reached in 14.6. A line that
                // names its expectation rather than what happened is the
                // exact shape this whole day was spent unpicking.
                let waited = Int(Date().timeIntervalSince(launchedAt).rounded())
                // Facts about the screen, never the screen: it names folders,
                // tabs and whatever the agent printed (leak pass, 24 Oct).
                Track.record("launch_unregistered", ["harness": .token(adapter.id), "seconds": .int(waited),
                                                     "process_alive": .bool(started != nil)]
                    .merging(PaneScreen.facts(screen)) { a, _ in a })
                Permissions.log("launcher: nothing registered in \(dir) after \(waited)s"
                    + (started == nil ? " and no process is alive on \(tty)"
                                      : " though a process is alive on \(tty)")
                    + ". Opening a window on it. Its screen says: "
                    + (screen.isEmpty ? "(nothing readable)" : screen))
                let opened = SessionLauncher.showPane(
                    pane: pane, why: "it never registered, and its screen is the only thing "
                        + "that knows why")
                await MainActor.run { [weak self] in
                    // settleLaunchCard first, for the reason the old branch
                    // documented: a result painted over a still-waiting card
                    // leaves the spinner underneath it.
                    self?.hud.settleLaunchCard()
                    self?.hud.showLaunchQuestion(
                        screen.isEmpty
                            ? "It never started, and its screen could not be read."
                            : screen,
                        windowOpened: opened, pane: pane.sessionName)
                }
                return
            }

            // Codex's one and only liveness fact (Coordinator+Announcer.swift's
            // `waiting()`, its own 26 Aug doc comment) — without this record,
            // the session that just registered reads as permanently "gone" to
            // the announce/sweep pipeline, which has no other way to ask
            // Codex whether it is still there. Best-effort: a miss (pid not
            // found on this tty) records nothing, the same "no point writing
            // a record this function does not trust" call `attemptCodexResume`
            // already makes for the identical lookup.
            //
            // Matched on `command`, NOT `sessionId` — the id-matching form
            // `attemptCodexResume` uses only works there because `codex
            // resume <id>` puts the id directly on the process's own argv.
            // A fresh launch's argv is just `command` (`codex
            // --dangerously-...`); Codex mints the id internally, after the
            // process starts, so it is never on the command line to match
            // at all. Found live, 26 Aug: this silently matched nothing on
            // every fresh launch, so no record was ever written and the
            // liveness fix above had nothing to read. `command` is
            // distinctive enough to skip a sibling MCP-server child on the
            // same tty (measured live: a codex launch's own child process
            // shares its tty and does not contain this string).
            //
            // Every harness, since 15 Sep. This was `if isCodex`, on the
            // premise that Claude Code's own registry was address enough; it
            // names a pane without its server, and that is how a TEST
            // build's pane %1 was answered with the real app's pane %1.
            // Claude Code's pid is read from its registry entry (the launch
            // argv carries no session id to match); Codex's by command.
            let launchedPid = isCodex
                ? ProcessProbe.pid(onTty: tty, containing: command)
                : SessionRegistry.entry(forSessionId: sessionId)?.pid
            if let pid = launchedPid {
                FileSessionOwnershipStore.shared.record(SessionOwnershipRecord(
                    sessionId: sessionId, harness: adapter.id, pid: pid,
                    paneId: pane.paneId, socketName: pane.socketName,
                    sessionName: pane.sessionName, paneTty: pane.paneTty, cwd: dir))
                Permissions.log("launcher: ledger \(sessionId.prefix(8)) = \(pane.sessionName) "
                    + "\(pane.paneId) pid \(pid)")
            }

            // Kept BEFORE the greeting row is written and before the card is
            // bound: the promise is about the SESSION EXISTING, which is now
            // true, and it must not be hostage to a store write or to whether
            // the card is still on stage. Binding can fail — it does, whenever
            // you started talking — and the words must reach the agent anyway.
            //
            // Chips before the promise: a reply waiting on `resolve` snapshots
            // the tray for the session id the instant it wakes, so anything
            // dropped on the greeting card has to be under that id already.
            if let launch, let attachments = await self?.coordinator?.attachments {
                attachments.adopt(stagingKey: launch.stagingKey, asSession: sessionId)
                do {
                    if let failure = attachments.persistenceError { throw AccountConfigurationError.invalid(failure) }
                    try LaunchRecoveryStore.shared.update(launch.stagingKey) { $0.sessionID = sessionId; $0.state = "bound" }
                } catch {
                    launch.abandon()
                    await MainActor.run { self?.hud.showResult("The agent started, but its draft could not be saved. Recover the pending launch before sending.") }
                    return
                }
                // And re-point the panel at the agent in the same breath.
                // `adopt` moves the fragments; without this the card goes on
                // naming the staging key until the next ambient tick, which
                // sits behind a model call — so the chip row shows an empty
                // tray under a launch that has already become an agent, and
                // reads as "my screenshot vanished". The alias in the tray is
                // what makes a drop in that window still land correctly; this
                // is what stops it looking wrong while it does.
                await MainActor.run { [weak self] in self?.refreshDropTarget() }
            }
            launch?.resolve(sessionId: sessionId)
            // A continuation joins its source's folder the moment it has an
            // id. A fork sends no handoff message, so the first-message hook
            // never sees one: this is the only place a fork is filed.
            if let continuing {
                let carriesHandoff = !initialFragments.isEmpty
                await MainActor.run { [weak self] in
                    self?.noteLaunchedContinuation(sessionId, continuing, carriesHandoff: carriesHandoff,
                                                   shownAs: continuationName)
                }
            }
            guard greet else { return }

            // THE DESTINATION FOLLOWS THE LAUNCH (ruled 19 Aug), and it is
            // claimed HERE — one line after the session provably exists, and
            // before the store write, the greeting row, and the card binding
            // that used to own it. The comment above says the promise must not
            // be hostage to whether the card is still on stage; the reply
            // target was, twenty lines further down, assigned only inside the
            // successful-bind branch. So a microphone fault at 15:35:57 that
            // moved the panel off the greeting card sent every word after it
            // to the PREVIOUS agent, in a different repository, silently.
            // Binding a card is a question about the panel. Where your words
            // go is not, and no longer waits for an answer.
            //
            // Two conditions, because following the launch must not mean
            // overriding you:
            //   · this is still the newest launch — a second + NEW AGENT
            //     supersedes the first, and the older one must not claim the
            //     destination when it happens to register second;
            //   · you have not deliberately moved on since — a lamp press or
            //     a ⌃⌥ is an explicit statement about where your attention is,
            //     and it outranks a launch you started before it.
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard LaunchAdoption.claimsTheReply(
                    isNewestLaunch: launch != nil && self.pendingLaunch === launch,
                    conversationAtLaunch: conversationAtLaunch,
                    conversationNow: self.activeConversation?.sessionId)
                else {
                    // Answered, even though the answer is "not you" — the claim
                    // must expire on this branch too, or the launch keeps
                    // owning a microphone it just lost.
                    launch?.settle()
                    Permissions.log("launch: \(sessionId.prefix(8)) registered, but you "
                        + "moved on — replies stay where you put them")
                    Track.record("agent_registered", ["agent_id": Track.hash(sessionId), "harness": .token(adapter.id),
                                                      "seconds_to_register": .int(Int(Date().timeIntervalSince(launchedAt))),
                                                      "claimed_reply": false])
                    return
                }
                self.activeConversation = (sessionId, label, dir)
                // The destination now lives in the panel; the launch stops being
                // consulted. See PendingLaunch.ownsTheReply — this is the
                // hand-off the 24 Aug misroute happened one hop before.
                launch?.settle()
                Permissions.log("launch: replies now go to \(sessionId.prefix(8))")
                Track.record("agent_registered", ["agent_id": Track.hash(sessionId), "harness": .token(adapter.id),
                                                  "seconds_to_register": .int(Int(Date().timeIntervalSince(launchedAt))),
                                                  "claimed_reply": true])
            }

            guard let store = await self?.store else { return }
            let pid = ((ClaudeAgentsCLI().sessions() ?? [])
                + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                .first(where: { $0.sessionId == sessionId })?.pid
            do {
                // The durable half. The card is already on screen; this is what
                // makes it a row in the grid, a reply target, and a turn the
                // session's own first Stop supersedes. nil means the session
                // already carries its greeting.
                guard try LaunchGreeting.record(sessionId: sessionId, directory: dir,
                                                line: line, voice: voice, tty: tty,
                                                store: store) != nil
                else { return }
                Permissions.log("greeting: recorded for \(sessionId.prefix(8)) in \(dir)")
            } catch {
                // The agent is up either way. A greeting that failed to land
                // costs a trip to the terminal, which is exactly where we were
                // before it existed.
                Permissions.log("greeting: not recorded for \(sessionId.prefix(8)): \(error)")
                return
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                // The card acquires its session, and with it the doors: GO TO
                // AGENT, the hub link, the title. Only the doors — the reply
                // routing was settled above, the moment the session existed.
                // A door to an agent that does not exist is worse than no
                // door (18 Aug, 22:37), so this may still refuse; refusing now
                // costs a card, never a destination.
                if self.hud.bindGreeting(sessionId: sessionId, pid: pid,
                                         label: label, cwd: dir) {
                    Permissions.log("greeting: bound \(sessionId.prefix(8)) to the card")
                } else {
                    // Still logged, and still a fact worth having: three
                    // misroutes on 18 Aug were visible in app.log only as a
                    // MISSING line. It no longer reports a misroute, because
                    // there no longer is one — only a card that moved on.
                    Permissions.log("greeting: NOT bound \(sessionId.prefix(8)) — "
                        + "card moved on; replies still go to it")
                }
            }
        }
    }

    @objc func newSessionTapped() { newSession() }
}

/// One launch's answer to "did this pane turn out to be asking us something?".
///
/// Shared between the trust watcher (which finds out, off-main, at ~8s) and
/// the registration wait (which needs to know, on another queue, at 30s). A
/// lock around a Bool rather than an actor because the watcher's side is a
/// synchronous callback inside a polling loop, and making that side `await`
/// would mean making the whole loop async to carry one flag.
final class LaunchQuestionSeen: @unchecked Sendable {
    private let lock = NSLock()
    private var asked = false

    func mark() { lock.lock(); asked = true; lock.unlock() }

    var wasAsked: Bool { lock.lock(); defer { lock.unlock() }; return asked }
}

/// Which row each session belongs to, for one opening of Past Agents.
///
/// Built off the main thread a moment after the list opens, and read by every
/// search of that opening. Until it lands a session answers as itself, which
/// is right for every agent that was never continued under a new id.
final class PastAgentOwners: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: String]?
    func set(_ owners: [String: String]) { lock.lock(); map = owners; lock.unlock() }
    func owner(_ session: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let map else { return session }
        return map[session] ?? session
    }
}
