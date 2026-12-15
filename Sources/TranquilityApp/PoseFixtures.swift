import Foundation
import AppKit
import TranquilityCore

/// The pose driver: `pose(_:)` (the fixture switch `--pose <name>`,
/// main.swift, calls in place of the normal launch tail — renders exactly
/// ONE state with representative data and holds it, no timers advancing,
/// so a screenshot harness can photograph each face) and `poseSnapshot()`
/// (the posed panel's own view hierarchy rendered to PNG bytes, needing
/// no Screen Recording grant). Split out of `StatusHUD.swift` 23 Aug
/// (App-lane P4) — see `SelfTestDriver.swift`'s own doc comment for why
/// this is a straight `extension StatusHUD`, not a `TestSurface` rewrite.
extension StatusHUD {

    /// Render exactly ONE state with representative data and hold it — no timers
    /// advancing state, no repaints. `--pose <name>` (main.swift) calls this in
    /// place of the normal launch tail, so a screenshot harness can photograph
    /// each face without racing intake, hotkeys, or the clock.
    ///
    /// Same driving idea as `selfTest()`: every pose goes through the exact show*
    /// entry point production uses, then the state-advancing machinery (meter,
    /// elapsed ticker, countdown, auto-hide) is frozen and the mid-flight facts a
    /// still photograph needs (highlight position, elapsed label, countdown
    /// fraction) are patched on. Data follows the product's own grammar: two-word
    /// callsigns (Callsign.swift), composed 3–6-word topics, ≤19-word spoken
    /// summaries ending in a question.
    func pose(_ name: String) -> Bool {
        let callsign = "promotions copy"
        let spoken = "Promotions copy. Hero image binding is fixed across the "
            + "stack, and every composed variant passes validation. Rerun the "
            + "backfill now?"
        // The depth-1 rationale, in the brief's own composition: "We propose X
        // because Y. The risk is Z." — ~40 words, no callsign prefix (ruled).
        let rationale = "We propose rerunning the hero backfill only for emails "
            + "shipped after the edge-fade fix, because earlier sends composed "
            + "against the old header and would double-fade. The risk is a brand "
            + "whose header changed since; the backfill logs every skipped send "
            + "for review."

        func adopt() {
            adoptTarget(sessionId: "pose", pid: nil, label: callsign,
                        cwd: NSHomeDirectory() + "/Projects/kopi/promotions")
        }
        func announce(project: String,
                      spoken text: String, highlightFraction: Double,
                      placard: String? = nil,
                      cwd: String = NSHomeDirectory() + "/Projects/kopi/promotions") {
            let sanitized = SpokenTextSanitizer().sanitize(text)
            showAnnouncement(spoken: sanitized,
                             sessionId: "pose", pid: 1, project: project, cwd: cwd,
                             placard: placard)
            highlight(upTo: Int(Double(sanitized.text.count) * highlightFraction))
        }
        // A mid-level frozen waveform: speech-shaped, never pinned at full.
        func seedMeter() {
            for i in 0..<80 { meter.push(CGFloat(0.18 + 0.42 * abs(sin(Double(i) / 3.2)))) }
        }

        switch name {
        // The display/speech split, in the case that motivated it: a findings
        // line whose whole content is column names. The voice says "a variable"
        // once; the card must show all four, and the highlight must be sitting
        // at the END of the name whose stand-in is mid-utterance — not part-way
        // through it, and not still behind it. Verbatim prose before the names
        // is character-identical in both forms, so the cursor there is exact.
        case "redacted":
            let findings = SpokenTextSanitizer().sanitize(  // house-copy:exempt — a fixture, fed to the sanitizer
                "Transcription succeeded; dispatch was queued behind the running "
                + "turn and never landed. The utterances table already carries "
                + "audioPath, audioBytes, transcriptText and dispatchAttempts "
                + "— no migration needed.")
            _ = showAnnouncement(
                spoken: findings,
                sessionId: "pose", pid: 1, project: callsign,
                cwd: NSHomeDirectory() + "/Projects/tranquility-base",
                placard: "\(StateLegend.Glyph.speaking) "
                    + SpokenComposition.RungKind.findings.rawValue)
            // Three characters into the spoken stand-in — far enough that the
            // name it replaces must be fully lit.
            let stand = findings.text.range(of: "a variable")
            let cursor = stand.map { findings.text.distance(from: findings.text.startIndex,
                                                            to: $0.lowerBound) + 3 }
            highlight(upTo: cursor ?? findings.text.count / 2)

        // The other half of the split: a brief long enough that the clamp drops
        // its tail. Held at the END of the spoken text, so everything the voice
        // said is lit and everything it will never say is not — the open
        // question being whether "never spoken" and "not yet spoken" should
        // really look the same.
        case "redacted-long":
            let long = SpokenTextSanitizer().sanitize(
                "Transcription succeeded; dispatch was queued behind the running "
                + "turn and never landed. The utterances table already carries "
                + "audioPath, audioBytes, transcriptText and dispatchAttempts, so "
                + "no migration is needed for the retry work. The sweep turned up "
                + "six defects: two are ordering bugs in the announce path, three "
                + "are stale rows the reconciliation never retired, and the last "
                + "is a race between the intake timer and the boot sweep that only "
                + "reproduces on a cold start. None of them explain the dropped "
                + "dispatch, which the logs now attribute to the running-turn "
                + "guard rather than to transport. The audio itself was recovered "
                + "intact and replayed cleanly.")
            _ = showAnnouncement(
                spoken: long,
                sessionId: "pose", pid: 1, project: callsign,
                cwd: NSHomeDirectory() + "/Projects/tranquility-base",
                placard: "\(StateLegend.Glyph.speaking) "
                    + SpokenComposition.RungKind.findings.rawValue)
            highlight(upTo: long.text.count)

        case "setup":
            // The settings pane a human actually looks at, so `--pose-shot`
            // can look at it too. Added 30 Aug after shipping a SETUP tab
            // whose doors were off the right edge of a 352pt panel, twice.
            // The photographer already existed; this pane was simply not
            // posable, so nobody could have caught it without opening the app.
            showSetupSettings()

        case "folders", "folders-collapsed", "folders-drag", "folders-undo", "folders-activity", "folders-activity-drop":
            poseFolders(name)

        case "agent-rename-refresh":
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("tb-rename-pose-\(UUID().uuidString)")
            projects = ProjectStore(url: scratch.appendingPathComponent("projects.json"))
            agentNames = AgentNameStore(url: scratch.appendingPathComponent("names.json"))
            onAgentRenamed = nil
            showIdle(rows: [.init(id: "rename-pose", name: "Agent rename repair", aux: "preview",
                                 lamp: .ready, hasRecordedTurn: true)])
            beginAgentRename("rename-pose")
            let editor = gridRowView(for: "rename-pose")?.editorForTesting?.currentEditor() as? NSTextView
            editor?.string = "Keep typing through refreshes"
            editor?.setSelectedRange(NSRange(location: 5, length: 6))
            rowsHeldSince = Date().addingTimeInterval(-180)
            showIdle(rows: face.sessionRows, because: "rename snapshot refresh")

        case "grid":
            showIdle(rows: [
                .init(id: "s1", name: "Validate hero image binding",
                      aux: "a8323d60", lamp: .ready),
                .init(id: "s2", name: "Render pose driver states",
                      aux: "a8323d60", lamp: .ready),
                .init(id: "s3", name: "Cite featured report in daily thread",
                      aux: "9ca8815c", lamp: .running),
                .init(id: "s4", name: "Green the hybrid retrieval eval",
                      aux: "9ca8815c", lamp: .running),
                .init(id: "s5", name: "Ship Track A provenance fix",
                      aux: "6bfb2087", lamp: .running),
                .init(id: "s6", name: "Stage footer flag migration",
                      aux: "0f2ea0d4", lamp: .running),
                .init(id: "s7", name: "Ship Shopify-only filter",
                      aux: "148bb467", lamp: .running),
                .init(id: "s8", name: "Draft personality prompt criteria",
                      aux: "d882f184", lamp: .running),
            ])

        // The grid with a row lit, because a hover is a face too and it was
        // the one state nobody could photograph. Every other treatment on this
        // panel has been decided by looking at a picture of it; this one was
        // decided twice by argument, which is how it took three passes.
        case "grid-hover":
            _ = pose("grid")
            panel?.contentView?.layoutSubtreeIfNeeded()
            shownGridRowViews
                .dropFirst(2).first?
                .setHovered(true)

        // The read state, both halves on one stage: two unread rows against
        // two opened ones, same lamp, so the only difference on screen is the
        // one being claimed. Weight-only failed exactly here — it looked like
        // four identical rows — and a pose is the cheapest way to be told so
        // before shipping rather than after.
        case "read-state":
            showIdle(rows: [
                .init(id: "u0", name: "Unread, full ink, solid lamp",
                      aux: "unread", lamp: .ready, read: .unread),
                .init(id: "o0", name: "Opened, resting ink, hollow",
                      aux: "opened", lamp: .ready, read: .opened),
                .init(id: "w0", name: "Working, unread",
                      aux: "working", lamp: .working, read: .unread),
                .init(id: "w1", name: "Working, opened",
                      aux: "working", lamp: .working, read: .opened),
                .init(id: "i0", name: "Idle, alive, asking nothing",
                      aux: "idle", lamp: .running, read: .none),
                .init(id: "d0", name: "Lamp off, below the lamps that are on",
                      aux: "closed", lamp: .running, read: .none, switchedOff: true),
            ])
            return true

        case "read-state-old":
            showIdle(rows: [
                .init(id: "u1", name: "Validate hero image binding",
                      aux: "a8323d60", lamp: .ready, read: .unread),
                .init(id: "u2", name: "Render pose driver states",
                      aux: "9ca8815c", lamp: .ready, read: .unread),
                .init(id: "o1", name: "Ship Track A provenance fix",
                      aux: "6bfb2087", lamp: .ready, read: .opened),
                .init(id: "o2", name: "Stage footer flag migration",
                      aux: "0f2ea0d4", lamp: .ready, read: .opened),
            ])

        case "empty":
            showIdle(rows: [])

        // The card + NEW AGENT paints before a session exists to hang it on
        // (`showGreeting`'s own doc comment), now carrying the "Starting
        // agent..." pill (26 Aug) so this state stops looking identical to a
        // bound, ready agent's card. Held still here the same way "waiting"
        // holds the shimmer still: normally five to nine seconds, otherwise
        // unobservable long enough to actually look at.
        case "greeting":
            _ = showGreeting(line: "What would you like to work on?", label: "Projects")

        // The card a continuation opens on: the clone's own name, and the
        // agent it continues.
        case "greeting-continuation":
            _ = showGreeting(
                line: LaunchGreeting.continuationLine(sourceName: "Mirai button colour"),
                label: AgentNamer.fallback(sourceName: "Mirai button colour",
                                           taken: ["Mirai button colour"]))

        case "preparing":
            _ = showPreparing()

        case "speaking":
            announce(project: callsign,
                     spoken: spoken, highlightFraction: 0.6)

        // Hands-free, 27 Sep. Two poses because the mode has two speakers and
        // the whole complaint was that only one of them got a card.
        //
        // The orb is on the grid in `grid` already; what could not be looked at
        // before is the orb ABOVE a card, which is the arrangement Robert asked
        // for — "basically a modification of the card UI that has the Orb at the
        // top" — and the arrangement PR 638 did not produce.
        case "handsfree-agent":
            setManager(on: true)
            setManagerState(StatusHUD.orbState,
                            line: "promotions copy · the agent is speaking",
                            mood: "speaking")
            announce(project: callsign, spoken: spoken, highlightFraction: 0.55)

        // The manager's own voice. No session, so no doors: the card carries the
        // words and nothing that would be a door to nowhere.
        case "handsfree-manager":
            setManager(on: true)
            setManagerState(StatusHUD.orbState,
                            line: "promotions copy · speaking", mood: "speaking")
            let line = "Inviting promotions copy to speak. It has one question "
                + "waiting about the hero backfill."
            _ = showManagerLine(line)
            highlight(upTo: Int(Double(line.count) * 0.45))

        // The card up, the audio not here yet — the state the shimmer exists
        // for, held still so it can actually be looked at. It is otherwise
        // almost unobservable by design: the clip is normally prefetched, so
        // playback starts before the 400ms arm and no frame is ever drawn.
        case "waiting":
            announce(project: callsign,
                     spoken: spoken, highlightFraction: 0)

        case "depth1":
            // Exactly the ⌃⌃ path: the same announcement card, the rationale as
            // the spoken text, karaoke highlight and all — with the rung-naming
            // pill main.swift sends ("◀ WHY", the ladder's own convention).
            announce(project: callsign,
                     spoken: rationale, highlightFraction: 0.4,
                     placard: "\(StateLegend.Glyph.speaking) "
                        + SpokenComposition.RungKind.why.rawValue)

        case "arming":
            // Instant-arm: the grayed listening pill, meter flat by design —
            // nothing seeds it; the resting floor IS the arming look.
            adopt()
            showArming(target: callsign)

        case "listening":
            adopt()
            showListening(level: { 0.35 })
            seedMeter()

        case "transcribing":
            adopt()
            showTranscribing("Transcribing your reply…", onCancel: {}, onRetry: {})
            stateLabel.stringValue = StateLegend.row(for: .workingFor(seconds: 3)).stateText

        case "transcribing-slow":
            adopt()
            showTranscribing("Transcribing your reply…", onCancel: {}, onRetry: {})
            stateLabel.stringValue = StateLegend.row(for: .workingFor(seconds: 25)).stateText
            cancelTranscriptionButton.isHidden = false
            retryTranscriptionButton.isHidden = false
            updateActionRowVisibility()
            note(StateLegend.slowTranscriptionNote)

        case "receipt-card":
            // The receipt over a CARD, not the grid — the state a real send
            // actually resolves under when ⌃⌃ or an announcement is on stage.
            _ = pose("speaking")
            panel?.orderFrontRegardless()
            showReceipt(.sent)
            receiptFade?.cancel(); receiptFade = nil
            return true

        case "tray-folder":
            // A folder dropped on a card (ruled 26 Sep, "it should paste the
            // path, not the directory name"): its chip is the whole path with
            // the trailing slash, next to a file chip that is still its name,
            // so the two rules can be looked at together.
            _ = pose("speaking")
            replyTargetForDrop = { (sessionId: "pose", label: callsign) }
            stagedFragments = { _ in [
                AttachmentTray.quotedDirectory(NSHomeDirectory() + "/Documents/747 el camino"),
                AttachmentTray.quoted(NSHomeDirectory() + "/Desktop/kitchen.png"),
            ] }
            render()
            return true

        case "receipt-sent", "receipt-sending":
            // The send receipt over the grid it lands on — the ordinary case,
            // since a send resolves after the panel has returned home. The
            // panel is ordered front first because showReceipt refuses a
            // hidden panel (a send is not a summons).
            _ = pose("grid")
            panel?.orderFrontRegardless()
            showReceipt(name == "receipt-sent" ? .sent : .sending("home summarizer"))
            // Pin it for the photograph, the same way the readback pose
            // freezes its countdown: a pose is a still, and an outcome that
            // fades on its own timer cannot be photographed reliably.
            receiptFade?.cancel()
            receiptFade = nil
            return true

        case "readback":
            adopt()
            showPendingSend(
                text: "Ship the Shopify-only filter and rerun the poller",
                label: callsign, seconds: 8, send: {}, cancel: { _ in })
            // Frozen mid-window: 40% elapsed. The freeze below kills the timer;
            // this pins the bar's fill so the photograph shows a real mid-state.
            panel?.contentView?.layoutSubtreeIfNeeded()
            countdownBar.freeze(fraction: 0.4)

        case "recent-audio":
            showRecentAudio(events: [
                .init(id: "e1", timeLabel: "Aug 13 07:05", durationLabel: "39s",
                      transcript: "I'm not sure I fully understand, but please recommend "
                          + "what the specific course of action should be.",
                      playing: true),
                .init(id: "e2", timeLabel: "Aug 12 20:52", durationLabel: "27m14s",
                      transcript: nil),
                .init(id: "e3", timeLabel: "Aug 12 14:26", durationLabel: "2s",
                      transcript: "Okay, proceed."),
                .init(id: "e4", timeLabel: "Aug 12 14:09", durationLabel: "1m36s",
                      transcript: "So, something else that I basically want to see is, "
                          + "for Mirai, for every major decision.", retrying: true),
            ], note: "Captures over a second, newest first.")

        case "needsyou":
            adopt()
            showResult("Couldn't reach promotions copy. Copied your words to the clipboard.")

        case "no-audio":
            // The third tier. No adopted target on purpose: the fault is the
            // machine's, so no agent's name goes at the top of it. The device is
            // the one this machine would actually bind — a pose photographs the
            // real condition, the same way the grid poses real callsigns.
            showDeviceFault(StateLegend.noAudioMessage(device: AudioInputDevice.resolve()))

        case "notice":
            // What the silence gate looks like now (ruled 08 Aug): the grid you
            // were already on, one amber line in the strip where AGENTS sits,
            // and no card at all. Pinned — the notice's own clock would clear it
            // out from under the photograph.
            _ = pose("grid")
            flashNotice(StateLegend.noWordsNotice)
            noticeExpiry?.cancel()
            noticeExpiry = nil
            return true

        // The credits line on the grid, the second writer of that strip. It
        // painted under the collapse chevron on 22 Sep because nothing could
        // photograph it.
        case "grid-credits":
            _ = pose("grid")
            setCreditStanding("Add credits")
            return true

        // Offline, its own state since 22 Sep: grey, no door, nothing amber.
        case "grid-offline":
            _ = pose("grid")
            setOffline(true)
            return true

        case "collapsed":
            setCollapsed(true)
            showIdle(rows: [
                .init(id: "a", name: "promotions copy", aux: "a8323d60", lamp: .ready),
                .init(id: "b", name: "tranquility base", aux: "6bfb2087", lamp: .working),
                .init(id: "c", name: "bookmarks", aux: "bookmarks", lamp: .fault),
            ])
            return true

        case "collapsed-quick-arm":
            // The in-between state Robert photographed on 15 Sep at 19:19: the
            // strip's lamps and plate centred on a panel the width of the
            // grid. Collapsed and settled, then an arm that reverts before the
            // expanded frame's animator has ticked — ⌥ and a key 34ms apart
            // in the events. Posed rather than only drilled because this is
            // the one that had to be SEEN to be believed: `--pose-shot
            // collapsed-quick-arm` on the 19 Sep build before the fix
            // reproduces the screenshot pixel for pixel. The frames are
            // logged so the pose is also a measurement.
            _ = pose("collapsed")
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            showArming(target: nil)
            revertArming(because: "pose: quick arm")
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            Permissions.log("pose: collapsed-quick-arm settled "
                + (panel.map { NSStringFromRect($0.frame) } ?? "-")
                + " stripOnScreen=\(collapsedIsOnScreen)")
            return true

        case "receipt":
            // The dictation receipt (ui-pass-7, ruling 5). No adopted target:
            // dictation is exactly the path with no agent, so the Delivered
            // pill and the body carry the whole story.
            showDictationReceipt("Copied to clipboard: \u{201C}Ship the "
                + "Shopify-only filter and rerun the poller\u{201D}")

        case "settings":
            // Representative of what the pane actually holds now: paid and free
            // interleaved, size rather than tier in the right column, and a voice that
            // is NOT installed. The old pose was four ElevenLabs voices, so it could
            // not have shown any of the faults in the free-voice work — a pose that
            // cannot fail is not evidence.
            //
            // The ids are REAL SHAPES, not placeholders. The sections are split on
            // `com.apple.` — the same test the routing uses — so a fixture with
            // "sys1" in it would draw every voice under the ElevenLabs legend and
            // still look fine. That is the pose-that-cannot-fail this comment
            // already warns about, one layer down: the fault moved from the
            // right-hand column to the id.
            showSettings(
                voices: [Voice(id: "XrExE9yKIg1WjnnlVkGX", name: "Archer",
                               category: "professional"),
                         Voice(id: "com.apple.voice.premium.en-US.Ava",
                               name: "Ava (Premium)", category: "479 MB"),
                         Voice(id: "com.apple.speech.synthesis.voice.Alex",
                               name: "Alex", category: "885 MB"),
                         Voice(id: "EGxJIQ5TF187oclOp8aT", name: "My Clone",
                               category: "cloned"),
                         Voice(id: "com.apple.voice.enhanced.en-US.Allison",
                               name: "Allison (Enhanced)", category: "99 MB"),
                         Voice(id: SystemVoiceCatalog.downloadPrefix + "Susan",
                               name: "Susan", category: "132 MB")],
                roster: ["XrExE9yKIg1WjnnlVkGX", "com.apple.voice.premium.en-US.Ava"],
                note: "Every agent gets a voice from each list. ElevenLabs speaks; "
                    + "the system voice is its fallback.",
                tab: .voices)

        case "agents-settings":
            // The default-launcher work (25 Aug): the harness picker above
            // LAUNCH/DIRECTORY, showing whichever is default with its ★.
            showAgentSettings()

        default:
            return false
        }

        // Freeze: a pose is a photograph, not a running instrument. Everything
        // that would advance the picture dies here; the pixels it already
        // painted stay. (The countdown's own pixels were re-set above.)
        meterTimer?.invalidate(); meterTimer = nil
        transcribingTimer?.invalidate(); transcribingTimer = nil
        countdownTimer?.invalidate(); countdownTimer = nil
        pendingSendTimerToken = nil

        // The capture harness reads this one line: the panel frame in AppKit's
        // bottom-left origin, the full screen frame to convert with, and the
        // window number (the CGWindowID `screencapture -l` takes — window-id
        // capture is immune to overlays that pollute a region capture).
        Permissions.log("pose: \(name) frame=\(panel?.frame ?? .zero) "
                        + "screenFrame=\(NSScreen.main?.frame ?? .zero) "
                        + "window=\(panel?.windowNumber ?? -1)")
        return true
    }

    /// The posed panel, rendered from its own view hierarchy — the capture
    /// path that needs no Screen Recording grant and no awake display
    /// (screencapture returned solid black against a sleeping panel lid,
    /// 13 Aug, which is how this came to exist). PNG bytes, or nil when no
    /// panel is up.
    func poseSnapshot() -> Data? {
        // The panel's own surface, not the window's content view. The content
        // view is a glass effect view on macOS 26, and a glass view caches as
        // an empty white sheet: every picture this took was blank from the
        // day the glass landed (measured 30 Nov 2026, on `grid` and on the
        // live grid alike). The surface holds every word and lamp. It is
        // clear, because the glass is what sits behind it, so for the length
        // of the picture it wears the dark the glass is held at.
        guard let view = surfaceView ?? panel?.contentView else { return nil }
        panel?.contentView?.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        let clear = view.layer?.backgroundColor
        view.layer?.backgroundColor = NSColor(white: 0.09, alpha: 1).cgColor
        view.cacheDisplay(in: view.bounds, to: rep)
        view.layer?.backgroundColor = clear
        return rep.representation(using: .png, properties: [:])
    }
}
