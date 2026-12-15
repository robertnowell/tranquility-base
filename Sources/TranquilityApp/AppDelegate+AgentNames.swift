import AppKit
import TranquilityCore

/// The app's half of agent names (11 Nov 2026): the wiring for the grid's
/// Rename, and the name a continued agent is given at its first message.
extension AppDelegate {

    func wireAgentNames() {
        // What an agent is working toward, for the folder namer. A database
        // read, and the namer calls it from its own detached task.
        let queue = store
        hud.goalForNaming = { id in (try? queue?.carriedGoal(for: id)) ?? nil }
        // A rename repaints the grid from the store rather than patching the
        // row, so what is shown is what every surface will resolve.
        hud.onAgentRenamed = { [weak self] _ in
            guard let self, case .idle = self.hud.state else { return }
            self.showIdleGrid()
        }
        // Single writer, set once here: see `Coordinator.onContinuationSent`.
        Coordinator.onContinuationSent = { [weak self] sessionId, continuation in
            Task { @MainActor in
                self?.fileContinuedAgent(sessionId, continuation)
                self?.nameContinuedAgent(sessionId, continuation)
            }
        }
        Coordinator.onMessageSent = { [weak self] sessionId, message in
            Task { @MainActor in
                self?.nameFromDeliveredMessage(sessionId, message: message)
            }
        }
    }

    func nameFromDeliveredMessage(_ sessionId: String, message: String,
                                  names: AgentNameStore = .shared, useModel: Bool = true) {
        guard AgentHandoff.continuation(in: message) == nil,
              let source = names.current.entry(for: sessionId,
                origin: SessionLineage.lastKnownOrigin)?.pendingSourceName else { return }
        nameContinuedAgent(sessionId, .init(sourceName: source, sourceSessionId: "",
                                          instruction: message), names: names, useModel: useModel)
    }

