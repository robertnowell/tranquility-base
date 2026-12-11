import AppKit
import TranquilityCore

/// One dragged item, already resolved to something durable. A file drag
/// carries a path; a drag out of a browser carries bitmap data with no
/// file behind it, which the app writes to disk before this reaches Core.
///
/// Hoisted out of StatusHUD (App-lane P3, 23 Aug, "leaf views out") —
/// named explicitly in the original spec. Was `StatusHUD.DroppedItem`;
/// the two references inside this file simplified to the bare name.
enum DroppedItem {
    case file(String)
    /// A folder out of Finder. Its own case rather than a file that happens
    /// to be a directory: what rides is a path, not a thing, and both the
    /// chip and the receipt line word it as one (ruled 26 Sep).
    case directory(String)
    case imageData(Data, suggestedName: String)
    /// Clipboard prose, staged verbatim. Only a paste produces this: a drag
    /// keeps its file-then-image reading, because a browser image drag also
    /// carries its URL as text and the image is what was meant.
    case text(String)
}

/// Where a batch of items came from. The handler stages them identically;
/// only the receipt line and the analytics event say which door they used.
enum StagingSource: String {
    case drop, paste
    /// The Attach door on the tray row (ruled 15 Sep): a file picker.
    case picker
    /// A line typed on the card and entered with Return (ruled 15 Sep).
    case typed
}

/// One pasteboard, read into items, with the reason when it could not be.
///
/// `refusal` is a sentence for the hint line, present when the pasteboard held
/// something we understood but would not take: an item over the cap. It is nil
/// when the pasteboard simply held nothing usable, which the caller words for
/// itself ("nothing to paste").
struct PasteboardReading {
    var items: [DroppedItem] = []
    var refusal: String?
}

/// The panel's whole surface, as a drag destination.
///
/// The surface, not a well: ruled 15 Aug — "the whole UI should be
/// draggable". A target zone would be one more thing to aim at on a panel
/// whose entire premise is that you are not looking at it carefully, and the
/// panel has nothing else a drag could mean.
///
/// Dragging needs neither key status nor activation, which is why this
/// feature costs the away-channel nothing: `.nonactivatingPanel` stays
/// exactly as unstealable as it was, and no gesture changes meaning.
final class DropSurfaceView: NSView {
    /// Who would receive a drop right now, or nil to refuse the drag. Asked
    /// on entry rather than assumed: a drag invited onto a panel with no
    /// resolvable session is a promise the app cannot keep, and "drop here"
    /// followed by "nothing to reply to" is worse than no invitation at all.
    var canAccept: (() -> String?)?
    var onDrop: (([DroppedItem]) -> Bool)?
    /// Nil = the drag left or landed; non-nil = it is over us, addressed to
    /// this label.
    var onDragTargetChanged: ((String?) -> Void)?

