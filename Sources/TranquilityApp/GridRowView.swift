import AppKit
import TranquilityCore

/// One grid row, in the ruled three-column geometry: a 26px lamp column, a
/// 148px callsign column, and the topic in whatever remains — at a fixed 31px
/// height with single-line tail-truncating labels, so a row can never be taller
/// or shorter than its neighbors and no text fragment can wrap between rows.
///
/// A control with real frames, not a bezel-less NSButton: an attributed title
/// can only flow its runs inline, and columns need columns. Hover paints the
/// row in the palette's hover putty, exactly like the mock.
final class GridRowView: NSControl, NSTextFieldDelegate {
    // Variant C metrics (ruled 05 Aug, from the accepted draft render, scaled
    // from its 640px frame to the panel's 352): taller rows, the name in the
    // larger mono with NO added tracking, the callsign right-aligned and
    // muted. The fixed 148px name column is dead — the name owns the row up
    // to the shared callsign column (`auxWidth`, measured by the grid over
    // every shown row, capped at `auxFraction`), so all names truncate at ONE
    // vertical boundary instead of each row's own rag.
    static let height: CGFloat = 40
    // 26 → 20 (ruled 05 Aug): the 17pt lamp-to-name gap read as dead air at
    // the new row height; 11pt keeps the lamp clear of the type and hands the
    // difference to the name column.
    static let lampColumn: CGFloat = 20
    /// The lamp's click target. Equal to the column ON PURPOSE, after trying
    /// wider and backing it out.
    ///
    /// The target is already 20 × 40 — the full row height, not the 9pt dot —
    /// so it is far larger than it looks and past the usual 24pt guidance by
    /// area. Widening it in x has nowhere to go: the name begins at
    /// `lampColumn`, so 28 would have swallowed the name's first 8pt and made
    /// clicking a session's title MUTE it, and buying that space back by
    /// pushing `lampColumn` out would reverse the 05 Aug ruling that tightened
    /// 26 → 20 — with an argument, which rule 4 does not accept. The
    /// discoverability this was reaching for is the hover pill's job instead.
    static let lampHitWidth: CGFloat = lampColumn
    /// How far the hover highlight reaches PAST the row's content on each side.
    ///
    /// The row's content box starts exactly where the lamp starts — the lamp is
    /// pinned flush to `leadingAnchor` — so a highlight drawn to the row's own
    /// bounds put a hard edge against the lamp with no air at all. The panel's
    /// stack already holds 14pt of inset on either side; the highlight borrows
    /// 8 of it so the lamp sits INSIDE the lit area rather than on its border.
    /// Nothing that is drawn moves: this widens the lit rectangle only.
    static let hoverBleed: CGFloat = 8
    static let auxFraction: CGFloat = 0.38
    static let auxFont = ChromeType.mono(ofSize: 11, weight: .regular)
    static let nameSize: CGFloat = 14
    /// Tracking for the name, as a fraction of its size.
    static let nameTracking: CGFloat = 0.04

    /// Draw the name with its tracking. Tracking lives in the string, not the
    /// font, so colour goes in the string too: the one place the name is
    /// painted, for the resting ink and the hover alike.
    static func paintName(_ field: NSTextField, color: NSColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        // A fresh paragraph style TIGHTENS the letters before it truncates
        // (its default is true, unlike the label's). Only a name too long for
        // its room was squeezed, so a name visibly lost its spacing when the
        // hover id arrived and took room (Robert, 30 Sep 2026: "letter spacing
        // changes on hover"). The tracking is the design; truncate instead.
        paragraph.allowsDefaultTighteningForTruncation = false
        field.attributedStringValue = NSAttributedString(
            string: field.stringValue,
            attributes: [.font: field.font ?? StateLegend.Face.name(nameSize, light: true),
                         .kern: nameSize * nameTracking,
                         .foregroundColor: color,
                         .paragraphStyle: paragraph])
    }