    func continuedNamesDrill() {
        let wasSuppressed = Track.suppressed
        Track.suppressed = true
        defer { Track.suppressed = wasSuppressed }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("tb-clone-names-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let names = AgentNameStore(url: scratch.appendingPathComponent("names.json"))
        let clone = AgentHandoff.Continuation(sourceName: "Previous work", sourceSessionId: "source")
        nameContinuedAgent("drill-clone-name", clone, names: names, useModel: false)
        let pending = names.current.entry(for: "drill-clone-name")?.pendingSourceName == "Previous work"
        // Reload before delivery, like an app restart between launch and reply.
        let reloaded = AgentNameStore(url: names.url)
        nameFromDeliveredMessage("drill-clone-name", message: "Fix rename focus", names: reloaded, useModel: false)
        let first = reloaded.name(for: "drill-clone-name") == "Fix rename focus"
        nameFromDeliveredMessage("drill-clone-name", message: "Now something different", names: reloaded, useModel: false)
        let once = reloaded.name(for: "drill-clone-name") == "Fix rename focus"
        nameContinuedAgent("drill-clone-manual", clone, names: reloaded, useModel: false)
        reloaded.update { $0.give("My chosen name", to: "drill-clone-manual", source: .user) }
        nameFromDeliveredMessage("drill-clone-manual", message: "Replace this", names: reloaded, useModel: false)
        SelfTest.report("cloneFirstMessage", [
            ("launchWaitsForTheFirstInstruction", pending),
            ("firstMessageNamesItAfterRelaunch", first),
            ("laterMessagesDoNotRenameIt", once),
            ("aManualNameWins", reloaded.name(for: "drill-clone-manual") == "My chosen name"),
        ])
    }

    /// An agent started with "Continue work with" has just received its
    /// first message. Put it in its source's folder, if the source has one.
    /// The first message is the first moment the new agent's id and its
    /// source are known together, so the row sits loose until then.
    /// An agent a provider started (OpenCode, any protocol agent) from
    /// "Continue work with". Its handoff went as the brief, alone, so there
    /// is no instruction to name it by yet: it takes its source's folder and
    /// a temporary name until the user's first instruction arrives.
    func noteProviderContinuation(_ sessionId: String, brief: Brief) {
        guard let continuation = AgentHandoff.continuation(in: brief.prompt) else { return }
        fileContinuedAgent(sessionId, continuation)
        nameContinuedAgent(sessionId, continuation)
    }

    /// A terminal agent started from "Continue work with" has registered.
    ///
    /// Since 16 Nov a same-harness continuation is a native fork, and a fork
    /// sends no handoff message. The first-message hook reads that message,
    /// so it never saw a fork: the commonest clone stayed loose and wore its
    /// source's title. The launch knows what it continued, so it says so
    /// here, at the first moment the new id exists.
    ///
    /// Every continuation is filed here, which also puts a pasted-log one in
    /// its folder before its first message instead of after. Only a fork is
    /// given a temporary name here, the way a provider's continuation is.
    /// Both await their first instruction. A pasted-log agent is named from the
    /// instruction its first message carries.
    func noteLaunchedContinuation(_ sessionId: String, _ continuation: AgentHandoff.Continuation,
                                  carriesHandoff: Bool, shownAs cardName: String? = nil) {
        // A fork registers under a new id. If the harness ever answers with
        // the source's own, there is nothing to file and the source must not
        // be renamed as its own copy.
        guard sessionId != continuation.sourceSessionId else {
            Permissions.log("folders: continuation registered under its source's id "
                + "\(sessionId.prefix(8)), left alone")
            return
        }
        fileContinuedAgent(sessionId, continuation)
        if !carriesHandoff { nameContinuedAgent(sessionId, continuation, shownAs: cardName) }
    }

    /// The name a continuation's card opens with: its source's name and a
    /// number. Chosen when the card opens, before the agent has an id, so
    /// the card and the grid row say the same thing.
    func nameForContinuation(of sourceName: String, names: AgentNameStore = .shared) -> String {
        AgentNamer.fallback(sourceName: sourceName,
                            taken: hud.namesOnTheGrid + names.current.names.values.map(\.name))
    }

    func fileContinuedAgent(_ sessionId: String, _ continuation: AgentHandoff.Continuation) {
        guard let joined = hud.fileContinuedAgent(sessionId, continuation) else { return }
        Permissions.log("folders: continued agent \(sessionId.prefix(8)) joined folder \(joined)")
        Track.record("folder_followed", ["agent_id": Track.hash(sessionId)])
        if case .idle = hud.state { showIdleGrid() }
    }

    /// An agent started with "Continue work with" has just received its
    /// first message. Give it a name of its own.
    ///
    /// Its harness will title it from that same message, which opens with
    /// the source's name in quotes: measured over 45 days, 7 of 17 continued
    /// agents came back with a title identical or nearly identical to their
    /// source's, and no title changed afterwards. So the name is chosen here,
    /// from the instruction the user gave AFTER the handoff, and stored where
    /// it outranks the harness's title.
    ///
    /// Once per agent: the first instruction replaces a provisional name.
    /// A final automatic name or a name the user typed is left alone.
    func nameContinuedAgent(_ sessionId: String, _ continuation: AgentHandoff.Continuation,
                            names: AgentNameStore = .shared, useModel: Bool = true,
                            shownAs cardName: String? = nil) {
        let origin = SessionLineage.lastKnownOrigin
        let previous = names.current.entry(for: sessionId, origin: origin)
        guard previous == nil || previous?.pendingSourceName != nil else { return }
        let taken = hud.namesOnTheGrid + names.current.names.values.map(\.name)
        // The name its card already showed, unless another agent took that
        // name while this one was starting: two clones of one source, begun
        // together, both open on the same number.
        let fallback = cardName.flatMap { AgentNamer.collides($0, with: taken) ? nil : $0 }
            ?? AgentNamer.fallback(sourceName: continuation.sourceName, taken: taken)
        let instruction = AgentNamer.userInstruction(in: continuation.instruction)

        func give(_ name: String, by how: String) {
            let took = names.update { $0.give(name, to: sessionId, source: .auto, origin: origin) }
            Permissions.log("names: continued agent \(sessionId.prefix(8)) named by \(how)"
                + (took ? "" : " (not taken: the user had named it)"))
            Track.record("agent_named", ["agent_id": Track.hash(sessionId), "by": .token(how)])
            if case .idle = hud.state { showIdleGrid() }
        }

        // A launch or a handoff alone is context, not the user's first task.
        // Persist the pending name through app restarts and session rekeys.
        guard !instruction.isEmpty else {
            names.update { $0.awaitFirstInstruction(for: sessionId,
                sourceName: continuation.sourceName, temporaryName: fallback, origin: origin) }
            return
        }
        let immediate = AgentNamer.instructionName(instruction)
        guard !immediate.isEmpty else { return }
        give(immediate, by: "first_message")
        let expected = names.current.entry(for: sessionId, origin: origin)
        guard useModel else { return }
        Task.detached(priority: .utility) { [weak self] in
            var proposed: String?
            let openRouter = OpenRouterSummaryProvider(timeout: 6)
            let anthropic = AnthropicSummaryProvider(timeout: 6)
            if openRouter.isConfigured || anthropic.isConfigured {
                let system = AgentNamer.system
                let user = AgentNamer.prompt(sourceName: continuation.sourceName,
                                             instruction: instruction, taken: taken)
                let reply = openRouter.isConfigured
                    ? try? await openRouter.complete(system: system, user: user)
                    : try? await anthropic.complete(system: system, user: user)
                proposed = reply.flatMap {
                    AgentNamer.clean($0.text, taken: taken + [continuation.sourceName])
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                // The user may have renamed it while the model was thinking.
                guard names.current.entry(for: sessionId, origin: origin) == expected else { return }
                if let proposed { give(proposed, by: "model") }
            }
        }
    }
}