    /// Everything a drop can carry that we know what to do with. Registered
    /// once at build; `.fileURL` covers Finder and most apps, the image types
    /// cover a drag straight out of a browser, which carries no file at all.
    static let acceptedTypes: [NSPasteboard.PasteboardType] =
        [.fileURL, .tiff, .png]

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let target = canAccept?(), !items(from: sender).isEmpty else {
            onDragTargetChanged?(nil)
            return []
        }
        onDragTargetChanged?(target)
        return .copy
    }

    /// AppKit asks this repeatedly while the pointer moves inside us. It must
    /// keep returning `.copy` or the cursor reverts to the no-drop badge
    /// halfway across the panel, which reads as "this bit is not a target".
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        canAccept?() == nil ? [] : .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDragTargetChanged?(nil)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        // The overlay's one guaranteed teardown. `draggingExited` does NOT
        // fire when a drop is performed, and a dropped file that left the
        // invitation on screen would look like the drop never took.
        onDragTargetChanged?(nil)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        canAccept?() != nil && !items(from: sender).isEmpty
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let dropped = items(from: sender)
        guard !dropped.isEmpty else { return false }
        return onDrop?(dropped) ?? false
    }

    /// A press on the surface that no control claimed: the card's own click.
    /// The panel forwards it to the paste arm; the surface knows nothing about
    /// keyboards, only that a hand landed on it.
    var onPress: (() -> Void)?

    /// The panel is never key, so every click on it is a "first" click. Without
    /// this the press would only order the window and never reach `mouseDown`.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onPress?()
        super.mouseDown(with: event)
    }

    private func items(from sender: any NSDraggingInfo) -> [DroppedItem] {
        Self.read(sender.draggingPasteboard, acceptsText: false).items
    }

    /// Anything pasted or dropped over this many bytes is refused. Ruled 7 Sep
    /// ("cap the size of pasted elements to, like, 20 megabytes just to be
    /// safe"). Files are exempt: a path is a few bytes whatever it names.
    static let itemCap = 20 * 1024 * 1024

    /// Files first, text second, bitmap last. A Finder copy advertises a file
    /// URL, the filename as text, and a preview image; the path is the thing.
    /// A spreadsheet cell carries text and a rendered image; the text is the
    /// thing. Only when nothing else is offered is an image what was meant,
    /// and a drag never takes text at all (see `DroppedItem.text`).
    ///
    /// One reader for both doors: a drag pasteboard and the clipboard are the
    /// same class, so paste is this function pointed at `.general`.
    /// Finder marks a dragged folder's URL as a directory; a path written by
    /// some other app may not carry the mark, so the disk is asked too. A
    /// path that exists nowhere is a file: the only honest reading of a
    /// string with no evidence behind it.
    static func item(for url: URL) -> DroppedItem {
        var isDirectory: ObjCBool = false
        let onDisk = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if url.hasDirectoryPath || (onDisk && isDirectory.boolValue) {
            return .directory(url.path)
        }
        return .file(url.path)
    }

    static func read(_ board: NSPasteboard, acceptsText: Bool) -> PasteboardReading {
        if let urls = board.readObjects(forClasses: [NSURL.self],
                                        options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return PasteboardReading(items: urls.map { Self.item(for: $0) })
        }
        if acceptsText, let raw = board.string(forType: .string) {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let bytes = text.utf8.count
                guard bytes <= itemCap else {
                    return PasteboardReading(refusal: "text too large to paste (\(megabytes(bytes)), limit 20 MB)")
                }
                return PasteboardReading(items: [.text(text)])
            }
        }
        // No file behind it: PNG if offered, else the TIFF every AppKit
        // pasteboard carries, re-encoded so what lands on disk is a format
        // anything downstream can open.
        var image: Data?
        if let png = board.data(forType: .png) {
            image = png
        } else if let tiff = board.data(forType: .tiff),
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) {
            image = png
        }
        guard let image else { return PasteboardReading() }
        guard image.count <= itemCap else {
            return PasteboardReading(refusal: "image too large to paste (\(megabytes(image.count)), limit 20 MB)")
        }
        return PasteboardReading(items: [.imageData(image, suggestedName: "png")])
    }

    private static func megabytes(_ bytes: Int) -> String {
        String(format: "%.0f MB", Double(bytes) / 1_048_576)
    }
}

/// The typed line's field. Its one difference from a stock text field is
/// the editor it asks for: `TrayLineEditor`, which takes no drop and no
/// paste of its own.
final class TrayLineField: NSTextField {
    override class var cellClass: AnyClass? {
        get { TrayLineCell.self }
        set {}
    }

    /// A press on the line while it is NOT editing: the keyboard left (you
    /// copied a file in Finder, which took the keys) and the line still
    /// shows your words, so it looks live and is dead. Ruled 27 Sep, from
    /// "paste while I've inputted text does nothing": the click on the line
    /// arms the card, the same as a click anywhere else on it. While the
    /// line IS editing its field editor sits over it and takes the clicks
    /// itself, so this never fires mid-edit.
    var onPress: (() -> Void)?
    /// The panel is never key at rest, so every click on it is a first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// No `super`: arming puts the editor up, and taking the keyboard puts
    /// the caret after the last word (`becomeFirstResponder` below). A
    /// tracking loop started on a field that is about to hand off to its
    /// editor is one more thing to go wrong.
    override func mouseDown(with event: NSEvent) { onPress?() }