    init(item: SessionRow, auxWidth: CGFloat,
         target: AnyObject, action: Selector) {
        nameLabel = NSTextField(labelWithString: item.name)
        super.init(frame: .zero)
        self.target = target
        self.action = action
        identifier = NSUserInterfaceItemIdentifier(item.id)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        // Rest the pointer and read the whole thing. Both halves of this row
        // truncate, so until 18 Aug the end of an error or a stall lived only
        // in the log: "there's no way to see the full message."
        toolTip = SessionRow.hoverText(for: item)
        rowHoverText = toolTip
        sessionID = item.id
        sessionHarness = item.harness

        let ready = item.lamp == .ready

        // The lamp: a 9px CIRCLE (ruled — squares read as checkboxes), flat
        // fill, no gradients or shadows. Quiet lamps get the hairline ring.
        let lamp = NSView()
        lamp.translatesAutoresizingMaskIntoConstraints = false
        lamp.wantsLayer = true
        // READ STATE GETS ITS OWN CHANNEL: a lit lamp is SOLID while unread
        // and a RING once opened, in the same state colour (16 Aug).
        //
        // Brightness alone could not do this job. Measured on the rendered
        // panel: unread ink 199, a gone row 129, and any opened step strong
        // enough to see lands on top of the gone row — so read would have been
        // borrowing the death channel, which is the collision behind "turned
        // off is turned off". Fill-vs-ring is orthogonal: colour still says
        // WHICH state (green ready, blue working), the fill says whether you
        // have heard it, and a gone row is a grey socket, a different colour
        // entirely. It is also the oldest unread idiom there is — a solid dot
        // that hollows out once you have looked.
        let hollow = item.hollowLamp
        lampLayer = lamp.layer
        lamp.layer?.backgroundColor = hollow ? NSColor.clear.cgColor : item.lamp.fill.cgColor
        lamp.layer?.cornerRadius = Lamp.diameter / 2
        if hollow {
            // 1.5pt, not the quiet ring's 1pt: at 9px a hairline ring reads as
            // a smudge rather than a deliberate outline.
            lamp.layer?.borderWidth = 1.5
            lamp.layer?.borderColor = item.lamp.fill.cgColor
        } else if let ring = item.lamp.ring {
            lamp.layer?.borderWidth = 1
            lamp.layer?.borderColor = ring.cgColor
        }

        // The type ramp: both columns monospaced (one family, two sizes — the
        // callsign is an identity, not prose). Semibold is the UNREAD weight
        // (ruled 13 Aug): a ready row drops to medium once its turn has been
        // opened, the iOS Messages move — the lamp stays lit because read is
        // not answered, but the weight stops claiming there is something you
        // have not been told.
        //
        // A row whose session has exited is drawn at reduced ink (ruled 11 Aug:
        // "they should be shown that they are not alive"). The dimming is the
        // second half of a two-channel statement, and both channels are about
        // presence rather than state: an empty socket where a lamp would be,
        // and type that has stepped back. No new colour is spent on it.
        let ink = item.lamp.rowAlpha
        let name = nameLabel
        // Unread is BRIGHT AND HEAVY; opened steps back on both channels.
        //
        // Weight alone shipped on 13 Aug and could not be seen: semibold
        // against medium at 13pt mono is a few hundredths of a stem width,
        // and the report was immediate — "it doesn't decrease the brightness
        // of the text or anything". Brightness is the channel a person
        // actually reads a list by, so the ink steps `ink -> secondary` (a
        // Palette step the callsign column already uses, not a new colour and
        // not an alpha fade — a fade is how a LIVE opened row would start
        // impersonating a dead one, which `rowAlpha` owns).
        // NO BOLD. Hierarchy is intensity plus the lamp, never weight.
        //
        // This is the AmberConsole law the MOCR research adopted and the panel had
        // been quietly breaking since the grid was built: "single hue at
        // multiple intensities; hierarchy via size/intensity/inverse-video,
        // NO BOLD; flat by philosophy" (2026-08-04-mocr-brand-aesthetic,
        // Established). Ready rows were semibold, and the 13 Aug read state
        // made it worse by recruiting weight to mean unread as well. A
        // console does not shout in a heavier cut of the same face; it
        // burns brighter.
        //
        // So intensity answers one question — is this row asking for you —
        // and it is the SAME answer on every face. A row that is merely
        // alive rests at the same level as one you have already heard,
        // because neither is asking; only their lamps differ.
        // Names are words (ruled 29 Sep 2026): an agent's name is read, not
        // parsed, so it takes the system sans the hub already sets it in. Mono
        // stays for what is machine: the id beside it, labels, file names.
        // Geist Sans Light at 14 with the letters 4% apart (option E, Robert,
        // 29 Sep 2026): at 13 and no tracking the light strokes crowded.
        name.font = StateLegend.Face.name(Self.nameSize, light: true)
        // FULL INK IS RESERVED FOR ROWS THAT WANT YOU, and after this change
        // that is exactly the green and amber ones you have not heard.
        //
        // Dark-cockpit doctrine, which this palette already states: the panel
        // is dark when all is nominal and a lit lamp always means deviation.
        // An advisory row rendered at full attention ink broke it — the agent
        // is working, there is nothing to do, and the brightest thing on the
        // panel was saying otherwise. It comes back the moment the agent
        // stops: the lamp returns to green, the turn is still unread, and the
        // row lights up on its own.
        name.textColor = (item.read.isAsking && item.lamp.asksForYou
                          ? StateLegend.Palette.ink
                          : StateLegend.Palette.restingInk).withAlphaComponent(ink)
        name.lineBreakMode = .byTruncatingTail
        Self.paintName(name, color: name.textColor ?? StateLegend.Palette.ink)
        name.translatesAutoresizingMaskIntoConstraints = false
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let callsign = NSTextField(labelWithString: item.aux)
        callsignLabel = callsign
        callsign.font = Self.auxFont
        callsign.textColor = (ready ? StateLegend.Palette.secondary : StateLegend.Palette.muted)
            .withAlphaComponent(ink)
        callsign.lineBreakMode = .byTruncatingTail
        callsign.alignment = .right
        callsign.translatesAutoresizingMaskIntoConstraints = false
        // THE ID SHOWS ON HOVER ONLY (Robert, 30 Sep 2026: "make the id visible
        // only on hover"). At rest it spent a column on every row and cut four
        // of sixteen live names short; the name now runs the full row and the
        // id arrives with the pointer. A reason in the column (a blocked
        // row's, a working remote's) is state, so it stays at rest.
        idOnHover = item.auxIsId
        if idOnHover { callsign.alphaValue = 0 }

        // Behind everything: the hover pill. A view rather than the row's own
        // layer, because it has to reach wider than the row's content box —
        // see `hoverBleed`. Neither the row nor the stack masks to bounds, so
        // it renders into the panel's inset as intended.
        highlight.translatesAutoresizingMaskIntoConstraints = false
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 6
        addSubview(highlight)
        addSubview(lamp); addSubview(name); addSubview(callsign)
        // The harness mark, in the id's own slot. Ruled 01 Sep: the id
        // crossfades to it on hover rather than the mark living on every row
        // permanently, because the grid's job is state and the harness is not
        // state. Robert, comparing the two: "always on is too busy."
        //
        // Same slot on purpose. The id was ruled the least load-bearing thing
        // on the row on 19 Aug when it moved to the tooltip, which makes it the
        // honest thing to borrow, and borrowing rather than adding means
        // nothing on the row moves when the pointer arrives.
        addSubview(harnessMark)
        harnessMark.translatesAutoresizingMaskIntoConstraints = false
        harnessMark.imageScaling = .scaleProportionallyUpOrDown
        harnessMark.alphaValue = 0
        harnessMark.contentTintColor = StateLegend.Palette.secondary
        if let harness = item.harness {
            // As tall as the id beside it, centred on it. Nothing cleverer.
            let height = Self.auxFont.capHeight
            harnessMark.image = HarnessMark.image(height: height, harness: harness)
            let size = HarnessMark.size(height: height, harness: harness)
            NSLayoutConstraint.activate([
                harnessMark.widthAnchor.constraint(equalToConstant: size.width),
                harnessMark.heightAnchor.constraint(equalToConstant: size.height),
                // An id that arrives on hover has the mark beside it, not in
                // its place: the pointer asked for the id.
                idOnHover
                    ? harnessMark.trailingAnchor.constraint(equalTo: callsign.leadingAnchor, constant: -6)
                    : harnessMark.trailingAnchor.constraint(equalTo: callsign.trailingAnchor),
                harnessMark.centerYAnchor.constraint(equalTo: callsign.centerYAnchor),
            ])
        }
        // A grid with no minted callsigns collapses the column entirely —
        // no phantom 12pt gutter on the right.
        let gutter: CGFloat = auxWidth > 0 ? 12 : 0
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            // Wider than the row on both sides, and inset vertically so it
            // reads as a pill between the rules rather than a band welded to
            // them. The 2pt keeps the hairline rule visible under a hovered row.
            highlight.leadingAnchor.constraint(equalTo: leadingAnchor,
                                               constant: -Self.hoverBleed),
            highlight.trailingAnchor.constraint(equalTo: trailingAnchor,
                                                constant: Self.hoverBleed),
            highlight.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            highlight.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            lamp.widthAnchor.constraint(equalToConstant: Lamp.diameter),
            lamp.heightAnchor.constraint(equalToConstant: Lamp.diameter),
            lamp.leadingAnchor.constraint(equalTo: leadingAnchor),
            lamp.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.leadingAnchor.constraint(equalTo: leadingAnchor,
                                          constant: Self.lampColumn),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            callsign.trailingAnchor.constraint(equalTo: trailingAnchor),
            callsign.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        // A shown column holds the grid's shared width, so names truncate at
        // one boundary. A hover-only id takes its own width and, until the
        // pointer arrives, gives the whole row to the name.
        if idOnHover {
            nameBesideId = name.trailingAnchor.constraint(
                lessThanOrEqualTo: harnessMark.image == nil ? callsign.leadingAnchor : harnessMark.leadingAnchor,
                constant: -gutter)
            name.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor).isActive = true
            callsign.setContentHuggingPriority(.required, for: .horizontal)
        } else {
            NSLayoutConstraint.activate([
                name.trailingAnchor.constraint(lessThanOrEqualTo: callsign.leadingAnchor, constant: -gutter),
                callsign.widthAnchor.constraint(equalToConstant: auxWidth),
            ])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
            owner: self, userInfo: nil))
        PointerCursor.track(self)
    }

    /// The hover pill. Held so hover can paint it rather than the row's layer,
    /// which could only ever be exactly as wide as the content.
    private let highlight = NSView()

    /// Held so the drill can read the read-state channel back off a built
    /// row: fill present means unread, absent means opened.
    private(set) var lampLayer: CALayer?

    /// Held so the launch drill can read the weight back off a built row —
    /// the weight IS the read state now (unread semibold, opened medium),
    /// and a drill that cannot see it would be asserting a sort order about
    /// pixels it never checks.
    let nameLabel: NSTextField
    /// The id column, kept so the hover can trade it for the harness mark.
    /// Assigned after `super.init` like the rest of the row's chrome, hence
    /// the implicit unwrap rather than a `let`.
    private var callsignLabel: NSTextField!
    /// The harness mark, resting invisible in the id's slot.
    let harnessMark = NSImageView()
    private var sessionID = ""
    private var sessionHarness: String?
    private var rowHoverText: String?
    private var accountHoverTask: Task<Void, Never>?

    /// Resolve from this conversation's saved owner without blocking pointer events.
    private func refreshAccountHover() {
        guard accountHoverTask == nil, let harness = sessionHarness else { return }
        let id = sessionID
        accountHoverTask = Task { [weak self] in
            let text = await Task.detached {
                AccountPresentationStore.shared.sessionTooltip(sessionID: id, harness: harness)
            }.value
            guard let self else { return }
            self.harnessMark.toolTip = text
            self.harnessMark.setAccessibilityLabel(text)
            self.toolTip = [self.rowHoverText, text].compactMap { $0 }.joined(separator: "\n")
            self.accountHoverTask = nil
        }
    }
    /// True when the column holds the session id, which rests hidden.
    private(set) var idOnHover = false
    /// Active only while hovered: keeps the name clear of the id.
    private var nameBesideId: NSLayoutConstraint?
    /// The name's ink at rest, so the hover step has something to return to.
    /// Read once at build: a row is rebuilt whenever its state changes, so a
    /// stale value cannot outlive the ink it describes.
    private lazy var restingName: NSColor = nameLabel.textColor ?? StateLegend.Palette.ink

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    /// A row lights in BOTH registers (ruled 18 Aug): the wash says which
    /// region the click lands in, and the name steps one hover distance so the
    /// row reads as LIT rather than as a grey box with the same words on it.
    ///
    /// Measured, because the question was whether the wash is enough: the wash
    /// is ΔL* 4.6 from the surface — the same distance a hovered word travels —
    /// so its advantage over text was never contrast, it was area. Area alone
    /// is what makes a hover feel cheap.
    ///
    /// The wash stays, though, and not out of taste: this is a non-activating
    /// panel, cursor rects only fire while the app is active, and on the common
    /// path — you in Terminal, the panel on screen — the pointer never becomes
    /// a hand. On that path the wash is the only cue there is, and a region is
    /// what it is cueing.
    /// The row lights its WORDS, and nothing else (ruled 18 Aug — "let's prefer
    /// that text hover on the agent grid list").
    ///
    /// The wash is gone. What it bought was area, not contrast — measured at
    /// ΔL* 4.6 from the surface, the same distance the name travels — and the
    /// cost was that a list of eight rows answered the pointer with a grey box
    /// instead of with the row.
    ///
    /// Worth knowing, because it is the one thing this treatment gives up: ink
    /// brightness on this grid ALSO carries read state — an unread row rests at
    /// full ink, an opened one below it — so a hovered opened row now lands
    /// about where an unread row rests. The lamp still separates them (solid
    /// unread, hollow opened) and the hover is transient, so it reads as
    /// pointer feedback rather than as a state; if it ever reads as ambiguous,
    /// the answer is an underline — a shape rather than a tier, which is what
    /// the card title already does at the top of the ramp.
    private(set) var isHovered = false

    func setHovered(_ on: Bool) {
        isHovered = on
        if on { refreshAccountHover() }
        let color = on ? StateLegend.hovered(restingName) : restingName
        nameLabel.textColor = color
        Self.paintName(nameLabel, color: color)
        if idOnHover {
            // The name steps back first, then the id fades in where it was.
            nameBesideId?.isActive = on
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.allowsImplicitAnimation = true
                callsignLabel.animator().alphaValue = on ? 1 : 0
                harnessMark.animator().alphaValue = on && harnessMark.image != nil ? HarnessMark.opacity : 0
            }
            return
        }
        // Nothing to trade if this row does not know its harness, and a row
        // that swapped its id for nothing would just look broken.
        guard harnessMark.image != nil else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.allowsImplicitAnimation = true
            callsignLabel.animator().alphaValue = on ? 0 : 1
            harnessMark.animator().alphaValue = on ? HarnessMark.opacity : 0
        }
    }

    /// Rule 1 of the hover standard: the wash says WHICH row the pointer is on,
    /// and the cursor says the row is a control at all. The wash alone cannot —
    /// the list has always lit its rows, and a lit row still reads as a
    /// read-state change to anyone who has not already learned otherwise.
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }
    override func cursorUpdate(with event: NSEvent) { PointerCursor.show() }

    // MARK: - Rename in place (11 Nov 2026)

    /// The name is about to be edited: the panel takes the keyboard and
    /// holds the grid still, exactly as it does for a folder's name.
    var onRenameBegan: (() -> Void)?
    /// The edit ended. nil: cancelled, nothing changes. Empty: the user
    /// cleared the field, which gives the agent back its automatic name.
    var onRenameEnded: ((String?) -> Void)?
    private var editor: NSTextField?
    var editorForTesting: NSTextField? { editor }

    /// Opened from the row menu. The same shape as `FolderHeaderView`'s, so
    /// the two renames on the grid behave as one: Return keeps, Escape
    /// cancels, and clicking away keeps.
    func beginRename() {
        guard editor == nil else { return }
        let field = NSTextField(string: nameLabel.stringValue)
        field.font = nameLabel.font
        field.textColor = StateLegend.Palette.ink
        field.backgroundColor = StateLegend.Palette.surface
        field.drawsBackground = true
        field.isBordered = true
        field.focusRingType = .none
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        field.cell?.isScrollable = true
        field.setAccessibilityLabel("Agent name")
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor, constant: -3),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        nameLabel.isHidden = true
        editor = field
        onRenameBegan?()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ note: Notification) { finishRename(keep: true) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            finishRename(keep: false)
            return true
        }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            finishRename(keep: true)
            return true
        }
        return false
    }

    /// Driven directly by the drill; the same path Return and Escape take.
    func finishRename(keep: Bool) {
        guard let field = editor else { return }
        editor = nil
        let typed = AgentNameBook.tidy(field.stringValue)
        field.delegate = nil
        field.removeFromSuperview()
        nameLabel.isHidden = false
        // The new name is on the row at once. The grid's next assembly reads
        // it back from the store, which is the real answer; this only spares
        // the eye the old name in between.
        if keep, !typed.isEmpty, typed != nameLabel.stringValue {
            nameLabel.stringValue = typed
            Self.paintName(nameLabel, color: nameLabel.textColor ?? StateLegend.Palette.ink)
        }
        onRenameEnded?(keep ? typed : nil)
    }

    /// "Mischief managed" (ruled 06 Aug): clicking a lit lamp switches it off —
    /// marks the turn heard without inviting the session. Set only on rows
    /// whose lamp is lit; nil means the lamp column is just part of the row.
    var onLampTap: (() -> Void)?

    // A cell-less NSControl tracks nothing by default; the whole row is the
    // hit target, and the tap lands on mouse-up like any button's would.
    /// A drag on the row, reported to the panel (project folders, ruled
    /// 29 Sep 2026). Nil means the row does not drag.
    var onDrag: ((GridDragPhase, NSEvent) -> Void)?
    private var downAt: NSPoint?
    private var dragging = false

    override func mouseDown(with event: NSEvent) {
        downAt = event.locationInWindow
        dragging = false
    }

    // Four points of travel make it a drag, not a wobbly click. Past that the
    // mouse-up belongs to the drop and must not also open the agent's card.
    override func mouseDragged(with event: NSEvent) {
        guard let onDrag, let downAt else { return }
        let here = event.locationInWindow
        if !dragging, hypot(here.x - downAt.x, here.y - downAt.y) >= 4 {
            dragging = true
            onDrag(.began, event)
        }
        if dragging { onDrag(.moved, event) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { downAt = nil; dragging = false }
        if dragging {
            onDrag?(.ended, event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        // The lamp is its own target when it is live: `lampHitWidth` at full
        // row height, not the 9px dot — a click target the size of the glyph
        // would be a trap, and this is the switch that mutes an agent.
        if let onLampTap, point.x <= Self.lampHitWidth {
            onLampTap()
            return
        }
        sendAction(action, to: target)
    }
}
