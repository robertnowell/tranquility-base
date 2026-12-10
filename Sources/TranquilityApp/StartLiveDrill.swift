import AppKit
import TranquilityCore

/// The doors that start an agent's process, against a real harness.
///
/// Three live tests in the real app (2 and 3 Dec 2026) asked a person to
/// speak to an agent with no process, and the app recorded no such act in two
/// of them. So the proof must not depend on a person at the panel. This runs
/// each door through the app's own functions on an agent made for it:
///
/// 1. the function every way of opening the microphone calls starts the
///    process, and no terminal window opens (ruling 9, 2 Dec 2026);
/// 2. a reply to an agent with no process starts it, the words arrive, and no
///    terminal window opens;
/// 3. two taps on a stopped turn send the word "continue" one time;
/// 4. Go to Agent opens a terminal window, and nothing before it did;
/// 5. Go to Agent on a second agent changes that one window to it, and no
///    second window opens (ruled 9 Dec 2026).
///
/// Isolated the way `CloneLiveDrill` is: its own support directory, so its
/// own queue, launch receipts and tmux server. Terminal is the one thing it
/// shares with the person: acts 4 and 5 open one window and bring it to the
/// front three times, and the drill closes it. It starts one real agent four
/// times and a second one once, and sends three messages, so it costs
/// model calls and is run by hand: `scripts/test-start-live.sh`.
@MainActor
enum StartLiveDrill {
    struct Failure: Error { let message: String }