    /// The caret: there, and quiet. Ruled 9 Dec 2026 ("a very subtle
    /// cursor"), replacing the 15 Sep ruling that hid it ("it feels
    /// distracting"). Hidden, nothing showed where the next letter would go,
    /// and nothing showed that the whole draft was selected (below).
    static let caretColor = StateLegend.Palette.muted.withAlphaComponent(0.6)

    /// Taking the keyboard never selects the draft.
    ///
    /// A stock text field selects all of its text when it becomes first
    /// responder, so that the next key replaces it. That is right for a
    /// form and wrong for a line that holds a half-written message: every
    /// way onto this line (a click on the card, a click on the line, a
    /// printable key that opens it, a draft restored on arming) goes
    /// through here, and each one left the draft selected with the caret
    /// hidden. The next key erased it (9 Dec 2026, #815). So the insertion
    /// point goes after the last word and nothing is selected, here, once,
    /// rather than after each of the three calls that focus the line.
    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { settleCaret() }
        return took
    }

    /// The insertion point after the last word, nothing selected, the quiet
    /// caret. No-op when the line has no editor.
    func settleCaret() {
        guard let editor = currentEditor() as? NSTextView else { return }
        let end = (editor.string as NSString).length
        editor.setSelectedRange(NSRange(location: end, length: 0))
        editor.insertionPointColor = Self.caretColor
    }
}

final class TrayLineCell: NSTextFieldCell {
    private var editor: TrayLineEditor?
    /// AppKit asks the cell for a field editor each time editing begins;
    /// one editor, made once, so its registrations are set once.
    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        if editor == nil {
            let made = TrayLineEditor()
            made.isFieldEditor = true
            editor = made
        }
        return editor
    }
}

