import AppKit
import TranquilityCore

/// Native acceptance for the row -> start -> account refusal -> stored card path.
/// Only audio playback is replaced. No showMessage hook or rendered-message fixture.
@MainActor
enum RefusedTapDrill {
    struct Failure: Error { let message: String }

    final class HeldSpeech: SpeechProvider, @unchecked Sendable {
        let name = "acceptance-silent"
        let isConfigured = true
        var isSpeaking: Bool { false }
        func speak(_ text: SanitizedSpokenText,
                   onWord: (@Sendable (Range<Int>) -> Void)?) async throws {
            // Keep the real card on stage until its pixels and identity are checked.
            try await Task.sleep(nanoseconds: 60_000_000_000)
        }
        func stop() {}
    }

    static func run() async -> Bool {
        let env = ProcessInfo.processInfo.environment
        let support = QueueStore.supportDirectory.resolvingSymlinksInPath()
        guard env["VOICE_DISPATCH_SUPPORT_DIR"] != nil,
              ["/private/tmp/tb-refused-tap-", "/tmp/tb-refused-tap-"].contains(where: support.path.hasPrefix),
              let directory = env["TB_REFUSED_TAP_PROJECT"],
              directory.hasPrefix(NSHomeDirectory() + "/Library/Caches/TranquilityBase/tb-refused-tap-"),
              let output = env["TB_REFUSED_TAP_OUTPUT"] else {
            print("FAIL run scripts/test-refused-tap.sh with isolated support and project directories")
            return false
        }
        let delegate = AppDelegate()
        Track.suppressed = true
        Coordinator.trace = { Permissions.log("routing: \($0)") }
        SessionLauncher.trace = { Permissions.log("launcher: \($0)") }
        defer {
            delegate.announceTask?.cancel()
            delegate.hud.hide()
        }
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else { throw Failure(message: message) }
            print("PASS \(message)")
        }
        func wait(_ condition: @MainActor () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(45)
            while Date() < deadline {
                if condition() { return }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw Failure(message: "Timed out waiting for the real tap path")
        }
        func snapshot(_ name: String) throws {
            guard let data = delegate.hud.poseSnapshot() else {
                throw Failure(message: "The native panel produced no pixels")
            }
            try data.write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
        }
        func findRow(_ view: NSView, id: String) -> GridRowView? {
            if let row = view as? GridRowView, row.identifier?.rawValue == id { return row }
            return view.subviews.lazy.compactMap { findRow($0, id: id) }.first
        }
        do {
            let fm = FileManager.default
            try fm.createDirectory(atPath: output, withIntermediateDirectories: true)
            let root = support.appendingPathComponent("empty-account")
            let project = root.appendingPathComponent("projects/acceptance")
            try fm.createDirectory(at: project, withIntermediateDirectories: true)
            var account = SavedAccount(label: "Tap acceptance", configDirectory: root.path)
            // Even a host keychain fallback must refuse before it can launch a process.
            account.email = "no-login@tap-acceptance.invalid"
            try SavedAccountStore.shared.save(account)
            let store = try QueueStore()
            delegate.store = store
            delegate.coordinator = Coordinator(store: store,
                summarizer: SummarizerChain(providers: []),
                speech: SpeechChain(preferred: nil, fallback: HeldSpeech()))
            // Same callbacks as normal app launch. Everything after them is production.
            delegate.hud.onGoToSession = { [weak delegate] in delegate?.goToSession($0) }
            delegate.hud.onPickWaiting = { [weak delegate] in delegate?.announceNext(only: $0) }

            let id = UUID().uuidString.lowercased()
            let name = "Refused tap acceptance"
            let message = "The stored message survived the refused start. Can you review the findings?"
            let transcript = project.appendingPathComponent(id + ".jsonl")
            let rows: [[String: Any]] = [
                ["type": "user", "sessionId": id, "cwd": directory,
                 "timestamp": ISO8601DateFormatter().string(from: Date()),
                 "message": ["role": "user", "content": "Prepare the findings."]],
                ["type": "assistant", "sessionId": id, "cwd": directory,
                 "timestamp": ISO8601DateFormatter().string(from: Date()),
                 "message": ["role": "assistant", "content": [["type": "text", "text": message]]]],
                ["type": "ai-title", "sessionId": id, "aiTitle": name],
            ]
            let text = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
            try text.write(to: transcript, atomically: true, encoding: .utf8)
            try SessionAccountStore.shared.bind(id, targetID: account.id, root: root)
            _ = try store.insert(event: QueuedEvent(hookEvent: .stop, sessionId: id,
                cwd: directory, transcriptPath: transcript.path, lastAssistantMessage: message),
                brief: SessionBrief(topic: name, happened: message, recap: message), provider: "acceptance")
            let found = await Task.detached {
                SessionDiscovery.discover(ttl: 0).sessions.first { $0.sessionId == id }
            }.value
            try require(found?.revivable == true, "the production discovery finds the stopped fixture")
            try require(found?.title == name, "the fixture title matches its transcript")
            print("SESSION \(id)")
            _ = delegate.hud.showAnnouncement(spoken: SpokenTextSanitizer().sanitize("An unrelated agent's card."),
                sessionId: "unrelated", pid: nil, project: "Unrelated agent", cwd: nil)
            let row = SessionRow(id: id, name: name, aux: "Login expired", lamp: .fault,
                read: .unread, hasRecordedTurn: true)
            delegate.hud.showIdle(rows: [row])
            delegate.hud.panel?.contentView?.layoutSubtreeIfNeeded()
            try snapshot("before-tap")
            guard let content = delegate.hud.panel?.contentView,
                  let control = findRow(content, id: id), let panel = control.window else {
                throw Failure(message: "The real grid did not create its row control")
            }
            // A click inside the row body, clear of its independent lamp target.
            let point = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                    throw Failure(message: "Could not construct the native click")
                }
                if type == .leftMouseDown { control.mouseDown(with: event) }
                else { control.mouseUp(with: event) }
            }
            try await wait {
                delegate.hud.state.name == "speaking"
                    && delegate.hud.currentTarget?.sessionId == id
                    && delegate.hud.face.body == message
                    && delegate.hud.receiptChip?.stringValue == StatusHUD.Receipt.notOpened(AppDelegate.accountRefusedChip).text
            }
            try snapshot("after-refused-tap")
            try require(delegate.hud.titleLabel.stringValue.contains(name), "the real card names the tapped agent")
            try require(delegate.lastAnnouncement?.brief.recap == message, "the announcer loads the durable brief")
            try require(delegate.hud.receiptIsShowing, "the account refusal remains visible with the message")
            try require(delegate.hud.currentTarget?.pid == nil, "the refused agent has no attached process")
            let log = (try? String(contentsOf: support.appendingPathComponent("app.log"), encoding: .utf8)) ?? ""
            try require(log.contains("revive: refused \(id.prefix(8)), its saved account:"), "the production launcher reports an account refusal")
            try require(try LaunchRecoveryStore.shared.records().isEmpty, "the refused start creates no launch record")
            if let chip = delegate.hud.receiptChip {
                let needed = ceil(chip.attributedStringValue.size().width)
                print("CHIP textWidth=\(needed) fieldWidth=\(chip.bounds.width)")
                try require(needed <= chip.bounds.width - 6, "the whole account refusal fits its chip")
            }
            print("Refused tap app: PASS")
            return true
        } catch {
            try? snapshot("failure")
            print("FAIL \(error)")
            print("STATE \(delegate.hud.state) TARGET \(delegate.hud.currentTarget?.sessionId ?? "none") BODY \(delegate.hud.face.body) CHIP \(delegate.hud.receiptChip?.stringValue ?? "none")")
            return false
        }
    }
}
