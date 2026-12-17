import AppKit
import TranquilityCore

/// Real tiles and pointer actions, isolated from the running application's services.
@MainActor
enum SavedAccountsDrill {
    static func run() async -> Bool {
        let support = QueueStore.supportDirectory.resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard ProcessInfo.processInfo.environment["VOICE_DISPATCH_SUPPORT_DIR"] != nil,
              support.path.hasPrefix(temporary + "/") else {
            print("FAIL saved-account UI requires an isolated temporary support directory")
            return false
        }
        var checks: [(String, Bool)] = []
        func check(_ name: String, _ passed: Bool) { checks.append((name, passed)) }
        let original = StatusHUD.agentTiles()
        check("one account retains original label", !original.contains { $0.name == "Claude · Main" })
        let grid = AgentGridRow(width: 600, agents: original, selected: ClaudeCodeAdapter().id)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Saved account UI drill"
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 160))
        content.addSubview(grid)
        grid.leadingAnchor.constraint(equalTo: content.leadingAnchor).isActive = true
        grid.topAnchor.constraint(equalTo: content.topAnchor).isActive = true
        window.contentView = content
        defer { window.orderOut(nil) }
        do {
            let account = SavedAccount(label: "Work", configDirectory: support.appendingPathComponent("profile").path,
                                       directory: support.appendingPathComponent("work-project").path)
            try SavedAccountStore.shared.save(account)
            let updated = StatusHUD.agentTiles()
            grid.update(agents: updated, selected: account.id)
            let buttons = grid.subviews.compactMap { $0 as? NSButton }
            check("new account creates a real tile", buttons.count == original.count + 1)
            check("both saved accounts are named", updated.contains { $0.name.hasPrefix("Claude · Main") }
                  && updated.contains { $0.name.hasPrefix("Claude · Work") })
            var picked: String?
            grid.onSelect = { picked = $0; AgentDefaults.defaultTarget = $0 }
            buttons.first { $0.identifier?.rawValue == account.id }?.performClick(nil)
            check("pointer selects the account ID", picked == account.id && AgentDefaults.defaultTarget == account.id)
            check("default retains integration kind", AgentDefaults.defaultHarness == ClaudeCodeAdapter().id)
            let destinations = AgentHandoff.destinations(ready: updated)
            check("continue choices distinguish same-backend accounts", destinations.contains { $0.id == account.id && $0.harness == ClaudeCodeAdapter().id }
                && destinations.contains { $0.id == ClaudeCodeAdapter().id })
            let hud = StatusHUD()
            hud.onOpenSettingsTab = { [weak hud] tab in
                hud?.showSettings(voices: [], roster: [], note: "", tab: tab)
            }
            check("startup grid accepts all saved accounts", hud.agentGridDrill())
            hud.hide()
            let editable = NSTextField(string: "command --setting=value")
            editable.isEditable = true
            check("editable command punctuation is content", StatusHUD.uncomposedChromeMarks(editable).isEmpty)
            editable.isEditable = false
            check("uncomposed label punctuation still fails", !StatusHUD.uncomposedChromeMarks(editable).isEmpty)
            editable.attributedStringValue = ChromeType.line(editable.stringValue,
                font: StateLegend.Face.chrome(9), color: StateLegend.Palette.ink, tracking: 1.1)
            check("composed label punctuation passes", StatusHUD.uncomposedChromeMarks(editable).isEmpty)
            try AccountPresentationStore.shared.update(ClaudeCodeAdapter().id) {
                $0.state = .signedIn; $0.email = "personal@example.test"; $0.organization = "personal-org"
            }
            try AccountPresentationStore.shared.update(account.id) {
                $0.state = .signedIn; $0.email = "work@example.test"; $0.organization = "work-org"
            }
            try SessionAccountStore.shared.bind("hover-work", targetID: account.id, root: account.root)
            try SessionAccountStore.shared.bind("hover-main", targetID: ClaudeCodeAdapter().id,
                                                root: SavedAccountStore.defaultRoot)
            // The saved account is the default, but the second row belongs to Main.
            let hoverRows = ["hover-work", "hover-main"].map {
                SessionRow(id: $0, name: $0, aux: SessionRow.shortId($0), lamp: .ready,
                           harness: ClaudeCodeAdapter().id)
            }
            let hoverHUD = StatusHUD()
            hoverHUD.showIdle(rows: hoverRows)
            hoverHUD.panel?.contentView?.layoutSubtreeIfNeeded()
            let shown = hoverHUD.shownGridRowViews
            shown.forEach { $0.setHovered(true) }
            // Wait for the off-main metadata read, not for an authentication command.
            for _ in 0..<100 {
                if shown.allSatisfy({ $0.harnessMark.toolTip != nil }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let workRow = shown.first { $0.identifier?.rawValue == "hover-work" }
            let mainRow = shown.first { $0.identifier?.rawValue == "hover-main" }
            check("agent icon shows its bound saved email",
                  workRow?.harnessMark.toolTip == "Claude Code\nwork@example.test")
            check("main agent icon shows its email despite a different default",
                  mainRow?.harnessMark.toolTip == "Claude Code\npersonal@example.test")
            check("agent row exposes the same account email",
                  workRow?.toolTip?.contains("work@example.test") == true)
            check("account icon retains its visible hover geometry",
                  workRow?.harnessMark.frame.width ?? 0 > 0
                  && workRow?.harnessMark.alphaValue ?? 0 > 0)
            hoverHUD.hide()
            let pending = SavedAccount(label: "Work setup · work@example.test",
                                       configDirectory: support.appendingPathComponent("pending").path)
            try SavedAccountStore.shared.save(pending)
            try AccountPresentationStore.shared.update(pending.id) { $0.state = .signedOut }
            let named = StatusHUD.agentTiles()
            check("main menu shows its verified email", named.contains { $0.id == ClaudeCodeAdapter().id && $0.name == "Claude · personal@example.test" })
            check("unfinished setup names its signed-out state", named.contains { $0.id == pending.id && $0.name.contains("Not signed in") })
            check("unfinished setup cannot appear ready", named.first { $0.id == pending.id }?.standing.isReady == false)
            let manager = AccountsWindow()
            var action: (String, String)?
            manager.onAction = { action = ($0, $1) }
            manager.actionButtons.first { $0.identifier?.rawValue == "signin:" + pending.id }?.performClick(nil)
            check("sign-in action keeps the selected account", action?.0 == "signin" && action?.1 == pending.id)
            check("each account offers removal", manager.actionButtons.filter { $0.identifier?.rawValue.hasPrefix("remove:") == true }.count == 3)
            check("account management offers adding", manager.actionButtons.contains { $0.identifier?.rawValue == "add:" })
            check("account management offers rename", manager.actionButtons.contains { $0.identifier?.rawValue == "rename:" + account.id })
            manager.window?.orderFront(nil)
            try await Task.sleep(for: .milliseconds(250))
            manager.window?.layoutIfNeeded()
            manager.window?.contentView?.layoutSubtreeIfNeeded()
            check("account actions have visible bounds", manager.actionButtons.allSatisfy {
                $0.frame.width > 0 && $0.frame.height > 0 && $0.window?.isVisible == true
            })
            if let view = manager.window?.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: support.appendingPathComponent("account-management.png"))
            }
            await capture(manager.window, to: support.appendingPathComponent("account-management.png"))
            try AccountPresentationStore.shared.update(pending.id) { $0.hidden = true }
            manager.reload()
            check("removed account leaves new-agent choices", !StatusHUD.agentTiles().contains { $0.id == pending.id })
            check("removed account can be restored", manager.actionButtons.contains { $0.identifier?.rawValue == "restore:" + pending.id })
            check("removed account retains its profile", SavedAccountStore.shared.account(pending.id) != nil)
            manager.window?.orderOut(nil)
            var manageRequested = false
            hud.onManageAccounts = { manageRequested = true }
            hud.showSettings(voices: [], roster: [], note: "", tab: .agents)
            try await Task.sleep(for: .milliseconds(250))
            hud.panel?.contentView?.layoutSubtreeIfNeeded()
            check("Settings account control is visible", !hud.manageAccountsButton.isHidden
                  && hud.manageAccountsButton.window?.isVisible == true
                  && hud.manageAccountsButton.frame.height > 0)
            check("saved account keeps its native command fixed", hud.launchRow.isHidden)
            check("saved account shows its own stored directory", hud.directoryRow.input.stringValue == account.directory)
            if hud.directoryRow.input.stringValue != account.directory {
                print("Directory fixture expected \(account.directory ?? "nil"), displayed \(hud.directoryRow.input.stringValue)")
            }
            hud.showAgentFields(for: ClaudeCodeAdapter().id)
            check("main account retains its editable command", !hud.launchRow.isHidden
                  && hud.launchRow.input.stringValue == AgentDefaults.load(for: ClaudeCodeAdapter().id))
            hud.showAgentFields(for: account.id)
            if let view = hud.panel?.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: support.appendingPathComponent("account-settings.png"))
            }
            await capture(hud.panel, to: support.appendingPathComponent("account-settings.png"))
            hud.manageAccountsButton.performClick(nil)
            check("Settings exposes account management", manageRequested)
            hud.hide()
            window.orderFront(nil)
            window.layoutIfNeeded()
            check("all account tiles have usable bounds", buttons.allSatisfy { $0.frame.width > 0 && $0.frame.height > 0 && $0.frame.maxX <= grid.bounds.width + 1 })
            if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: support.appendingPathComponent("account-grid.png"))
            }
        } catch { check("account setup fixture", false); print(error.localizedDescription) }
        for (name, passed) in checks { print("\(passed ? "PASS" : "FAIL") \(name)") }
        return checks.allSatisfy(\.1)
    }

    /// Layer-backed windows need a window-server capture for visual evidence.
    /// Opt-in because CI does not hold screen recording permission.
    private static func capture(_ window: NSWindow?, to url: URL) async {
        guard ProcessInfo.processInfo.environment["TB_ACCOUNT_CAPTURE"] == "1",
              let window else { return }
        let number = window.windowNumber
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(number), url.path]
            do { try process.run(); process.waitUntilExit() }
            catch { print("Account screenshot unavailable: \(error.localizedDescription)") }
        }.value
    }
}