/// A field editor that is only a line words appear on.
///
/// Ruled 27 Sep, from a screenshot dropped just above the chips: the path
/// went INTO the line, mid-word, and rode as text ("adkamwd./Users/…png da
/// dwa"). One rule for everything that arrives on the card: a drop is a
/// chip and Command-V is a chip, wherever the pointer or the caret was. A
/// stock field editor registers for file URLs and strings and inserts them
/// at the drop point, which is the one behaviour the line must not have.
///
/// So this editor registers for no drag type at all: AppKit looks for the
/// deepest registered view under the pointer, finds none here, and hands
/// the drag to the surface behind the line, the same destination as the
/// rest of the card. Its Paste goes to the panel, which already owns what
/// Command-V means on an armed card.
final class TrayLineEditor: NSTextView {
    override func updateDragTypeRegistration() { unregisterDraggedTypes() }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    private func pasteToTheCard(_ sender: Any?) {
        _ = window?.tryToPerform(#selector(NSText.paste(_:)), with: sender)
    }
    override func paste(_ sender: Any?) { pasteToTheCard(sender) }
    override func pasteAsPlainText(_ sender: Any?) { pasteToTheCard(sender) }
    override func pasteAsRichText(_ sender: Any?) { pasteToTheCard(sender) }
}

/// The message tray's chips: one row per staged fragment, above the action row.
///
/// A vertical list rather than wrapped pills, for the reason the grid is a
/// list: fragments can be long and a wrapped row reflows unpredictably as the
/// set changes, while rows only ever grow downward — the geometry the panel
/// already handles by anchoring its top edge.
final class TrayRowView: NSStackView, NSTextFieldDelegate {
    func controlTextDidChange(_ note: Notification) {
        fitComposeHeight()
        onComposeChanged?(compose.stringValue)
    }
    /// The caret is quiet, not hidden (ruled 9 Dec 2026; see
    /// `TrayLineField.caretColor`). AppKit can hand the line a fresh editor,
    /// so the colour is set again when editing begins. Only the colour: the
    /// selection is the person's own by then.
    func controlTextDidBeginEditing(_ note: Notification) { quietCaret() }
    func quietCaret() {
        (compose.currentEditor() as? NSTextView)?.insertionPointColor = TrayLineField.caretColor
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { onComposeReturn?(compose.stringValue); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { onComposeEscape?(); return true }
        return false
    }

    /// Per-fragment, never clear-all (a cross that took entries you did not
    /// point at is the surprise this whole feature exists to avoid).
    var onRemove: ((String) -> Void)?
    /// The paperclip was clicked (ruled 15 Sep, second pass): a file picker.
    var onAttach: (() -> Void)?

    /// What is drawn right now, so `apply` can skip identical repaints —
    /// render() runs on every tick and rebuilding subviews under the pointer
    /// would kill the hover state on the ✕ you are reaching for.
    private(set) var fragments: [String] = []

    /// ONE row to type or attach (ruled 15 Sep, on seeing the first cut):
    /// the typed line at the left, "type a message or paste", and a
    /// paperclip at the right. It appears when the card is selected (a
    /// press arms it and it takes the keys) and stays while it has words;
    /// the chips, when there are any, stack above it. No "no attachments":
    /// an empty row says nothing.
    let composeRow = NSView()
    let compose = TrayLineField()
    let attach: ConsoleButton
    var onComposeChanged: ((String) -> Void)?
    var onComposeReturn: ((String) -> Void)?
    var onComposeEscape: (() -> Void)?

    /// The typed line wraps (ruled 9 Dec 2026, #816: "put a width on it and
    /// have the text wrap, just normal chat stuff"). Until then it was one
    /// line that scrolled sideways, and a long message ran out of sight
    /// under the paperclip.
    ///
    /// The width is fixed and the height follows the words, one line at a
    /// time, up to `composeLineLimit`. One line is exactly the 18 points it
    /// always was, so an empty or short line changes nothing on the card.
    /// Past the limit the line stops growing: a card is not a text editor,
    /// and a tray taller than this pushes the actions off a small screen.
    static let composeRowWidth: CGFloat = 348
    static let composeLineLimit = 8
    static let composeOneLine: CGFloat = 18
    /// The row is the line plus this much air, two points above and below.
    static let composeRowPadding: CGFloat = 4
    private var composeHeight: NSLayoutConstraint!
    /// The line became taller or shorter. The panel refits; nothing else
    /// on the card is repainted, for the reason a keystroke repaints only
    /// the Send door (15 Sep: "the typing is super slow").
    var onComposeHeightChanged: (() -> Void)?

    /// The width the words wrap in: the row, less the paperclip and its gap.
    private var composeTextWidth: CGFloat { Self.composeRowWidth - 20 - 8 }

    /// How many lines these words take at the line's width, at least one.
    func composeLines(for text: String) -> Int {
        guard let font = compose.font, !text.isEmpty else { return 1 }
        let line = NSLayoutManager().defaultLineHeight(for: font)
        // The field editor insets its text two points on each side.
        let box = NSSize(width: composeTextWidth - 4, height: .greatestFiniteMagnitude)
        let used = (text as NSString).boundingRect(
            with: box, options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font])
        return max(1, Int((used.height / line).rounded()))
    }

    /// Give the line the height its words need. Called when the words
    /// change by typing, and when the panel sets or clears them.
    func fitComposeHeight() {
        guard let font = compose.font else { return }
        let text = compose.currentEditor()?.string ?? compose.stringValue
        let lines = min(composeLines(for: text), Self.composeLineLimit)
        let line = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let wanted = Self.composeOneLine + CGFloat(lines - 1) * line
        guard abs(composeHeight.constant - wanted) > 0.5 else { return }
        composeHeight.constant = wanted
        onComposeHeightChanged?()
    }

    init() {
        attach = ConsoleButton(image: NSImage(systemSymbolName: "paperclip",
                                              accessibilityDescription: StateLegend.attachTitle)!
                                 .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))!,
                               target: nil, action: nil)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 3
        translatesAutoresizingMaskIntoConstraints = false

