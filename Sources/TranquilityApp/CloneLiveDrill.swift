import AppKit
import TranquilityCore

/// "Continue work with", through the app's own path, against a real harness.
///
/// The launch drills cover the pieces: a continuation with no handoff message
/// is filed, and the card names the clone. Nothing covered the path between
/// them, from the menu's action through a real launch to the registered id,
/// and that path is where a same-harness clone stayed outside its source's
/// folder for two weeks (16 Nov to 2 Dec 2026) with every drill green.
///
/// Isolated the way `SavedAccountsLiveDrill` is: its own support directory,
/// so its own queue, folders, names, launch receipts and tmux server. No
/// applicationDidFinishLaunching, microphone, updater or ownership lock. It
/// starts two real agents and sends one message, so it costs model calls and
/// is run by hand: `scripts/test-clone-live.sh`.
@MainActor
enum CloneLiveDrill {
    struct Failure: Error { let message: String }

    static func run() async -> Bool {
        let env = ProcessInfo.processInfo.environment
        let support = QueueStore.supportDirectory.resolvingSymlinksInPath()
        guard env["VOICE_DISPATCH_SUPPORT_DIR"] != nil,
              // Foundation resolves /private/tmp to /tmp, so both spellings.
              ["/private/tmp/tb-clone-drill-", "/tmp/tb-clone-drill-"].contains(where: support.path.hasPrefix),
              let directory = env["TB_CLONE_DRILL_PROJECT"],
              URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
                .hasPrefix(support.deletingLastPathComponent().path + "/"),
              env["CLAUDE_CONFIG_DIR"] == nil else {
            print("FAIL an isolated support directory and project are required; run scripts/test-clone-live.sh")
            return false
        }
        let delegate = AppDelegate()
        delegate.speakLaunchGreeting = { _, _ in }
        var panes: [TmuxPaneAddress] = []
        defer {
            // Only panes this drill launched on its private server are eligible.
            for pane in panes { Tmux.run(["kill-session", "-t", pane.sessionName], socket: pane.socketName) }
            if let records = try? LaunchRecoveryStore.shared.records() {
                for record in records where record.directory == directory {
                    if let name = record.paneSession { Tmux.run(["kill-session", "-t", name], socket: Tmux.socketName) }
                }
            }
            delegate.hud.hide()
        }
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else { throw Failure(message: message) }
            print("PASS \(message)")
        }
        func wait(for what: String, _ condition: @MainActor () throws -> Bool) async throws {
            let deadline = Date().addingTimeInterval(65)
            while Date() < deadline {
                if try condition() { return }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw Failure(message: "Timed out waiting for \(what)")
        }
        let sourceName = "Clone drill source"
        let harness = ClaudeCodeAdapter().id
        do {
            let store = try QueueStore()
            delegate.store = store
            let coordinator = Coordinator(store: store, attachments: .persistent())
            delegate.coordinator = coordinator
            delegate.wireSavedAccountActions()

            // A real source, with one message in its transcript: a fork of a
            // conversation nobody has spoken in has nothing to hold.
            let sourcePane = try await Task.detached {
                try SessionLauncher.launch(directory: directory, launch: HarnessLaunch(harness: harness)).get()
            }.value
            panes.append(sourcePane)
            let registered = await Task.detached {
                LaunchGreeting.awaitRegistration(directory: directory, excluding: [], matches: {
                    $0.registryTmux?.hasPrefix(sourcePane.sessionName + ":") == true
                        && $0.registryTmux?.hasSuffix("." + sourcePane.paneId) == true
                })
            }.value
            guard let sourceID = registered else { throw Failure(message: "The source did not register") }
            print("SESSION \(sourceID)")
            _ = try LaunchGreeting.record(sessionId: sourceID, directory: directory, line: sourceName, store: store)
            let reply = try await coordinator.submitTypedReply(
                text: "ACCEPTANCE ONLY: Reply exactly TB_CLONE_SOURCE. Do not use tools.", to: sourceID)
            guard case .readyToSend(let utterance, _, _, _) = reply else {
                throw Failure(message: "The source's message was not prepared")
            }
            guard case .dispatched = try await coordinator.confirmAndSend(utteranceId: utterance) else {
                throw Failure(message: "The source's message was not confirmed in its transcript")
            }
            print("PASS the source holds a message")

            // The source sits in a folder, as the user's would.
            delegate.hud.projects.update { $0.create(name: "Clone drill", with: [sourceID], id: "clone-drill") }
            try require(delegate.hud.projects.current.folder(of: sourceID)?.id == "clone-drill",
                        "the source is in a folder")

            // The menu's own action.
            let known = Set(try LaunchRecoveryStore.shared.records().map(\.id))
            delegate.hud.onContinueWork?(sourceID, sourceName, harness)

            // The card, before the clone has an id.
            try await wait(for: "the clone's card") {
                delegate.hud.panel != nil && delegate.hud.titleLabel.stringValue.contains("\(sourceName) 2")
            }
            print("PASS the card opens on the clone's name: \(delegate.hud.titleLabel.stringValue)")
            try require(delegate.hud.bodyLabel.stringValue.contains("\u{201C}\(sourceName)\u{201D}"),
                        "the card names the agent it continues: \(delegate.hud.bodyLabel.stringValue)")

            var bound: LaunchRecoveryRecord?
            try await wait(for: "the clone to register") {
                bound = try LaunchRecoveryStore.shared.records().first {
                    !known.contains($0.id) && $0.state == "bound" && $0.sessionID != nil
                }
                return bound != nil
            }
            guard let cloneID = bound?.sessionID else { throw Failure(message: "The clone has no id") }
            print("SESSION \(cloneID)")
            try require(cloneID != sourceID, "the clone registers under a new id")
            try require(coordinator.attachments.staged(for: cloneID).isEmpty,
                        "the clone is a native fork: no handoff message waits to be sent")

            // What the two weeks were missing.
            try await wait(for: "the clone to join the folder") {
                delegate.hud.projects.current.folder(of: cloneID)?.id == "clone-drill"
            }
            print("PASS the clone joins its source's folder")
            try require(delegate.hud.projects.current.memberCount(of: "clone-drill") == 2,
                        "the folder holds the source and the clone")
            try await wait(for: "the clone's name") {
                AgentNameStore.shared.current.name(for: cloneID) != nil
            }
            try require(AgentNameStore.shared.current.name(for: cloneID) == "\(sourceName) 2",
                        "the clone keeps the name its card showed")
            try require(AgentNameStore.shared.current.name(for: sourceID) == nil,
                        "the source is not renamed")
            print("Clone live app: PASS")
            return true
        } catch {
            print("Clone live app: FAIL \(error)")
            return false
        }
    }
}
