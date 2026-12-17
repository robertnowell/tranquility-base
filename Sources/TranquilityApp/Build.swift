import AppKit
import TranquilityCore

/// The panel's one-time view construction: `ConsolePanel` (the borderless,
/// non-activating `NSPanel` subclass) and `build()`, the single largest
/// function in the app before this split — every subview StatusHUD ever
/// shows is instantiated and constrained here, once, at first paint.
/// Split out of `StatusHUD.swift` 24 Aug (App-lane P5).
extension StatusHUD {
    /// The console panel.
    ///
    /// `.nonactivatingPanel` + `.borderless` means it never becomes key, which
    /// is the entire point everywhere except one place: it must never steal a
    /// keystroke while you are typing in another app. That is also why the
    /// filter field on the list face could not be clicked into — a text field
    /// in a window that cannot become key has nowhere to put first responder,
    /// so the click landed on nothing and the caret never appeared.
    ///
    /// So key status is a state, not a property: the panel accepts it only
    /// while a face has actually asked for typing. Everything else stays
    /// exactly as unstealable as it was.
    final class ConsolePanel: NSPanel {
        var acceptsKey = false
        /// Card paste (ruled 7 Sep): the keyboard was borrowed for exactly one
        /// key. True only between a press on the card and whatever ends it.
        var pasteArmed = false
        /// Whether the typed line is taking keys right now. Asked, not
        /// inferred from the responder chain: the first cut inferred it and
        /// was wrong on every keystroke ("you lose the focus on every
        /// keystroke", 15 Sep), because the field editor's identity is not
        /// the panel's to know.
        var typedLineIsEditing: (() -> Bool)?
        var onPasteRequested: (() -> Void)?
        /// Give the typed line the keyboard, right now, and say whether it
        /// took. Called for a key that would otherwise be thrown away: if the
        /// line takes the keys, the key is delivered into it instead of lost.
        var focusTypedLine: (() -> Bool)?
        /// The keyboard left while armed: another window took key, or a key
        /// that was not Command-V arrived. The panel releases through this.
        var onPasteReleased: (() -> Void)?
        override var canBecomeKey: Bool { acceptsKey }
        override var canBecomeMain: Bool { false }

        /// Would this key put a character into a text field?
        ///
        /// The test is the character itself, not a list of keycodes: a keycode
        /// list is a layout assumption, and this has to be true for somebody
        /// typing in any language. A control character is not typing — Return,
        /// Escape, Tab, the arrows and the function keys all arrive with
        /// characters in the Unicode private-use or control ranges, and none of
        /// them is somebody composing a message.
        static func wouldType(_ event: NSEvent) -> Bool {
            let held = event.modifierFlags.intersection([.command, .control])
            guard held.isEmpty else { return false }      // somebody else's shortcut
            guard let chars = event.charactersIgnoringModifiers, !chars.isEmpty else { return false }
            return chars.unicodeScalars.allSatisfy { scalar in
                // Printable, and outside the private-use block AppKit uses for
                // arrows, function keys, page up and the rest.
                !CharacterSet.controlCharacters.contains(scalar)
                    && !(0xF700...0xF8FF).contains(scalar.value)
            }
        }

        /// AppKit's own release. Clicking any other window makes it key and
        /// lands here: no event tap, no timer, no "did they click away" guess.
        override func resignKey() {
            super.resignKey()
            if pasteArmed {
                Permissions.log("paste: window resigned key (first responder \(String(describing: type(of: firstResponder))))")
                onPasteReleased?()
            }
        }

        /// The Edit menu's Paste, when the responder chain reaches the window
        /// because nothing narrower is first responder.
        @objc func paste(_ sender: Any?) {
            if pasteArmed { onPasteRequested?() }
        }