        compose.isBordered = false
        compose.isBezeled = false
        compose.drawsBackground = false
        compose.focusRingType = .none
        compose.font = StateLegend.Face.message(12)  // your words: the sans (29 Sep 2026)
        compose.textColor = StateLegend.Lens.content.color
        // A plain attributed string, NOT through the mark composer: the
        // composer sets a baseline offset, and a placeholder on one baseline
        // with the typed words on another is "the text moves up a little
        // when you start typing" (15 Sep).
        compose.placeholderAttributedString = NSAttributedString(
            string: StateLegend.composePlaceholder,
            attributes: [.font: ChromeType.mono(ofSize: 11, weight: .regular),
                         .foregroundColor: StateLegend.Palette.faint])
        // NOT single-line mode: it trims the cell to the cap height and cut
        // the placeholder's ascenders and descenders ("text is cut off from
        // the hint", 15 Sep). The words wrap at the line's width and the
        // line grows downward with them (9 Dec, #816); it was one line that
        // scrolled sideways under the field.
        compose.lineBreakMode = .byWordWrapping
        compose.maximumNumberOfLines = Self.composeLineLimit
        compose.cell?.wraps = true
        compose.cell?.isScrollable = false
        compose.preferredMaxLayoutWidth = composeTextWidth
        compose.delegate = self
        compose.translatesAutoresizingMaskIntoConstraints = false

        attach.isBordered = false
        attach.restingInk = StateLegend.Lens.chrome.color
        attach.toolTip = StateLegend.attachTip
        attach.target = self
        attach.action = #selector(attachTapped)
        attach.translatesAutoresizingMaskIntoConstraints = false

        composeRow.translatesAutoresizingMaskIntoConstraints = false
        composeRow.addSubview(compose); composeRow.addSubview(attach)
        // The row's height is the line's height plus its padding, so one
        // line is the 22 points the row always was. The paperclip stays on
        // the first line while the row grows under it.
        composeHeight = compose.heightAnchor.constraint(equalToConstant: Self.composeOneLine)
        let firstLineCentre = (Self.composeOneLine + Self.composeRowPadding) / 2
        NSLayoutConstraint.activate([
            composeRow.widthAnchor.constraint(equalToConstant: Self.composeRowWidth),
            compose.leadingAnchor.constraint(equalTo: composeRow.leadingAnchor),
            compose.topAnchor.constraint(equalTo: composeRow.topAnchor, constant: Self.composeRowPadding / 2),
            compose.bottomAnchor.constraint(equalTo: composeRow.bottomAnchor, constant: -Self.composeRowPadding / 2),
            composeHeight,
            compose.trailingAnchor.constraint(equalTo: attach.leadingAnchor, constant: -8),
            attach.trailingAnchor.constraint(equalTo: composeRow.trailingAnchor),
            attach.centerYAnchor.constraint(equalTo: composeRow.topAnchor, constant: firstLineCentre),
            attach.widthAnchor.constraint(equalToConstant: 20),
            attach.heightAnchor.constraint(equalToConstant: 20),
        ])
        composeRow.isHidden = true
        addArrangedSubview(composeRow)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func attachTapped() { onAttach?() }

    /// For the drill: after it rewrites the line under the editor, the
    /// insertion point goes back after the last word, as a person's would be.
    func settleCaretForTesting() { compose.settleCaret() }

    /// Show the row and hand it the keys, or hide it when it is empty.
    func setComposing(_ on: Bool) {
        composeRow.isHidden = !(on || !compose.stringValue.isEmpty)
        // The panel may have just put a kept draft on the line.
        fitComposeHeight()
    }
    /// Whether the row is on screen: the panel shows the tray for it.
    var isComposeRowShown: Bool { !composeRow.isHidden }
    var composedText: String { compose.stringValue }
    func clearComposed() { compose.stringValue = ""; composeRow.isHidden = true; fitComposeHeight() }

    func apply(_ next: [String]) {
        guard next != fragments else { return }
        fragments = next
        for view in arrangedSubviews where view !== composeRow {
            removeArrangedSubview(view); view.removeFromSuperview()
        }
        for fragment in next {
            let row = ChipRow(fragment: fragment)
            row.onRemove = { [weak self] in self?.onRemove?(fragment) }
            // Chips above the row you type on: what is already in, then
            // what you are writing now.
            insertArrangedSubview(row, at: arrangedSubviews.count - 1)
            row.widthAnchor.constraint(equalToConstant: 348).isActive = true
        }
    }

