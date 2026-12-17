import AppKit
import TranquilityCore

/// The same account management surface opens from Settings and the menu bar.
@MainActor
final class AccountsWindow: NSWindowController {
    var onAction: ((String, String) -> Void)?
    var onRefresh: (() -> Void)?
    private let rows = NSStackView()
    private var timer: Timer?
    private(set) var actionButtons: [NSButton] = []

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 570),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Accounts"
        window.minSize = NSSize(width: 620, height: 400)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        let content = NSView()
        window.contentView = content
        let heading = NSTextField(labelWithString: "Claude accounts")
        heading.font = .systemFont(ofSize: 23, weight: .semibold)
        let note = NSTextField(wrappingLabelWithString: "Choose the account for new agents. Existing conversations keep their original account.")
        note.textColor = .secondaryLabelColor
        let controls = NSStackView(views: [button("Add account…", "add", ""),
                                           button("Import existing…", "import", ""),
                                           button("Refresh sign-in", "refresh", "")])
        controls.orientation = .horizontal; controls.spacing = 10
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let document = AccountsDocument()
        scroll.documentView = document
        rows.orientation = .vertical; rows.alignment = .leading; rows.spacing = 22
        document.addSubview(rows)
        for view in [heading, note, controls, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        document.translatesAutoresizingMaskIntoConstraints = false
        rows.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            note.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            note.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            controls.topAnchor.constraint(equalTo: note.bottomAnchor, constant: 18),
            controls.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 24),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rows.topAnchor.constraint(equalTo: document.topAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -12),
            rows.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        window.center()
        reload()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        onRefresh?()
        timer?.invalidate()
        timer = Timer.scheduledTimer(timeInterval: 5, target: self,
                                     selector: #selector(refreshIfVisible), userInfo: nil, repeats: true)
    }

    @objc private func refreshIfVisible() {
        guard window?.isVisible == true else { timer?.invalidate(); return }
        onRefresh?()
    }

    private func button(_ title: String, _ action: String, _ id: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(performAccountAction(_:)))
        button.bezelStyle = .rounded
        button.identifier = NSUserInterfaceItemIdentifier(action + ":" + id)
        actionButtons.append(button)
        return button
    }
    @objc private func performAccountAction(_ sender: NSButton) {
        let parts = (sender.identifier?.rawValue ?? "").split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return }
        onAction?(String(parts[0]), String(parts[1]))
    }

    func reload() {
        for view in rows.arrangedSubviews { rows.removeArrangedSubview(view); view.removeFromSuperview() }
        actionButtons.removeAll { !["add:", "import:", "refresh:"].contains($0.identifier?.rawValue ?? "") }
        let observations = AccountPresentationStore.shared.all()
        let accounts = [(ClaudeCodeAdapter().id, "Main")] + SavedAccountStore.shared.all().map { ($0.id, $0.label) }
        for (id, label) in accounts.sorted(by: { !(observations[$0.0]?.hidden ?? false) && (observations[$1.0]?.hidden ?? false) }) {
            let observation = observations[id] ?? AccountPresentation()
            let row = NSStackView()
            row.orientation = .vertical; row.alignment = .leading; row.spacing = 7
            let title = NSTextField(wrappingLabelWithString: observation.displayName(label: label))
            title.font = .systemFont(ofSize: 17, weight: .semibold)
            title.isSelectable = true
            row.addArrangedSubview(title)
            var status = observation.hidden ? "Removed from account choices" : observation.status
            if !observation.hidden && AgentDefaults.defaultTarget == id { status += " · Default for new agents" }
            let state = NSTextField(wrappingLabelWithString: status)
            state.textColor = observation.state == .attention ? .systemOrange : .secondaryLabelColor
            row.addArrangedSubview(state)
            if observation.email == nil {
                let unknown = NSTextField(labelWithString: "No verified email. Sign in to identify this account.")
                unknown.textColor = .secondaryLabelColor; row.addArrangedSubview(unknown)
            }
            if let duplicate = accounts.first(where: {
                $0.0 != id && !(observations[$0.0]?.hidden ?? false)
                    && observation.matches(observations[$0.0] ?? AccountPresentation())
            }), !observation.hidden {
                let warning = NSTextField(wrappingLabelWithString: "This login also appears as \(duplicate.1). You can remove the extra entry.")
                warning.textColor = .systemOrange; row.addArrangedSubview(warning)
            }
            let actions: [NSButton]
            if observation.hidden {
                actions = [button("Restore account", "restore", id)]
            } else {
                let use = button("Make default", "default", id)
                use.isEnabled = AgentDefaults.defaultTarget != id && observation.state == .signedIn
                actions = [button(observation.state == .signedIn ? "Sign in again…" : "Sign in…", "signin", id),
                           use, button("Rename…", "rename", id), button("Remove…", "remove", id)]
            }
            let controls = NSStackView(views: actions)
            controls.orientation = .horizontal; controls.spacing = 8
            row.addArrangedSubview(controls)
            rows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            title.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
            state.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
        }
    }
}

private final class AccountsDocument: NSView {
    override var isFlipped: Bool { true }
}