    static func run() async -> Bool {
        let env = ProcessInfo.processInfo.environment
        let support = QueueStore.supportDirectory.resolvingSymlinksInPath()
        guard env["VOICE_DISPATCH_SUPPORT_DIR"] != nil,
              // Foundation resolves /private/tmp to /tmp, so both spellings.
              ["/private/tmp/tb-start-drill-", "/tmp/tb-start-drill-"].contains(where: support.path.hasPrefix),
              // The project is NOT under a temporary root. Discovery leaves out
              // an agent whose directory the system reaps ("a drill, not an
              // agent"), and the start function then finds no conversation
              // file: the first three runs of this drill ended there.
              let directory = env["TB_START_DRILL_PROJECT"],
              URL(fileURLWithPath: directory).resolvingSymlinksInPath().path.hasPrefix(
                FileManager.default.homeDirectoryForCurrentUser.path
                    + "/Library/Caches/TranquilityBase/tb-start-drill-"),
              env["CLAUDE_CONFIG_DIR"] == nil else {
            print("FAIL an isolated support directory and project are required; run scripts/test-start-live.sh")
            return false
        }
        let delegate = AppDelegate()
        delegate.speakLaunchGreeting = { _, _ in }
        // The lines a failed run is read from. The app sets these at launch,
        // and this drill has no launch.
        Coordinator.trace = { Permissions.log("routing: \($0)") }
        SessionLauncher.trace = { Permissions.log("launcher: \($0)") }
        TmuxTransport.trace = { Permissions.log($0) }
        // Every tmux session this drill's private server ever held, so the
        // question "did a window open on one of them" covers each start.
        var paneNames: Set<String> = []
        defer {
            Tmux.run(["kill-server"], socket: Tmux.socketName)
            delegate.hud.hide()
        }
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else { throw Failure(message: message) }
            print("PASS \(message)")
        }
        func wait(for what: String, seconds: TimeInterval = 65,
                  _ condition: @MainActor () async throws -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if try await condition() { return }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            throw Failure(message: "Timed out waiting for \(what)")
        }
        func hasProcess(_ id: String) async -> Bool {
            await Task.detached {
                ((ClaudeAgentsCLI().sessions() ?? [])
                    + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                    .contains { $0.sessionId == id }
            }.value
        }
        func notePanes() async {
            let listed = await Task.detached {
                Tmux.run(["list-sessions", "-F", "#{session_name}"], socket: Tmux.socketName)
            }.value
            if case .success(let text) = listed {
                paneNames.formUnion(text.split(whereSeparator: \.isNewline).map(String.init))
            }
        }
        /// End the agent's process, as a restart of the Mac does.
        func endProcess(_ id: String) async throws {
            await notePanes()
            _ = await Task.detached { Tmux.run(["kill-server"], socket: Tmux.socketName) }.value
            try await wait(for: "the process to end") { await hasProcess(id) == false }
        }
        /// Terminal windows that show one of this drill's panes. Terminal
        /// titles a window with the command it ran, and the attach command
        /// carries the pane's name.
        func windowsOnOurPanes() async throws -> Int {
            await notePanes()
            // Only a name shaped the way the launcher makes one goes into a
            // script: "tb-" and eight hex digits.
            let names = paneNames.sorted().filter { name in
                name.hasPrefix("tb-") && name.count <= 64
                    && name.unicodeScalars.allSatisfy {
                        CharacterSet.alphanumerics.contains($0) || $0 == "-"
                    }
            }
            guard !names.isEmpty else { return 0 }
            let tests = names.map { "(name of w) contains \"\($0)\"" }.joined(separator: " or ")
            let script = """
                tell application "Terminal"
                  set found to 0
                  repeat with w in windows
                    -- A window that is closing answers with an error. It
                    -- shows nothing, so it is not counted.
                    try
                      if (count of tabs of w) > 0 then
                        if \(tests) then set found to found + 1
                      end if
                    end try
                  end repeat
                  return found as text
                end tell
                """
            guard case .success(let out) = await AppleScript.run(script: script, timeout: 10),
                  let count = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw Failure(message: "Terminal did not answer the count of windows")
            }
            return count
        }
        /// The agent's conversation file, found by its name. Not through
        /// discovery: the first full run counted 0 for a reply the
        /// coordinator had confirmed in the file one second before.
        func transcript(of id: String) -> String? {
            let projects = TranscriptArchive.projectsDirectory
            let folders = (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []
            return folders.map { projects.appendingPathComponent($0).appendingPathComponent(id + ".jsonl").path }
                .first { FileManager.default.fileExists(atPath: $0) }
        }
        /// How many times a person's message with exactly this text is in
        /// the agent's conversation file.
        ///
        /// A reply can carry what the person heard before it, as
        /// "[assistant]: … [user]: the words". The words are then the end
        /// of the message, so that form counts too.
        var lastSaid = ""
        func timesSaid(_ text: String, in id: String) -> Int {
            guard let path = transcript(of: id),
                  let data = FileManager.default.contents(atPath: path) else { return 0 }
            var count = 0
            for line in data.split(separator: UInt8(ascii: "\n")) {
                guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      row["type"] as? String == "user", row["isMeta"] as? Bool != true,
                      let message = row["message"] as? [String: Any] else { continue }
                let said: String
                if let plain = message["content"] as? String {
                    said = plain
                } else if let parts = message["content"] as? [[String: Any]] {
                    said = parts.compactMap { $0["text"] as? String }.joined()
                } else { continue }
                let words = said.trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty { lastSaid = words }
                if words == text || words.hasSuffix("[user]: " + text) { count += 1 }
            }
            return count
        }
        func send(_ text: String, to id: String, coordinator: Coordinator) async throws {
            let reply = try await coordinator.submitTypedReply(text: text, to: id)
            guard case .readyToSend(let utterance, _, _, _) = reply else {
                throw Failure(message: "The message was not prepared: \(reply)")
            }
            let outcome = try await coordinator.confirmAndSend(utteranceId: utterance)
            guard case .dispatched = outcome else {
                throw Failure(message: "The message was not confirmed in the conversation file: \(outcome)")
            }
        }

        let harness = ClaudeCodeAdapter().id
        let name = "Start drill agent"
        do {
            let store = try QueueStore()
            delegate.store = store
            // The reply's start door is the app's own function, as the app
            // gives it to its coordinator.
            let coordinator = Coordinator(
                store: store, attachments: .persistent(),
                startGone: { [weak delegate] id in
                    delegate?.startForReply(id) ?? .notGone("the drill is closing")
                })
            delegate.coordinator = coordinator

            // A real agent with one finished turn, so there is a
            // conversation to resume.
            let firstPane = try await Task.detached {
                try SessionLauncher.launch(directory: directory, launch: HarnessLaunch(harness: harness)).get()
            }.value
            paneNames.insert(firstPane.sessionName)
            let registered = await Task.detached {
                LaunchGreeting.awaitRegistration(directory: directory, excluding: [], matches: {
                    $0.registryTmux?.hasPrefix(firstPane.sessionName + ":") == true
                        && $0.registryTmux?.hasSuffix("." + firstPane.paneId) == true
                })
            }.value
            guard let id = registered else { throw Failure(message: "The agent did not register") }
            print("SESSION \(id)")
            _ = try LaunchGreeting.record(sessionId: id, directory: directory, line: name, store: store)
            try await send("ACCEPTANCE ONLY: Reply exactly TB_START_ONE. Do not use tools.",
                           to: id, coordinator: coordinator)
            print("PASS the agent holds a finished turn")
            try require(try await windowsOnOurPanes() == 0, "a new agent opened no terminal window")

            // 1. The function every way of opening the microphone calls: the
            // tap, the hold and hands-free all enter `beginCapture`. This act
            // called `startWhileYouSpeak` itself until 10 Dec 2026, so it
            // passed while the tap started nothing: the start was one line at
            // the hold's call site, and the drill went around it.
            try await endProcess(id)
            print("PASS the agent has no process")
            let began = Date()
            delegate.beginCapture(to: .session(id))
            try await wait(for: "the microphone door to start the process") { await hasProcess(id) }
            let startedIn = Date().timeIntervalSince(began)
            print(String(format: "PASS the microphone door started the process in %.1f s", startedIn))
            try await wait(for: "the start to end") { !ResumeGuard.isInFlight(id) }
            print(String(format: "PASS the start ended after %.1f s", Date().timeIntervalSince(began)))
            try require(try await windowsOnOurPanes() == 0,
                        "the start at the microphone opened no terminal window")

            // Act 1 puts nothing on screen. The other acts show the panel,
            // and act 4 brings one Terminal window to the front, so a run can
            // stop here when nobody was told to expect that.
            if env["TB_START_DRILL_QUIET"] != nil {
                print("Start live app: PASS (act 1 only)")
                return true
            }

            // 2. A reply to an agent with no process.
            try await endProcess(id)
            let replyBegan = Date()
            try await send("ACCEPTANCE ONLY: Reply exactly TB_START_TWO. Do not use tools.",
                           to: id, coordinator: coordinator)
            print(String(format: "PASS a reply started the process and arrived in %.1f s",
                         Date().timeIntervalSince(replyBegan)))
            try require(await hasProcess(id), "the agent has a process after the reply")
            let replies = timesSaid("ACCEPTANCE ONLY: Reply exactly TB_START_TWO. Do not use tools.", in: id)
            try require(replies == 1, "the reply is in the conversation file one time (counted \(replies); "
                        + "the last message there is: \(lastSaid.prefix(240)))")
            try await wait(for: "the reply's start to end") { !ResumeGuard.isInFlight(id) }
            try require(try await windowsOnOurPanes() == 0, "the start by a reply opened no terminal window")

            // 3. Two taps on a stopped turn, with no process.
            try await endProcess(id)
            let before = timesSaid("continue", in: id)
            delegate.continueStoppedTurn(id, name: name)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            delegate.continueStoppedTurn(id, name: name)
            try await wait(for: "the word continue to arrive", seconds: 90) {
                timesSaid("continue", in: id) > before
            }
            // The second word, if one was sent, lands within seconds of the
            // first: both waited for the same start.
            try await Task.sleep(nanoseconds: 12_000_000_000)
            let continues = timesSaid("continue", in: id) - before
            try require(continues == 1,
                        "two taps on a stopped turn sent the word continue one time (counted \(continues))")
            try await wait(for: "the tap's start to end") { !ResumeGuard.isInFlight(id) }
            try require(try await windowsOnOurPanes() == 0, "the start by a tap opened no terminal window")

            // 4. Go to Agent opens the terminal, and it is the first to.
            delegate.goToSession(id)
            try await wait(for: "Go to Agent to open a terminal window", seconds: 30) {
                try await windowsOnOurPanes() == 1
            }
            print("PASS Go to Agent opened one terminal window")

            // 5. One window for every agent (ruled 9 Dec 2026). Go to Agent
            // on a second agent changes the window that is open, and Go to
            // Agent on the first changes it back.
            guard let viewer = TerminalViewer.current() else {
                throw Failure(message: "The window Go to Agent opened was not recorded")
            }
            func clientSessions() async -> [String] {
                let listed = await Task.detached {
                    Tmux.run(["list-clients", "-F", "#{client_session}"], socket: Tmux.socketName)
                }.value
                guard case .success(let text) = listed else { return [] }
                return text.split(whereSeparator: \.isNewline).map(String.init)
            }
            func liveTerminalWindows() async throws -> Int {
                let script = """
                    tell application "Terminal"
                      set found to 0
                      repeat with w in windows
                        try
                          if (count of tabs of w) > 0 then set found to found + 1
                        end try
                      end repeat
                      return found as text
                    end tell
                    """
                guard case .success(let out) = await AppleScript.run(script: script, timeout: 10),
                      let count = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw Failure(message: "Terminal did not answer the count of windows")
                }
                return count
            }
            let firstSessions = await clientSessions()
            try require(firstSessions.count == 1, "one tmux client shows the first agent")
            let firstPaneName = firstSessions[0]
            let windowsWithOne = try await liveTerminalWindows()

            let secondPane = try await Task.detached {
                try SessionLauncher.launch(directory: directory, launch: HarnessLaunch(harness: harness)).get()
            }.value
            paneNames.insert(secondPane.sessionName)
            let secondRegistered = await Task.detached {
                LaunchGreeting.awaitRegistration(directory: directory, excluding: [id], matches: {
                    $0.registryTmux?.hasPrefix(secondPane.sessionName + ":") == true
                        && $0.registryTmux?.hasSuffix("." + secondPane.paneId) == true
                })
            }.value
            guard let secondId = secondRegistered else {
                throw Failure(message: "The second agent did not register")
            }
            print("SESSION \(secondId)")
            try require(try await liveTerminalWindows() == windowsWithOne,
                        "a second agent opened no terminal window")

            delegate.goToSession(secondId)
            try await wait(for: "the window to change to the second agent", seconds: 30) {
                await clientSessions() == [secondPane.sessionName]
            }
            print("PASS Go to Agent on a second agent changed the window to it")
            try require(TerminalViewer.current() == viewer, "it is the same window, with the same client")
            try require(try await liveTerminalWindows() == windowsWithOne,
                        "Go to Agent on a second agent opened no second window")

            delegate.goToSession(id)
            try await wait(for: "the window to change back to the first agent", seconds: 30) {
                await clientSessions() == [firstPaneName]
            }
            print("PASS Go to Agent on the first agent changed the window back")
            try require(try await liveTerminalWindows() == windowsWithOne,
                        "two agents and three presses left one window")

            // Close what this drill opened. Ending the panes ends the client
            // in the window; the window is then closed by its recorded id.
            _ = await Task.detached { Tmux.run(["kill-server"], socket: Tmux.socketName) }.value
            try await Task.sleep(nanoseconds: 1_500_000_000)
            _ = await AppleScript.run(script: """
                tell application "Terminal"
                  if (exists window id \(viewer.windowId)) then
                    if (count of tabs of window id \(viewer.windowId)) > 0 then
                      if not busy of selected tab of window id \(viewer.windowId) then close window id \(viewer.windowId)
                    end if
                  end if
                end tell
                """, timeout: 10)
            // The five acts are proven by now. This is the drill tidying up
            // after itself, so a count that fails is a note, not a failure.
            if let left = try? await windowsOnOurPanes() {
                print(left == 0 ? "PASS the drill closed the window it opened"
                                : "NOTE \(left) Terminal window of this drill is still open; close it by hand")
            } else {
                print("NOTE Terminal did not answer the last count; look for a window of this drill")
            }
            print("Start live app: PASS")
            return true
        } catch {
            print("Start live app: FAIL \(error)")
            return false
        }
    }
}