    /// For the drill: the previews as drawn, not the full fragments handed in.
    var displayedNamesForTesting: [String] {
        arrangedSubviews.compactMap { ($0 as? ChipRow)?.displayName }
    }

    /// The stack's own count of CHIP rows, not counting the header. A view
    /// removed from the tree but left in the arrangement is invisible to
    /// `displayedNamesForTesting` and visible here, which is the difference
    /// the teardown fix is about.
    var arrangedSubviewCountForTesting: Int {
        arrangedSubviews.filter { $0 !== composeRow }.count
    }

    var removeButtonsForTesting: [ConsoleButton] {
        arrangedSubviews.compactMap { ($0 as? ChipRow)?.removeButton }
    }

    private final class ChipRow: NSView {
        var onRemove: (() -> Void)?
        let displayName: String
        let removeButton: ConsoleButton

        init(fragment: String) {
            displayName = Self.preview(fragment)
            removeButton = ConsoleButton(title: StateLegend.Glyph.denied,
                                         target: nil, action: nil)
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false

            // The paperclip is the one glyph here that is not from the state
            // legend: the legend's marks all mean something about a SESSION,
            // and a staged fragment is a fact about the message instead.
            // ONE label, mark and name together, so `ChromeType.line` centres
            // the ▣ on the name's cap line by measurement. It used to be its
            // own text field pinned with `centerY`, which centres two FRAMES —
            // ascender to descender — and left the mark visibly low. A mark in
            // its own view is a mark nobody is measuring.
            let name = NSTextField(labelWithString: "")
            let markRun = ChromeType.line("▣ ", font: ChromeType.mono(ofSize: 10, weight: .regular),
                                          color: StateLegend.Lens.chrome.color)
            let nameRun = NSAttributedString(
                string: displayName,
                attributes: [.font: ChromeType.mono(ofSize: 10.5, weight: .regular),
                             .foregroundColor: StateLegend.Lens.content.color])
            let composed = NSMutableAttributedString(attributedString: markRun)
            composed.append(nameRun)
            name.attributedStringValue = composed
            name.lineBreakMode = .byTruncatingMiddle
            name.maximumNumberOfLines = 1
            // Middle truncation, and it must actually happen: a long filename
            // otherwise stretches the row past the panel and the ✕ leaves the
            // screen — the control you need most when a drop was wrong.
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.translatesAutoresizingMaskIntoConstraints = false

            removeButton.isBordered = false
            removeButton.font = ChromeType.mono(ofSize: 10, weight: .medium)
            // The one control on the panel that already advertised itself (it
            // has carried a pointing hand since the tray shipped), so it is the
            // one that must not be the exception now there is a standard.
            removeButton.reink = { [weak removeButton] color in
                removeButton?.attributedTitle = NSAttributedString(
                    string: StateLegend.Glyph.denied,
                    attributes: [
                        .font: ChromeType.mono(ofSize: 10, weight: .medium),
                        .foregroundColor: color,
                    ])
            }
            removeButton.restingInk = StateLegend.Lens.chrome.color
            removeButton.target = self
            removeButton.action = #selector(removeTapped)
            removeButton.translatesAutoresizingMaskIntoConstraints = false

            addSubview(name); addSubview(removeButton)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 16),
                name.leadingAnchor.constraint(equalTo: leadingAnchor),
                name.centerYAnchor.constraint(equalTo: centerYAnchor),
                name.trailingAnchor.constraint(lessThanOrEqualTo: removeButton.leadingAnchor,
                                               constant: -6),
                removeButton.trailingAnchor.constraint(equalTo: trailingAnchor),
                removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
                removeButton.widthAnchor.constraint(equalToConstant: 16),
            ])
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func removeTapped() { onRemove?() }

        /// Paths keep the compact filename chip they have always had; prose
        /// gets its first line, cut, and a count of what is not shown. Core
        /// owns the rule (`FragmentPreview`) so a unit test can pin it; this
        /// is presentation only and the tray carries no kind tag.
        private static func preview(_ fragment: String) -> String {
            FragmentPreview.preview(fragment)
        }

        // The ✕ is a ConsoleButton and carries its own pointer tracking now
        // (PointerCursor); a cursor rect here never worked on this panel.
    }
}