        /// Every key while armed, ahead of any first responder: Command-V
        /// pastes; anything else releases and is dropped, because a key meant
        /// for another window has nowhere to be forwarded. One lost key is
        /// the whole cost of an armed card, and the ring said so.
        override func sendEvent(_ event: NSEvent) {
            if pasteArmed, event.type == .keyDown {
                let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
                if held == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
                    onPasteRequested?()
                    return
                }
                // The typed line (ruled 15 Sep): while it is editing, keys
                // are words for it, and Return and Escape are its own. Only
                // a key with no editor to land in releases the card, as
                // every stray key did before.
                if typedLineIsEditing?() == true {
                    super.sendEvent(event)
                    return
                }
                // A key that would type something opens the typed line and
                // lands in it, instead of being thrown away (29 Sep).
                //
                // "we cannot ever fucking lose user input ever ever ever." The
                // panel used to drop this key, and the reasoning was sound as
                // far as it went: a key arriving with nothing focused was meant
                // for another window and there is nowhere to forward it. But
                // that is only true of a key the card has no use for. A
                // PRINTABLE key, on an armed card, in front of a line whose
                // whole purpose is to take typing, is not ambiguous -- somebody
                // is typing a message.
                //
                // So it is offered to the typed line first. If the line takes
                // the keyboard the event is delivered into it and nothing is
                // lost; if it refuses, we fall through and record the loss as
                // before. Only printable keys, and never with Command or
                // Control held: those are somebody else's shortcuts, and a
                // stray ⌘Q must not open an editor.
                //
                // Return and Escape are excluded on purpose. Return means send,
                // and a Return that opened an empty editor and submitted it
                // would invent a message nobody typed.
                if Self.wouldType(event), focusTypedLine?() == true {
                    Permissions.log("paste: key \(event.characters?.debugDescription ?? "?") "
                        + "arrived with no editor; gave the typed line the keys and delivered it")
                    super.sendEvent(event)
                    return
                }
                // Nothing took it. It was meant for a window that is not this
                // one and there is nowhere to forward it -- but it is NOT
                // dropped silently any more (29 Sep).
                //
                // Robert, after a typed message never reached its agent: "we
                // cannot ever fucking lose user input ever ever ever... i can't
                // believe fucking user input was lost even from our fucking
                // logs". He is right on both counts. This logged a KEYCODE --
                // `paste: key 11` -- so even the record could not say what the
                // character was, and the store never saw it because nothing
                // reaches the store until a send is submitted. Two keystrokes
                // went this way on 29 Sep and neither can be recovered.
                //
                // So the character is written down, verbatim, before it goes.
                // This does not make the key arrive; it makes the loss legible
                // and recoverable, which is the part that was missing.
                DroppedInput.record(event.characters, keyCode: event.keyCode,
                                    responder: String(describing: type(of: firstResponder)))
                onPasteReleased?()
                return
            }
            super.sendEvent(event)
        }
    }

    func build() -> ConsolePanel {
        let panel = ConsolePanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 150),
            // .nonactivatingPanel is the key flag: the panel can show without the app
            // becoming frontmost, so it never steals a keystroke mid-sentence.
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        // NSWindow defaults isReleasedWhenClosed to true, which predates ARC: closing
        // the window performs a manual release while `panel` still holds a strong
        // reference. The result is an over-release, and the panel's content — the
        // buttons among it — becomes freed memory that AppKit still hands mouse
        // events to. Clicking Reply then crashed inside the executor check on a
        // garbage object pointer, taking the window with it.
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        // The panel declares the appearance it actually DRAWS, so AppKit's own
        // chrome — bezels, scrollers, menus, and the text-selection band — is
        // drawn for this surface rather than for the system's.
        //
        // This was pinned to `.aqua` when the console was light putty, with a
        // comment whose logic now argues the other way: "a dark-mode bezel on
        // light putty looks like a hole". The console went dark on 09 Aug
        // (docs/rulings/ruling-the-console-goes-dark.md) and the pin did not follow, so
        // every AppKit-drawn thing on the panel has been dressed for a light
        // ground on a dark one ever since. Measured 18 Aug on the one that
        // shows: an inactive text selection painted #DCDCDC under `ink`, which
        // is 1.23:1 — the least readable thing the panel has ever drawn, and
        // below every floor in the palette. Under `.darkAqua` the same band is
        // #464646 under white at 9.44:1.
        panel.appearance = NSAppearance(named: .darkAqua)
        // Card paste: the panel reports the two things that end an armed
        // card, and asks for the paste itself; the HUD owns what they mean.
        panel.onPasteRequested = { [weak self] in
            MainActor.assumeIsolated { self?.pasteIntoTray() }
        }
        panel.onPasteReleased = { [weak self] in
            MainActor.assumeIsolated { self?.releasePaste(because: "keyboard left", repaint: true) }
        }

        // Opaque light console surface, panel-wide (ruled — the blur is dead: an
        // instrument guarantees its own contrast, a blur borrowed the desktop's).
        // Same corner radius, shadow, and non-activating behavior as before.
        // A drag destination rather than a plain view: the whole surface takes
        // files (ruled 15 Aug). Dragging needs no key status, so the panel is
        // exactly as non-activating as it ever was.
        let background = DropSurfaceView(frame: panel.contentView!.bounds)
        background.registerForDraggedTypes(DropSurfaceView.acceptedTypes)
        background.canAccept = { [weak self] in self?.replyTargetForDrop?()?.label }
        background.onDragTargetChanged = { [weak self] target in
            guard let self else { return }
            if let target { dropOverlay.show(target: target) }
            else { dropOverlay.isHidden = true }
        }
        // A press the surface's controls did not claim arms card paste.
        background.onPress = { [weak self] in self?.armPaste(via: "surface") }
        background.onDrop = { [weak self] items in
            guard let self, let accepted = onItemsStaged?(items, .drop) else { return false }
            // Repaint on the way out: the chips the drop just created are a
            // render-time read of Core's tray, so the surface only has to say
            // "something changed".
            if accepted { render() }
            return accepted
        }
        background.autoresizingMask = [.width, .height]
        background.wantsLayer = true
        // REGULAR LIQUID GLASS (Robert, 1 Oct 2026: "let's start with regular
        // glass"). This reverses 06 Aug's "the blur is dead": the opaque olive
        // console read as a beige box, and regular glass, unlike Clear, adapts
        // its own tint and range to keep what is on it legible. The rows are
        // plain content on ONE glass view (Apple: no glass on glass); Reduce
        // Transparency, Increase Contrast and the user's Clear/Tinted setting
        // apply to it for free because it is the system's own material.
        background.layer?.backgroundColor = NSColor.clear.cgColor
        background.layer?.cornerRadius = Self.panelRadius
        background.layer?.masksToBounds = true
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: panel.contentView!.bounds)
            glass.style = .regular
            glass.cornerRadius = Self.panelRadius
            glass.autoresizingMask = [.width, .height]
            // No appearance pin on the glass or the surface (12 Oct 2026): the
            // window's dark pin reaches them, and small glass that flips light
            // must be free to tell its content so. See StatusHUD+Glass.swift.
            glass.contentView = background
            glassView = glass
            // The pill's dark ground (13 Oct 2026): a host holding a dark
            // underlay with the glass on top. See holdPillDark.
            let host = NSView(frame: glass.frame)
            let underlay = NSView(frame: host.bounds)
            underlay.wantsLayer = true
            underlay.layer?.backgroundColor = NSColor.clear.cgColor
            underlay.autoresizingMask = [.width, .height]
            host.addSubview(underlay)
            host.addSubview(glass)
            glassUnderlay = underlay
        } else {
            // Before Tahoe: the frosted material the system's own popovers
            // used, which honours Reduce Transparency the same way.
            let frost = NSVisualEffectView(frame: panel.contentView!.bounds)
            frost.material = .popover
            frost.blendingMode = .behindWindow
            frost.state = .active
            frost.wantsLayer = true
            frost.layer?.cornerRadius = Self.panelRadius
            frost.layer?.masksToBounds = true
            frost.autoresizingMask = [.width, .height]
            background.frame = frost.bounds
            frost.addSubview(background)
            glassView = frost
        }
        // The ack bar lives INSIDE the clipping surface (06 Aug: "it gets cut
        // off at the start of the corner round"). Full width, clipped by the
        // same rounded mask as the console itself, so its ends taper with the
        // corner instead of colliding with it.
        surfaceView = background
        dropSurface = background

        // Widgets carry no initial visibility: build() is only reached from
        // render(), which writes every widget's visibility before the panel is
        // ever ordered front.
        stateLabel = DoorLabel(labelWithString: "")
        stateLabel.font = ChromeType.mono(ofSize: 10, weight: .medium)
        stateLabel.textColor = StateLegend.Lens.chrome.color
        // The ◀ breadcrumb is clickable (ruled 06 Aug): voiced first, but a
        // pointer tap goes home too. The gesture is on the label always; the
        // handler lets only card states through, so the AGENTS strip and the
        // pills never react.
        stateLabel.addGestureRecognizer(NSClickGestureRecognizer(
            target: self, action: #selector(breadcrumbClicked)))

        titleLabel = DoorLabel(labelWithString: "")
        // The identity face: the system sans, matching the grid rows and the
        // hub (names are words, ruled 29 Sep 2026). renderTitle
        // sets the string; this is the fallback style. ONE line since the topic
        // died (10 Aug) — the identity was always the only thing on line one.
        titleLabel.font = StateLegend.Face.name(GridRowView.nameSize, light: true)
        titleLabel.textColor = StateLegend.Lens.content.color
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        // Not a door (ruled 15 Sep, reversing the 15 Aug shortcut): "the title
        // doesn't need to be clickable." GO TO AGENT is the one way to the
        // session, and it now carries the cursor that says so.

        bodyLabel = CardBodyLabel(wrappingLabelWithString: "")
        // A press on the words selects AND arms: the selection takes the
        // event, so the surface never sees this one.
        bodyLabel.onPress = { [weak self] in self?.armPaste(via: "words") }
        bodyLabel.font = StateLegend.Face.brief
        bodyLabel.textColor = StateLegend.Lens.content.color
        bodyLabel.maximumNumberOfLines = 0
        // Selectable so a line can be quoted out of a card by hand; see
        // `CardBodyLabel` for what stops it selecting itself.
        bodyLabel.isSelectable = true

        // Every surviving action is a QUIET text action (ruled): borderless,
        // palette ink, no lozenge. The button rows are dead — chords are the
        // interface; these are the few context actions a face still owns.
        func quietAction(_ title: String, _ action: Selector) -> ConsoleButton {
            let button = ConsoleButton(title: title, target: self, action: action)
            button.isBordered = false
            button.controlSize = .small
            button.font = StateLegend.Face.chrome(11, .medium)
            // Chrome, not `ink` — the hover standard's fourth rule:
            // the brightest ink belongs to the prose, and a control resting
            // there is both louder than the message and out of ramp, with no
            // step left to answer the pointer with. `secondary` is 6.69:1,
            // legible with room to spare, and it steps up to `ink` on hover.
            button.restingInk = StateLegend.Lens.chrome.color
            return button
        }
        // "Go to agent" (ui-pass-7, rulings 1 + 3): the one navigation the
        // panel owns gets presence — go-green palette ink, letterspaced caps
        // like the grid placards, and the action row's right edge to itself.
        // Still flat, no lozenge: promotion by ink and placement, not chrome.
        goButton = ConsoleButton(title: "Go to agent", target: self,
                                 action: #selector(goToSession))
        goButton.isBordered = false
        goButton.restingInk = StateLegend.Palette.accent
        goButton.wordmark = "\(StateLegend.goToAgentTitle) \(StateLegend.Glyph.forward)"
        // The second door shares "Go to agent"'s treatment — same kind of
        // move, leave this panel and go to the thing — and differs only in
        // destination: one is a terminal tab, the other a browser. It sits at
        // the row's LEADING edge rather than beside it: the two doors bracket
        // the card, so neither reads as the primary and a mis-click lands on
        // nothing. The title here is a placeholder; render() sets the real
        // label per card — OPEN REPORT when this turn wrote a page, OPEN HUB
        // otherwise — because the label follows the destination (ruled 15 Aug).
        openPageButton = ConsoleButton(title: "Open hub", target: self,
                                       action: #selector(openHubTapped))
        openPageButton.isBordered = false
        openPageButton.restingInk = StateLegend.Palette.accent
        openPageButton.wordmark = "\(StateLegend.openHubTitle) \(StateLegend.Glyph.forward)"
        dontSendButton = quietAction("Don't send", #selector(cancelPendingSendTapped))
        // The microphone's two buttons (ruled 15 Sep). A small mic, a symbol
        // like the gear, in the waveform's slot; and Send, a quiet word in the
        // bottom line's centre, where Controls sits while the mic is closed.
        // Neither is at an edge: the edges point outward (a browser, a
        // terminal) and these act on the card itself.
        recordButton = ConsoleButton(image: NSImage(systemSymbolName: "mic",
                                                    accessibilityDescription: StateLegend.recordTitle)!
                                       .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))!,
                                     target: self, action: #selector(recordTapped))
        recordButton.isBordered = false
        recordButton.restingInk = StateLegend.Lens.chrome.color
        recordButton.toolTip = StateLegend.recordTip
        recordButton.translatesAutoresizingMaskIntoConstraints = false
        recordButton.widthAnchor.constraint(equalToConstant: 26).isActive = true
        recordButton.heightAnchor.constraint(equalToConstant: 26).isActive = true
        // The slot: the meter's exact box, so the panel does not move when one
        // replaces the other.
        micRow = NSView()
        micRow.translatesAutoresizingMaskIntoConstraints = false
        micRow.addSubview(recordButton)
        NSLayoutConstraint.activate([
            recordButton.centerXAnchor.constraint(equalTo: micRow.centerXAnchor),
            recordButton.centerYAnchor.constraint(equalTo: micRow.centerYAnchor),
        ])
        sendButton = quietAction(StateLegend.sendTitle, #selector(sendTapped))
        sendButton.toolTip = StateLegend.sendTip
        // The device-fault card's way out. Quiet like its row-mates: it is a
        // door, not an alarm — the placard and the body have already said how
        // bad this is, and a loud button would say it a third time.
        micSettingsButton = quietAction(StateLegend.micSettingsTitle,
                                        #selector(micSettingsTapped))
        // The invitation's action. Quiet like its row-mates, and deliberately
        // NOT go-green: "Go to agent" navigates to something that exists, and
        // this one creates it. Sharing the promoted ink would make the two
        // read as the same move.
        newSessionButton = quietAction(StateLegend.startSessionTitle,
                                       #selector(newSessionForArtifactTapped))
        // The wedged-daemon card's one repair. Quiet like the others: the
        // placard already carries the alarm, and this is the door.
        restartAudioButton = quietAction(StateLegend.restartAudioTitle,
                                         #selector(restartAudioTapped))

        // A real symbol at a real size. The text glyph was 12pt — visually timid
        // and, worse, a hit target well under the ~24pt a fingertip-sized control
        // needs even for a mouse.
        gearButton = ConsoleButton(image: NSImage(systemSymbolName: "gearshape",
                                                  accessibilityDescription: "Settings")!
                                     .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))!,
                                  target: self, action: #selector(gearTapped))
        gearButton.isBordered = false
        gearButton.restingInk = StateLegend.Lens.chrome.color
        gearButton.translatesAutoresizingMaskIntoConstraints = false
        gearButton.widthAnchor.constraint(equalToConstant: 26).isActive = true
        gearButton.heightAnchor.constraint(equalToConstant: 26).isActive = true

        // The voice switch, left of the gear (ruled 16 Oct: settings stays the
        // rightmost). Same box and ink as the gear so the pair reads as one
        // cluster; the glyph is set by `reinkMuteButton`, which owns the state.
        muteButton = ConsoleButton(image: NSImage(systemSymbolName: "speaker.wave.2",
                                                  accessibilityDescription: "Mute voice")!
                                     .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))!,
                                  target: self, action: #selector(muteTapped))
        muteButton.isBordered = false
        muteButton.restingInk = StateLegend.Lens.chrome.color
        muteButton.translatesAutoresizingMaskIntoConstraints = false
        muteButton.widthAnchor.constraint(equalToConstant: 26).isActive = true
        muteButton.heightAnchor.constraint(equalToConstant: 26).isActive = true
        muteButton.isHidden = true
        reinkMuteButton()

        // A breadcrumb, not a button in a row of actions: it says where you are and
        // the only way out is back the way you came.
        backButton = ConsoleButton(title: StateLegend.backTitle, target: self,
                                   action: #selector(backTapped))
        backButton.isBordered = false
        backButton.controlSize = .small
        backButton.font = StateLegend.Face.chrome(11, .medium)
        // The ‹ is a mark beside a word, so it goes through the same composer
        // as every other one rather than sitting on the baseline where the
        // font left it. `reink` because a ConsoleButton repaints by rebuilding
        // its title, and this title is attributed.
        backButton.reink = { [weak backButton] color in
            backButton?.attributedTitle = ChromeType.line(
                StateLegend.backTitle, font: StateLegend.Face.chrome(11, .medium),
                color: color)
        }
        backButton.restingInk = StateLegend.Lens.chrome.color

        // Surfaced only once a transcription has run long enough to deserve them
        // (sanctioned change: open issue #4). Quiet text, like their row-mates.
        cancelTranscriptionButton = quietAction(StateLegend.cancelTranscriptionTitle,
                                                #selector(cancelTranscriptionTapped))
        retryTranscriptionButton = quietAction(StateLegend.retryTranscriptionTitle,
                                               #selector(retryTranscriptionTapped))

        hintLabel = NSTextField(labelWithString: "")
        hintLabel.font = StateLegend.Face.chrome(10)
        hintLabel.textColor = StateLegend.Lens.guidance.color

        // Quiet context actions keep the left edge; GO TO AGENT holds the
        // right edge alone (ui-pass-7, ruling 3). The row spans the content
        // column below, so the trailing gravity is a real edge.
        let buttons = NSStackView()
        actionRow = buttons
        buttons.orientation = .horizontal
        buttons.spacing = 12
        // Air above the bottom line (ruled 18 Aug: "the controls seems a little
        // too cramped relative to the text above"). The stack's own 6pt row gap
        // is right between rows of the same kind — two labels, a rule and a
        // label — and too tight under the last line of a card, where what
        // follows is not more of the message but the things you can DO about
        // it. Doubling it to 12 gives that row the same air the panel gives its
        // own edges. Carried by the row rather than by custom spacing after the
        // body, because the view above it differs by face and a hidden one
        // takes its spacing with it.
        buttons.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 0, right: 0)
        buttons.addView(openPageButton, in: .leading)
        buttons.addView(dontSendButton, in: .leading)
        buttons.addView(micSettingsButton, in: .leading)
        buttons.addView(newSessionButton, in: .leading)
        buttons.addView(restartAudioButton, in: .leading)
        buttons.addView(cancelTranscriptionButton, in: .leading)
        buttons.addView(retryTranscriptionButton, in: .leading)
        buttons.addView(goButton, in: .trailing)
        // The middle, which is the only space a card's bottom line has left and
        // the same place the grid puts it.
        cardControls = ControlsWordView()
        buttons.addView(sendButton, in: .center)
        buttons.addView(cardControls, in: .center)
        // And the row is exactly as tall as its contents: BOTH directions.
        //
        // Hugging alone was not enough and the difference is the whole bug.
        // Hugging resists growing, so it stopped the row ballooning around a
        // correctly-sized word — measured, that took the flip from 3-in-6 to
        // 2-in-12 and no further. What remained was the row being SQUEEZED:
        // compression resistance is what defends the 6pt top inset, and without
        // it the stack could take that inset back whenever it wanted the space,
        // landing the row at 25pt instead of 32 and the air at 8.5 instead of
        // the ruled 12. A quantity you can only have when nothing else wants it
        // is not a guarantee.
        buttons.setContentHuggingPriority(.defaultHigh, for: .vertical)
        buttons.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        // And the air itself is PINNED, not inferred.
        //
        // The two priorities above took the flip from 3-in-6 to 1-in-12 and
        // stopped there, which is the tell: priorities move the odds, they do
        // not remove the freedom. The stack centres a `.center` view in
        // whatever height it ends up with, so the word's distance from the row
        // top was always a consequence of other things rather than a fact.
        //
        // Now it is the fact: 6pt below the row's top edge, which is the row's
        // own inset, on top of the stack's 6pt spacing above the row. 12,
        // always, by construction — the number the 18 Aug ruling asked for
        // ("doubling it to 12 gives that row the same air the panel gives its
        // own edges") and never reliably got.
        cardControls.topAnchor.constraint(
            equalTo: buttons.topAnchor, constant: 6).isActive = true

        hintLabel.maximumNumberOfLines = 0
        hintLabel.lineBreakMode = .byTruncatingMiddle

        // The strip's own furniture. The rule is what makes the capture read as
        // an extension of the panel rather than another paragraph of the card —
        // and it is hidden with the label, so a face with no capture has no
        // orphan line across it.
        stripLabel = NSTextField(labelWithString: "")
        // Your words, in the face words are set in (ruled 29 Sep 2026: what you
        // said is speech, not code). It was mono on the argument that the words
        // are about to be typed into a terminal; the hub quotes the same words
        // in the sans, and one reply should not read two ways.
        stripLabel.font = StateLegend.Face.message(12)
        stripLabel.textColor = StateLegend.Palette.hint
        stripLabel.maximumNumberOfLines = 2
        stripLabel.lineBreakMode = .byTruncatingHead
        stripRule = NSView()
        stripRule.wantsLayer = true
        stripRule.layer?.backgroundColor = StateLegend.Palette.hairline.cgColor
        stripRule.translatesAutoresizingMaskIntoConstraints = false
        stripRule.heightAnchor.constraint(equalToConstant: 1).isActive = true

        trayRow = TrayRowView()
        trayRow.onAttach = { [weak self] in
            Track.record("door_opened", ["door": "attach"])
            self?.onAttach?()
        }
        panel.typedLineIsEditing = { [weak self] in self?.trayRow.compose.currentEditor() != nil }
        // The typed line takes the keyboard on demand, so a printable key that
        // arrived before it had focus lands in it rather than on the floor.
        panel.focusTypedLine = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel else { return false }
                self.trayRow.setComposing(true)
                let took = panel.makeFirstResponder(self.trayRow.compose)
                if took { self.trayRow.quietCaret() }
                return took
            }
        }
        // A keystroke changes exactly one thing on the panel, whether Send
        // stands in for Controls, so a keystroke repaints exactly that. The
        // first cut ran the whole render() per key, and render() rebuilds
        // the card: "the typing is super slow, it kills perf" (15 Sep).
        trayRow.onComposeChanged = { [weak self] _ in
            self?.refreshSendDoor()
            self?.scheduleDraftSave()
        }
        // The line wrapped onto another line, or back (9 Dec, #816): the
        // panel is refitted to its content and nothing is repainted.
        trayRow.onComposeHeightChanged = { [weak self] in
            guard let self, let panel = self.panel else { return }
            resizeToFit(panel); position(panel)
        }
        // Return sends (re-ruled 15 Sep: "return enters it, that's not
        // needed, just do type a message"): the line is a message box, and
        // a message box sends on Return. Same door as the Send button.
        trayRow.onComposeReturn = { [weak self] _ in self?.sendTapped() }
        trayRow.onComposeEscape = { [weak self] in
            self?.releasePaste(because: "escape", repaint: true)
        }
        // The line's own click, when it is not editing, arms the card like
        // any other press on the surface (27 Sep).
        trayRow.compose.onPress = { [weak self] in self?.armPaste(via: "line") }
        trayRow.onRemove = { [weak self] path in
            guard let self, let session = currentTarget?.sessionId else { return }
            onUnstage?(session, path)
            Permissions.log("tray: unstaged \((path as NSString).lastPathComponent)")
            render()
        }

        gridFooter = GridFooterView(width: Self.gridWidth)
        controlsSticky = ControlsNoteView()
        controlsSticky.isHidden = true
        voiceSticky = ControlsNoteView(entries: StateLegend.voiceNote)
        voiceSticky.isHidden = true
        voiceSticky.onHover = { [weak self] hovering in
            guard let self else { return }
            if hovering { controlsNoteClose?.cancel(); controlsNoteClose = nil } else { closeControlsNoteSoon() }
        }
        // The note opens on hover of the word and, since 14 Sep, STAYS open
        // while the pointer crosses to it and rests on it: its rows are doors
        // now, and a door that closes as you reach for it is no door. The
        // close is deferred a beat and cancelled by the note's own hover.
        gridFooter.onControlsHover = { [weak self] hovering in
            guard let self else { return }
            if hovering { setControlsNote(open: true, above: gridFooter) } else { closeControlsNoteSoon() }
        }
        gridFooter.onWordmark = { [weak self] in self?.onOpenRepository?() }
        cardControls.onHover = { [weak self] hovering in
            guard let self else { return }
            if hovering { setControlsNote(open: true, above: actionRow) } else { closeControlsNoteSoon() }
        }
        controlsSticky.onHover = { [weak self] hovering in
            guard let self else { return }
            if hovering { controlsNoteClose?.cancel(); controlsNoteClose = nil } else { closeControlsNoteSoon() }
        }
        // A row of the note is the chord it names, as a click. Indices follow
        // StateLegend.controlsNote: next, speak, hear more.
        controlsSticky.onRow = { [weak self] index in
            guard let self else { return }
            let door = ["next", "speak", "hear_more"][min(index, 2)]
            Track.record("door_opened", ["door": .token(door), "via": "controls_note"])
            switch index {
            case 0: onNextDoor?()
            case 1: onSpeakDoor?()
            default: onHearMoreDoor?()
            }
            setControlsNote(open: false)
        }

        countdownBar = CountdownBarView()

        meter = LevelMeterView()

        // The roster list: a flipped document so content hangs from the top,
        // the stack of VoiceRowViews inside, overlay scroller, no chrome.
        voiceStack = NSStackView()
        voiceStack.orientation = .vertical
        voiceStack.alignment = .leading
        voiceStack.spacing = 0
        voiceStack.translatesAutoresizingMaskIntoConstraints = false
        let voiceDoc = FlippedDocumentView()
        voiceDoc.translatesAutoresizingMaskIntoConstraints = false
        voiceDoc.addSubview(voiceStack)
        voiceList = NSScrollView()
        voiceList.drawsBackground = false
        voiceList.hasVerticalScroller = true
        voiceList.scrollerStyle = .overlay
        voiceList.translatesAutoresizingMaskIntoConstraints = false
        voiceList.documentView = voiceDoc
        voiceListHeight = voiceList.heightAnchor.constraint(equalToConstant: 340)
        NSLayoutConstraint.activate([
            voiceStack.topAnchor.constraint(equalTo: voiceDoc.topAnchor),
            voiceStack.leadingAnchor.constraint(equalTo: voiceDoc.leadingAnchor),
            voiceStack.trailingAnchor.constraint(equalTo: voiceDoc.trailingAnchor),
            voiceStack.bottomAnchor.constraint(equalTo: voiceDoc.bottomAnchor),
            voiceDoc.leadingAnchor.constraint(equalTo: voiceList.contentView.leadingAnchor),
            voiceDoc.topAnchor.constraint(equalTo: voiceList.contentView.topAnchor),
            voiceDoc.widthAnchor.constraint(equalTo: voiceList.contentView.widthAnchor),
            voiceListHeight,
        ])

        // How agents start, in the pane where settings live (ruled 15 Aug).
        // Per harness as of 25 Aug (default launcher) — was one pair of
        // values for the whole machine ("a global setting for now and see if
        // we need more granular later"); read by every path that starts an
        // agent: the menu item, the grid's + row, and revival.
        setupChecklist = SetupChecklistView(frame: .zero, mode: .reference)
        setupChecklist.isHidden = true
        setupChecklist.translatesAutoresizingMaskIntoConstraints = false
        setupChecklist.widthAnchor.constraint(
            equalToConstant: Self.gridWidth).isActive = true
        // Inside a scroll view, like the voices: the rows scale with harnesses
        // and providers and their details wrap, and a list that only grows
        // eventually grows past the screen (14 Sep). `fitSetupScroll` sets
        // the height; the pane shows the scroll, never the bare stack.
        let setupDoc = FlippedDocumentView()
        setupDoc.translatesAutoresizingMaskIntoConstraints = false
        setupDoc.addSubview(setupChecklist)
        setupScroll = NSScrollView()
        setupScroll.drawsBackground = false
        setupScroll.hasVerticalScroller = true
        setupScroll.scrollerStyle = .overlay
        setupScroll.translatesAutoresizingMaskIntoConstraints = false
        setupScroll.documentView = setupDoc
        setupScroll.isHidden = true
        setupScrollHeight = setupScroll.heightAnchor.constraint(equalToConstant: 340)
        NSLayoutConstraint.activate([
            setupChecklist.topAnchor.constraint(equalTo: setupDoc.topAnchor),
            setupChecklist.leadingAnchor.constraint(equalTo: setupDoc.leadingAnchor),
            setupChecklist.bottomAnchor.constraint(equalTo: setupDoc.bottomAnchor),
            setupDoc.leadingAnchor.constraint(equalTo: setupScroll.contentView.leadingAnchor),
            setupDoc.topAnchor.constraint(equalTo: setupScroll.contentView.topAnchor),
            setupDoc.widthAnchor.constraint(equalTo: setupScroll.contentView.widthAnchor),
            setupScroll.widthAnchor.constraint(equalToConstant: Self.gridWidth),
            setupScrollHeight,
        ])
        // Every render of the rows re-fits the scroll: the scan lands off-main
        // and changes their height after the pane has already been sized.
        setupChecklist.onReadiness = { [weak self] _ in self?.fitSetupScroll() }

        _ = Self.agentTiles  // referenced below; keeps the helper next to its use

        settingsTabs = SettingsTabBar(width: Self.gridWidth)
        settingsTabs.isHidden = true
        settingsTabs.onSelect = { [weak self] tab in self?.showSettingsTab(tab) }

        harnessPicker = HarnessPickerRow(
            width: Self.gridWidth,
            harnesses: KnownHarnesses.all.map { ($0.id, $0.id == CodexAdapter().id ? "CODEX" : "CLAUDE") },
            selected: AgentDefaults.defaultTarget, defaultHarness: AgentDefaults.defaultTarget)
        harnessPicker.onSelect = { [weak self] harness in
            guard let self else { return }
            self.viewingHarness = harness
            self.showAgentFields(for: harness)
        }

        // **The grid replaces the picker above.** That row listed
        // `KnownHarnesses.all` — two entries — and labelled them with a
        // hard-coded ternary, so a third agent would have been called
        // "CLAUDE". Its own doc comment had already recorded the ruling it did
        // not implement: this picker lists agents of both kinds, harnesses and
        // providers alike, with no indication of which is which.
        //
        // What it lists is the roster filtered to agents this app can actually
        // drive, which is the promise: a tile that signs you in to something
        // TB cannot then use is worse than no tile.
        agentGrid = AgentGridRow(
            width: Self.gridWidth,
            agents: Self.agentTiles(),
            selected: AgentDefaults.defaultTarget)
        agentGrid.onSelect = { [weak self] agent in
            guard let self else { return }
            self.viewingHarness = agent
            self.showAgentFields(for: agent)
            // Selecting IS choosing, ruled 14 Sep: "to the user it's just which
            // agent do I want to use." The separate make-default click the old
            // row carried was judged not worth its own step.
            AgentDefaults.defaultTarget = agent
            Track.record("setting_changed", ["key": "default_harness", "value": .token(agent)])
            self.agentGrid.update(agents: Self.agentTiles(), selected: agent)
            self.onDefaultHarnessChanged?()
        }
        agentGrid.onSetUp = { [weak self] agent, step in
            if case .signIn = step,
               agent == ClaudeCodeAdapter().id || SavedAccountStore.shared.account(agent) != nil {
                self?.onAccountSignIn?(agent)
            } else { self?.onAgentNeedsSetUp?(agent, step) }
        }
        manageAccountsButton = NSButton(title: "Manage accounts…", target: self, action: #selector(manageAccountsPicked))
        manageAccountsButton.bezelStyle = .rounded
        manageAccountsButton.isHidden = true
        // Viewing a harness's settings and making it the one New Agent
        // launches are different questions (see HarnessPickerRow's own doc
        // comment) — this is the only place `AgentDefaults.defaultTarget`
        // is ever written from this pane.
        harnessPicker.onMakeDefault = { [weak self] harness in
            guard let self else { return }
            AgentDefaults.defaultTarget = harness
            Track.record("setting_changed", ["key": "default_harness", "value": .token(harness)])
            self.harnessPicker.update(selected: harness, defaultHarness: harness)
            self.onDefaultHarnessChanged?()
        }

        launchRow = SettingRowView(width: Self.gridWidth, label: "LAUNCH",
                                   placeholder: AgentDefaults.fallback)
        launchRow.onCommit = { [weak self] in
            guard let self else { return }
            AgentDefaults.save($0, for: self.viewingHarness)
            Track.record("setting_changed", ["key": "launch_command", "harness": .token(self.viewingHarness),
                                             "value": $0.isEmpty ? "default" : "custom"])
        }
        directoryRow = SettingRowView(width: Self.gridWidth, label: "DIRECTORY",
                                      placeholder: AgentDefaults.fallbackDirectory,
                                      browsable: true)
        directoryRow.onCommit = { [weak self] in
            guard let self else { return }
            AgentDefaults.save(directory: $0, for: self.viewingHarness)
            Track.record("setting_changed", ["key": "agent_directory", "harness": .token(self.viewingHarness),
                                             "value": Track.hash($0)])
        }
        directoryRow.onBrowse = { [weak self] in self?.pickAgentDirectory() }
        harnessPicker.isHidden = true
        agentGrid.isHidden = true
        launchRow.isHidden = true; directoryRow.isHidden = true

        searchList = AgentSearchList(width: Self.gridWidth, height: 420)
        searchList.isHidden = true
        // One tap, through the panel's one tap function, so an answer to a
        // search does what the same agent's row does on the grid: the card
        // for a row with a turn to read, the agent for amber (15 Sep) and for
        // a row with nothing recorded (21 Sep). A row whose lamp is off has
        // its lamp turned on first (19 Aug).
        searchList.onPick = { [weak self] row in
            self?.rowPicked(row, face: "search")
        }
        // The lamp, through the same function as the grid's, so the dot means
        // one thing wherever you meet it (ruled 18 Aug). The search closes
        // first: its answers are not repainted, and a lamp that changed
        // behind a row that did not would be the panel disagreeing with
        // itself.
        searchList.onLamp = { [weak self] row in
            guard let self else { return }
            onBreadcrumbHome?()
            switch SessionRow.lampAction(for: row) {
            case .turnOn: onRestoreLamp?(row.id)
            case .turnOff: onClearLamp?(row.id)
            }
        }
        searchList.menuFor = { [weak self] row in self?.rowMenu(for: row) }
        // How search is used, never what was searched for: the words are the
        // person's own and stay on this machine.
        searchList.onSearched = { results, order, milliseconds in
            Track.record("agents_searched", [
                "results": .int(results), "order": .token(order.rawValue),
                "milliseconds": .int(milliseconds)])
        }
        searchList.onFilterChanged = { [weak self] in
            guard let self, case .searching = state else { return }
            // The rows give way to the answers, or come back: a new face of
            // the same state, so the whole face is painted again.
            render()
        }

        // The one list (ruling 6, 30 Nov 2026). Every agent is a row in this
        // document: lamps on first, lamps off below, and the window scrolls.
        // Overlay scrollers, as the old list had: no reserved gutter, and the
        // indicator fades when it is not needed.
        gridDoc = FlippedStack()
        gridDoc.orientation = .vertical
        gridDoc.alignment = .leading
        gridDoc.spacing = 0
        gridDoc.translatesAutoresizingMaskIntoConstraints = false
        gridScroll = NSScrollView()
        gridScroll.translatesAutoresizingMaskIntoConstraints = false
        gridScroll.drawsBackground = false
        gridScroll.hasVerticalScroller = true
        gridScroll.scrollerStyle = .overlay
        gridScroll.autohidesScrollers = true
        gridScroll.horizontalScrollElasticity = .none
        gridScroll.documentView = gridDoc
        gridScrollHeight = gridScroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            gridScroll.widthAnchor.constraint(equalToConstant: Self.gridWidth),
            gridScrollHeight,
            gridDoc.widthAnchor.constraint(equalToConstant: Self.gridWidth),
        ])
        // A finger on the list holds the repaint: taking the scroll view out
        // of its stack to rebuild the rows would end the gesture under it.
        // And the row under a still pointer changes without any mouse event,
        // so the hover is let go while the list moves and asked again after.
        NotificationCenter.default.addObserver(
            self, selector: #selector(gridScrollBegan),
            name: NSScrollView.willStartLiveScrollNotification, object: gridScroll)
        NotificationCenter.default.addObserver(
            self, selector: #selector(gridScrollEnded),
            name: NSScrollView.didEndLiveScrollNotification, object: gridScroll)
        gridScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(gridScrollMoved),
            name: NSView.boundsDidChangeNotification, object: gridScroll.contentView)
        waitingRows = NSStackView()
        waitingRows.orientation = .vertical
        waitingRows.alignment = .leading
        waitingRows.spacing = 2

        // The strip's furniture sits BELOW the body and above the meter, so a
        // capture extends the panel downward and the card above it does not
        // move (ruled 10 Aug: "extend below, not move everything down by
        // inserting above"). The panel already grows this way — `position`
        // anchors the top edge — so the strip costs no geometry work.
        // The tray sits UNDER the capture strip and above the countdown: the
        // strip is what the microphone is doing, the chips are what will go
        // with it, and the readback that names them both renders in the strip
        // directly above. Same downward-growth as the strip — a drop extends
        // the panel, it never moves the card.
        // The orb is the FIRST thing in the stack, above the card's own
        // placard, and it is in the main stack rather than inside `waitingRows`
        // for one reason: `waitingRows` belongs to the grid face, so an orb
        // living there vanished the instant anything else took the stage. An
        // announcement in hands-free therefore showed the agent's card with no
        // sign that hands-free was on at all — which is what happened on
        // 26 Sep. Hands-free is a mode, not a face; its one indicator outranks
        // every face and is baselined by `managerOn` alone (render()).
        let stack = NSStackView(views: [managerOrb, backButton, stateLabel, titleLabel,
                                        searchList, waitingRows, bodyLabel,
                                        stripRule, stripLabel, trayRow, gridFooter,
                                        countdownBar, micRow, meter,
                                        settingsTabs, agentGrid, manageAccountsButton, launchRow, directoryRow,
                                        voiceList, setupScroll, hintLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        assert(stack.edgeInsets.left == StatusHUD.contentColumn)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // Once, here, rather than on every grid rebuild: the orb is a permanent
        // member of the stack now, so its width is a build-time fact.
        managerOrb.widthAnchor.constraint(equalToConstant: StatusHUD.gridWidth).isActive = true
        managerOrb.isHidden = true

        background.addSubview(stack)
        background.addSubview(gearButton)
        background.addSubview(muteButton)
        // Above everything: the sticky overlays the last grid rows on purpose.
        // It has no constraint to the background's own edges, so it contributes
        // nothing to the fitting size resizeToFit() measures — the panel is
        // exactly as tall with the note open as with it shut.
        background.addSubview(controlsSticky, positioned: .above, relativeTo: nil)
        background.addSubview(voiceSticky, positioned: .above, relativeTo: nil)
        // No placement here: `setControlsNote(open:above:)` hangs it over
        // whichever row owns the word at the moment it is asked for.

        // Above everything, pinned to the panel's own edges rather than to the
        // stack: it covers whatever face is up, and — like the sticky — it is
        // outside the stack, so it contributes nothing to the fitting size
        // resizeToFit measures. The panel does not change size when a drag
        // arrives, which is the whole point of an overlay over a row.
        dropOverlay = DropOverlayView()
        background.addSubview(dropOverlay, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            dropOverlay.topAnchor.constraint(equalTo: background.topAnchor),
            dropOverlay.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            dropOverlay.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            dropOverlay.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])

        // The panel's own hover, above everything and touching nothing. It
        // answers one question — is the pointer on us — for the controls that
        // wear a second face while it is. Pinned to the panel's edges like the
        // drop overlay, and outside the stack for the same reason: it must not
        // contribute to the fitting size resizeToFit measures.
        panelHover = PanelHoverView()
        panelHover.translatesAutoresizingMaskIntoConstraints = false
        panelHover.onHover = { [weak self] on in
            self?.collapseButton?.surfaceHovered = on
            self?.pointerOnPanel = on
            self?.paintDepth()
        }
        background.addSubview(panelHover, positioned: .above, relativeTo: nil)
        // Selected counts as much as hovered: a panel you are typing into is
        // the one you are reading.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.paintDepth() }
            }
        }
        NSLayoutConstraint.activate([
            panelHover.topAnchor.constraint(equalTo: background.topAnchor),
            panelHover.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            panelHover.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            panelHover.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])

        // Collapse lives on the panel, left of the gear. It was in the menu bar
        // first, which was wrong twice over: clicking the status item already
        // opens the panel, so "Show panel" was a second door to one room, and a
        // control for shrinking the panel belongs on the panel rather than two
        // clicks away in a menu you have to know is there.
        collapseButton = ConsoleButton(
            // A chevron, ruled over the standard sidebar glyph. The sidebar
            // symbol carries a rectangle that reads as a second panel edge
            // inside a panel that already has one, and at 12pt against a 10pt
            // letterspaced title it was the heaviest thing in the strip. The
            // chevron says direction and nothing else, which is all this does —
            // and it matches the one the collapsed strip shows for Expand, so
            // the pair reads as one control pointing two ways.
            image: NSImage(systemSymbolName: "chevron.right",
                           accessibilityDescription: "Collapse")!
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))!,
            target: self, action: #selector(collapseTapped))
        collapseButton.isBordered = false
        // Two faces in one slot: the site mark while nobody is pointing at the
        // panel, the chevron above the moment they are. Requested 02 Sep — "the
        // Tranquility Base icon becomes the collapsed chevron... nothing visual
        // needs to change, the hovered state should be the current state" — and
        // it is the rule the collapsed strip has followed since 18 Aug, finally
        // answered on the face you spend the day looking at. The grid's top-left
        // is the panel's one permanent corner, so a mark there costs nothing and
        // is the only place the app says its own name at rest.
        //
        // Built to the CHEVRON'S OWN INK, measured off the image that is in the
        // button right now rather than to a point size that looks about right:
        // same left edge, so the header stays on the content column and
        // `headerSitsOnTheColumn` holds whichever face is up; same height, so
        // the swap trades optical weight for optical weight and the corner does
        // not appear to grow when the pointer arrives.
        collapseButton.pinInkOverhang()
        let chevronInk = collapseButton.inkOverhang.leading
        collapseButton.hoverFace = collapseButton.image
        collapseButton.restingFace = SiteMark.buttonImage(
            size: collapseButton.pointerTarget, inkLeading: chevronInk,
            inkHeight: collapseButton.inkHeight)
        collapseButton.restingInk = StateLegend.Lens.chrome.color
        collapseButton.translatesAutoresizingMaskIntoConstraints = false
        collapseButton.widthAnchor.constraint(equalToConstant: 26).isActive = true
        collapseButton.heightAnchor.constraint(equalToConstant: 26).isActive = true
        background.addSubview(collapseButton)
        // The list face's way back, in the SAME lane as the collapse chevron so
        // its header is one row like the grid's: a chevron, the placard, the
        // gear. Ruled 12 Aug — the separate "‹ Back" button above the placard
        // made the list two rows deep where the grid is one, and the two faces
        // stopped rhyming.
        searchBackButton = ConsoleButton(
            image: NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")!
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))!,
            target: self, action: #selector(backTapped))
        searchBackButton.isBordered = false
        searchBackButton.restingInk = StateLegend.Lens.chrome.color
        searchBackButton.translatesAutoresizingMaskIntoConstraints = false
        searchBackButton.isHidden = true
        background.addSubview(searchBackButton)
        NSLayoutConstraint.activate([
            searchBackButton.widthAnchor.constraint(equalToConstant: 26),
            searchBackButton.heightAnchor.constraint(equalToConstant: 26),
            searchBackButton.centerYAnchor.constraint(equalTo: gearButton.centerYAnchor),
            searchBackButton.leadingAnchor.constraint(
                equalTo: background.leadingAnchor,
                constant: StatusHUD.contentColumn - searchBackButton.inkOverhang.leading),
        ])
        NSLayoutConstraint.activate([
            collapseButton.centerYAnchor.constraint(equalTo: gearButton.centerYAnchor),
            // FAR LEFT, not beside the gear. The top-right of the panel is the
            // receipt's — "→ SENDING", "▶ SENT" — and a second control parked
            // there is a collision waiting for the next send, which is exactly
            // what it looked like. The two corners now own one thing each.
            // The MARK on the content column, not the box on some other
            // number. The rules and the rows below establish the column at 14
            // and paint to it exactly; the chevron's box was pinned at 10 and
            // its 9pt glyph landed at 21, so the header read 7pt narrower than
            // every row under it — visibly, because the hairline directly below
            // spans the full width and acts as a ruler (measured 19 Aug,
            // reported 20 Aug: "the rows of agents' widths expand beyond the
            // top bar a little bit").
            collapseButton.leadingAnchor.constraint(
                equalTo: background.leadingAnchor,
                constant: StatusHUD.contentColumn - collapseButton.inkOverhang.leading),
        ])
        // Held, so collapsing can DEACTIVATE them. The stack pins the panel to
        // 380pt through these; leaving them active while narrowing the window is
        // what snapped the frame back to 380 and threw it off the display.
        // The bottom pin yields; the top pin never does. While the grow
        // animation is in flight the content is briefly taller than the panel,
        // and with four REQUIRED pins autolayout must break one — in practice
        // the top, which shoved the card off the top edge and floated it back
        // down as the panel caught up (12 Aug, the readback tray landing).
        // At 500 the bottom pin is the designated loser: the card stays nailed
        // to the top edge and the new strip content waits below the bottom
        // edge for the panel to grow over it — the tray slides out from under
        // the panel instead of displacing the card. 500 still beats the
        // stack's vertical hugging (250), so a panel taller than its content
        // stretches the stack to the bottom edge exactly as before.
        let stackBottom = stack.bottomAnchor.constraint(equalTo: background.bottomAnchor)
        stackBottom.priority = NSLayoutConstraint.Priority(500)
        stackEdges = [
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stackBottom,
        ]
        NSLayoutConstraint.activate(stackEdges + [
            bodyLabel.widthAnchor.constraint(equalToConstant: 348),
            hintLabel.widthAnchor.constraint(equalToConstant: 348),
            stripLabel.widthAnchor.constraint(equalToConstant: 348),
            stripRule.widthAnchor.constraint(equalToConstant: 348),
            titleLabel.widthAnchor.constraint(equalToConstant: 348),
            stateLabel.widthAnchor.constraint(equalToConstant: 348),
            // Same margin as every text row, so the eye reads one column.
            gearButton.trailingAnchor.constraint(
                equalTo: background.trailingAnchor,
                constant: -(StatusHUD.contentColumn - gearButton.inkOverhang.trailing)),
            gearButton.centerYAnchor.constraint(equalTo: stateLabel.centerYAnchor),
            muteButton.trailingAnchor.constraint(equalTo: gearButton.leadingAnchor, constant: -2),
            muteButton.centerYAnchor.constraint(equalTo: gearButton.centerYAnchor),
            meter.widthAnchor.constraint(equalToConstant: 348),
            meter.heightAnchor.constraint(equalToConstant: 28),
            micRow.widthAnchor.constraint(equalToConstant: 348),
            micRow.heightAnchor.constraint(equalToConstant: 28),
            countdownBar.widthAnchor.constraint(equalToConstant: 348),
            countdownBar.heightAnchor.constraint(equalToConstant: 4),
            // The action row spans the content column so GO TO AGENT's
            // trailing gravity right-aligns against a real edge (ruling 3).
            buttons.widthAnchor.constraint(equalToConstant: 348),
        ])
        self.contentStack = stack

        // The strip lives beside the stack rather than inside it: it owns the
        // whole panel when it is up, and nesting it would put the grid's
        // spacing and insets between it and the edges it is flush against.
        let column = CollapsedStrip(frame: NSRect(x: 0, y: 0,
                                                  width: CollapsedStrip.width,
                                                  height: CollapsedStrip.height))
        column.onExpand = { [weak self] in
            Track.record("strip_clicked", ["band": "logo_expand"])
            self?.setCollapsed(false)
        }
        column.onDismiss = { [weak self] in
            Track.record("strip_clicked", ["band": "dismiss"])
            self?.dismiss()
        }
        panel.contentView = glassUnderlay?.superview ?? glassView ?? background
        self.expandedRoot = background

        // Inside the SAME rounded background as the grid. Collapsing morphs one
        // panel; it does not swap one window's contents for another's. The
        // radius, the fill and the shadow are the panel's, not the face's.
        column.translatesAutoresizingMaskIntoConstraints = false
        column.isHidden = true
        background.addSubview(column)
        stripEdges = [
            column.topAnchor.constraint(equalTo: background.topAnchor),
            column.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            column.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ]
        self.strip = column
        self.panel = panel
        installGlassKeeper()
        // Anything said before there was a label to say it in. Last, so every
        // view the flush repaints through already exists.
        flushDeferredNotes()
        return panel
    }
}
