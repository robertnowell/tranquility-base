import AppKit
import TranquilityCore

extension AppDelegate {
    func wireSavedAccountActions() {
        hud.onNewSession = { [weak self] in self?.newSession() }
        hud.onNewAccountSession = { [weak self] id in self?.newSession(targetID: id) }
        hud.onManageAccounts = { [weak self] in self?.manageSavedAccounts() }
        hud.onAccountSignIn = { [weak self] id in self?.signInSavedAccount(id) }
        hud.onRefreshAccounts = { [weak self] in self?.refreshAccountIdentities() }
        if accountActivationObserver == nil {
            accountActivationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshAccountIdentities() }
                }
        }
        refreshAccountIdentities()
        hud.onRecoverLaunches = { [weak self] in self?.recoverSavedLaunches() }
        hud.onContinueWork = { [weak self] id, name, harness in
            self?.continueWork(from: id, name: name, to: harness)
        }
        // Every ready agent whose start can carry the fragment. crobot begins
        // on its own compose page, which takes a repository and not words, so
        // the handoff would arrive empty; it is not offered.
        hud.handoffDestinations = { [weak self] in
            AgentHandoff.destinations(ready: StatusHUD.agentTiles()) { harness in
                guard let provider = self?.providerRegistry?.provider(harness) else { return true }
                return provider.composeURL(for: Brief(prompt: "")) == nil
            }
        }
    }

    @objc func manageSavedAccounts() {
        if accountsWindow == nil {
            let window = AccountsWindow()
            window.onAction = { [weak self] action, id in self?.accountAction(action, id: id) }
            window.onRefresh = { [weak self] in self?.refreshAccountIdentities() }
            accountsWindow = window
        }
        accountsWindow?.reload()
        accountsWindow?.present()
    }

    func refreshAccountIdentities() {
        guard !accountRefreshInProgress else { return }
        accountRefreshInProgress = true
        Task.detached(priority: .utility) { [weak self] in
            AccountPresentationStore.shared.refresh()
            await MainActor.run {
                guard let self else { return }
                self.accountRefreshInProgress = false
                self.accountsWindow?.reload()
                self.hud.refreshAccountChoices()
            }
        }
    }

    func signInSavedAccount(_ id: String) {
        if let account = SavedAccountStore.shared.account(id) {
            openShell(account.scopedCommand(account.signInCommand), in: AgentDefaults.directory(for: id))
        } else if id == ClaudeCodeAdapter().id {
            let removed = (["CLAUDE_CONFIG_DIR"] + SavedAccount.authenticationOverrides)
                .map { "-u \($0)" }.joined(separator: " ")
            let address = AccountPresentationStore.shared.value(id).email
                .map { " --email \(SessionLauncher.shellQuoted($0))" } ?? ""
            openShell("env \(removed) claude auth login --claudeai" + address,
                      in: AgentDefaults.directory(for: id))
        }
    }

    func accountAction(_ action: String, id: String) {
        switch action {
        case "add": addSavedAccount(importing: false)
        case "import": addSavedAccount(importing: true)
        case "refresh": refreshAccountIdentities()
        case "signin": signInSavedAccount(id)
        case "default":
            AgentDefaults.defaultTarget = id
            accountChoicesChanged()
        case "rename":
            let alert = NSAlert()
            alert.messageText = "Rename account"
            alert.informativeText = "The verified email stays visible beside this name."
            let input = NSTextField(string: AccountPresentationStore.shared.value(id).nickname
                ?? SavedAccountStore.shared.account(id)?.label ?? "Main")
            input.frame = NSRect(x: 0, y: 0, width: 320, height: 26)
            alert.accessoryView = input
            alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            updateAccountPreference(id) { $0.nickname = name.isEmpty ? nil : name }
        case "remove":
            let label = SavedAccountStore.shared.account(id)?.label ?? "Main"
            let name = AccountPresentationStore.shared.value(id).displayName(label: label)
            let alert = NSAlert()
            alert.messageText = "Remove \(name) from account choices?"
            alert.informativeText = "Existing conversations keep their account and history. This does not sign out the CLI. You can restore this entry here."
            alert.addButton(withTitle: "Remove from choices"); alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            updateAccountPreference(id) { $0.hidden = true }
        case "restore": updateAccountPreference(id) { $0.hidden = false }
        default: break
        }
    }

    private func updateAccountPreference(_ id: String, change: @escaping @Sendable (inout AccountPresentation) -> Void) {
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try AccountPresentationStore.shared.update(id, change)
                await MainActor.run { self?.accountChoicesChanged() }
            } catch { await MainActor.run { self?.hud.showResult(error.localizedDescription) } }
        }
    }

    private func accountChoicesChanged() {
        let choices = StatusHUD.agentTiles()
        if !choices.contains(where: { $0.id == AgentDefaults.defaultTarget }) {
            AgentDefaults.defaultTarget = choices.first(where: {
                $0.standing.isReady && (SavedAccountStore.shared.backend($0.id) != ClaudeCodeAdapter().id
                    || AccountPresentationStore.shared.value($0.id).state == .signedIn)
            })?.id ?? CodexAdapter().id
        }
        accountsWindow?.reload()
        hud.refreshAccountChoices()
        hud.onDefaultHarnessChanged?()
    }

    private func addSavedAccount(importing: Bool) {
        let name = NSAlert()
        name.messageText = importing ? "Import account" : "Add account"
        name.informativeText = "Give this account a name. Its email appears after sign-in."
        let input = NSTextField(string: "")
        input.placeholderString = "Work or Personal"
        input.frame = NSRect(x: 0, y: 0, width: 320, height: 26)
        name.accessoryView = input
        name.addButton(withTitle: importing ? "Choose profile…" : "Continue to sign-in")
        name.addButton(withTitle: "Cancel")
        guard name.runModal() == .alertFirstButtonReturn else { return }
        let typed = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = typed.isEmpty ? "New account" : typed
        let id = UUID().uuidString.lowercased()
        let root: URL
        if importing {
            let picker = NSOpenPanel()
            picker.message = "Choose the existing account’s configuration folder."
            picker.canChooseFiles = false; picker.canChooseDirectories = true
            picker.showsHiddenFiles = true; picker.allowsMultipleSelection = false
            guard picker.runModal() == .OK, let selected = picker.url else { return }
            root = selected
        } else {
            root = QueueStore.supportDirectory.appendingPathComponent("agent-profiles").appendingPathComponent(id)
        }
        let account = SavedAccount(id: id, label: label, configDirectory: root.path)
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                var account = account
                if importing {
                    let identity = try SavedAccountIdentity.read(account: account)
                    var observed = AccountPresentation()
                    observed.state = .signedIn; observed.email = identity.email; observed.organization = identity.organization
                    if let existing = AccountPresentationStore.shared.all().first(where: { observed.matches($0.value) && !$0.value.hidden }) {
                        let label = SavedAccountStore.shared.account(existing.key)?.label ?? "Main"
                        throw AccountConfigurationError.invalid("That login is already saved as \(label). Use its existing entry.")
                    }
                    account.email = identity.email; account.organization = identity.organization
                } else {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                           attributes: [.posixPermissions: 0o700])
                }
                try SavedAccountStore.shared.save(account)
                try account.installIntegration()
                ClaudeAgentsCLI.invalidate()
                await MainActor.run {
                    guard let self else { return }
                    self.accountsWindow?.reload()
                    self.refreshAccountIdentities()
                    if !importing { self.signInSavedAccount(id) }
                }
            } catch { await MainActor.run { self?.hud.showResult(error.localizedDescription) } }
        }
    }

    @objc func recoverSavedLaunches() {
        let attachments = coordinator?.attachments
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let records = try LaunchRecoveryStore.shared.records().filter { $0.state != "bound" && $0.state != "discarded" }
                ClaudeAgentsCLI.invalidate()
                let sessions = ClaudeAgentsCLI().sessions() ?? []
                for record in records {
                    let matches = sessions.filter { LaunchRecoveryStore.matches($0, record: record) }
                    guard matches.count == 1, let session = matches.first else { continue }
                    attachments?.adopt(stagingKey: record.id, asSession: session.sessionId)
                    // A previously typed instruction is restored as a draft, never auto-sent.
                    if let instruction = record.instruction, !instruction.isEmpty {
                        attachments?.stage(instruction, session: session.sessionId)
                    }
                    guard attachments?.persistenceError == nil else {
                        throw AccountConfigurationError.invalid("Could not save the recovered draft.")
                    }
                    try LaunchRecoveryStore.shared.update(record.id) { $0.sessionID = session.sessionId; $0.state = "bound" }
                    await MainActor.run {
                        guard let self else { return }
                        if let store = self.store {
                            _ = try? LaunchGreeting.record(sessionId: session.sessionId, directory: record.directory,
                                                          line: "Your pending draft is ready.", voice: nil, store: store)
                        }
                        self.activeConversation = (session.sessionId, (record.directory as NSString).lastPathComponent, record.directory)
                        self.refreshDropTarget()
                        self.hud.showResult("Recovered your draft. Review it before sending.")
                    }
                    return
                }
                await MainActor.run {
                    guard self != nil else { return }
                    let alert = NSAlert()
                    alert.messageText = "Pending launch recovery"
                    alert.informativeText = records.isEmpty
                        ? "No unbound launches were found. Saved delivery receipts remain available for inspection."
                        : "The original session could not be identified yet. Your drafts are retained. No new session was started and nothing was resent."
                    alert.addButton(withTitle: "Show saved recovery files")
                    if !records.isEmpty { alert.addButton(withTitle: "Discard all \(records.count) pending drafts") }
                    alert.addButton(withTitle: "Done")
                    let action = alert.runModal()
                    if action == .alertFirstButtonReturn {
                        NSWorkspace.shared.activateFileViewerSelecting([LaunchRecoveryStore.shared.fileURL])
                    } else if !records.isEmpty, action == .alertSecondButtonReturn {
                        Task.detached {
                            for record in records {
                                attachments?.clearStaged(session: record.id)
                                guard attachments?.persistenceError == nil else { return }
                                try? LaunchRecoveryStore.shared.update(record.id) { $0.state = "discarded"; $0.instruction = nil }
                            }
                        }
                    }
                }
            } catch { await MainActor.run { self?.hud.showResult(error.localizedDescription) } }
        }
    }
}