/// The drop invitation: the whole surface, one sentence, shown only while a
/// drag is actually over the panel.
///
/// It covers the panel rather than joining the content stack on purpose. A
/// row appearing mid-drag would resize the window under the pointer, which
/// is reflow-on-hover — the same thing the collapsed strip's sticky note is
/// forbidden from doing, and worse here because the drag would land
/// somewhere other than where it was aimed.
final class DropOverlayView: NSView {
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        // The console surface at near-full opacity, so the card underneath
        // reads as covered rather than as competing with the message.
        layer?.backgroundColor = StateLegend.Palette.surface.withAlphaComponent(0.94).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = StateLegend.Palette.hairline.cgColor

        label.font = ChromeType.mono(ofSize: 11, weight: .medium)
        label.textColor = StateLegend.Lens.content.color
        label.alignment = .center
        // Wraps rather than clips. With both edges pinned, wrapping is what
        // turns "too long" into "two lines" instead of "cut off mid-word" —
        // the shipped sentence never needs it, and that is the point: the
        // layout stops depending on the sentence.
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.cell?.wraps = true
        label.cell?.usesSingleLineMode = false
        // The sentence may never set the panel's width.
        //
        // Pinning both edges stopped the text running off the side and handed
        // the problem to the other end of the same wire: a label that refuses to
        // be narrower than its own text, inside an overlay pinned to all four
        // edges of the panel, is a required FLOOR under the window's width. A
        // window whose content view carries one does not go below it whatever
        // frame it is handed — so the 40pt collapsed column came out 200pt wide,
        // measured, within an hour of the invitation shipping (16 Aug). Hiding
        // the overlay does not help: a hidden view still holds its constraints,
        // and the label keeps its last string forever.
        //
        // Dropping the resistance rather than clearing the string on hide: the
        // width must not depend on remembering to blank a label, and with
        // wrapping already on, "too narrow" resolves as more lines instead of a
        // wider panel. The panel sizes the label; the label never sizes the
        // panel.
        label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        // Pinned on BOTH sides, not centred against one. A single
        // greater-than-or-equal leading pin lets a label wider than the panel
        // grow off the right edge while its centre stays put, which is
        // precisely what shipped: the destination's name ran past the corner
        // radius with no way to read the end of it. Two pins plus wrapping
        // make an overflowing string impossible by construction rather than
        // by keeping the text short enough — the text can now be anything.
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// One fixed sentence, no destination name (ruled 16 Aug, from seeing it:
    /// "the message of the current agent is unnecessary in the drop screen
    /// and goes off the side").
    ///
    /// The name was here to catch a drop aimed at the wrong agent. In
    /// practice it could not do that job: the invitation covers the card, so
    /// the name it printed was the only identity on screen and there was
    /// nothing to check it against — an assertion, not a confirmation. The
    /// check that works is the one after the drop, where the chip sits under
    /// the card whose title names the agent, and the readback says what is
    /// riding before anything is sent.
    ///
    /// `target` is still taken and still required to be non-nil upstream: a
    /// drag with nowhere to go shows nothing at all, which is the part of the
    /// invitation that was ever load-bearing.
    func show(target: String) {
        label.stringValue = "Drop file for agent here"
        isHidden = false
    }

    var messageForTesting: String { label.stringValue }

    /// Force an arbitrary string in, so the drill can prove the CONSTRAINTS
    /// hold rather than proving the shipped wording happens to be short.
    func showForTesting(_ text: String) {
        label.stringValue = text
        isHidden = false
    }

    /// Does the text sit inside the panel, both edges? The ink, not the
    /// frame: a label frame can be clipped to bounds while the glyphs it
    /// draws still run past them.
    var textFitsForTesting: Bool {
        let ink = label.attributedStringValue.boundingRect(
            with: NSSize(width: label.bounds.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading])
        return label.frame.minX >= 0
            && label.frame.maxX <= bounds.width + 0.5
            && ink.width <= label.bounds.width + 0.5
    }

    /// Invisible to the mouse: an overlay that hit-tests would swallow the
    /// drag it exists to advertise.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
