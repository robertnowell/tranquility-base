import Foundation
import TranquilityCore

/// Every harness on this Mac reads the rules the running app ships: checked at
/// every launch and every hour, repaired when they differ, and said out loud.
///
/// Until 30 Sep 2026 the skills half of this ran only inside the launch
/// block for a BROKEN HOOK: a Mac whose hooks were healthy never had its
/// skills checked, which is how a MacBook's agents ran August's rules for six
/// days. A reconcile that waits for something else to go wrong is an incident
/// response, not a reconcile. This one runs unconditionally, is idempotent (a
/// healthy machine is read, not written), and judges health by identity with
/// the desired copy, never by a file merely existing.
///
/// Order matters: stage the rules first, so hooks and skills are pointed at
/// the new copy rather than at the copy this run is about to replace.
@MainActor
enum RulesReconcile {

    /// The last thing said on the HUD, so an hourly run that finds the same
    /// problem does not say it again every hour.
    private static var lastNote: String?

    static func run(trigger: String, note: @escaping @MainActor (String) -> Void) {
        // 0. A build with its own data directory leaves the Mac's rules to
        //    the installed app (#820). Nothing is staged, linked or reported:
        //    its store is a directory a reset deletes.
        guard AppIdentity.ownsAgentRules() else {
            Permissions.log("rules (\(trigger)): left alone. This build has its own data directory, "
                + "so this Mac's hooks, skills and hq commands stay with the installed app")
            return
        }
        // 1. Stage the running app's rules into the store.
        var fingerprint: String?
        if let resources = Bundle.main.resourceURL {
            switch RulesStore.stage(from: resources) {
            case .unchanged(let fp):
                fingerprint = fp
            case .switched(let from, let to):
                fingerprint = to
                Permissions.log("rules (\(trigger)): now \(to)" + (from.map { ", was \($0)" } ?? ", first staging"))
            case .unavailable(let reason):
                // A developer build run from .build/ has no bundled rules; the
                // learned fallbacks below still apply to it.
                Permissions.log("rules (\(trigger)): not staged: \(reason)")
            }
        }
        RulesStore.recordApp(bundleID: Bundle.main.bundleIdentifier, bundlePath: Bundle.main.bundlePath)
        let desired = RulesStore.desired()
        if let desired, desired.fromCheckout {
            Permissions.log("rules (\(trigger)): reading the developer checkout \(desired.hooks), "
                + "which contains this build")
        }
        Track.record("rules_state", [
            "trigger": .token(trigger),
            "fingerprint": .token(desired?.fingerprint ?? fingerprint ?? "none"),
            "source": .token(desired == nil ? "learned" : (desired!.fromCheckout ? "checkout" : "store")),
        ])

        var said: [String] = []
        // What this run found, per harness, for the hub (step 7).
        var hookStates: [String: String] = [:]
        var skillStates: [String: String] = [:]

        // 2. Hooks, every harness.
        var repairedHooks: [String] = []
        for (harness, outcome) in HookManifest.repairAll(desired: desired?.hooks) {
            switch outcome {
            case .healthy:
                hookStates[harness.id] = "healthy"
                Track.record("hooks_state", ["harness": .token(harness.id), "state": "healthy"])
            case .repaired(let rewired, let added):
                Permissions.log("rules (\(trigger)): \(harness.id) hooks repaired, \(rewired) rewired, \(added) added")
                Track.record("hooks_state", ["harness": .token(harness.id), "state": "repaired",
                                             "rewired": .int(rewired), "added": .int(added)])
                repairedHooks.append(harness.label)
                hookStates[harness.id] = "repaired"
                // Codex trusts a hook by its definition: a repointed hook is
                // skipped until approved once. Say so, rather than let it look
                // installed and do nothing.
                if let step = HookManifest.nextStep(for: harness) {
                    said.append("\(harness.label): \(step)")
                }
            case .unavailable(let reason):
                Permissions.log("rules (\(trigger)): \(harness.id) hooks NOT repaired: \(reason)")
                Track.record("hooks_state", ["harness": .token(harness.id), "state": "not_repaired",
                                             "reason": .prose(reason)])
                said.append("\(harness.label) hooks need attention: \(reason)")
                hookStates[harness.id] = "not_repaired: " + reason
            }
        }

        // 3. Skills, every harness.
        for (target, outcome) in SkillManifest.repairAll(desired: desired?.skills) {
            switch outcome {
            case .healthy:
                skillStates[target.id] = "healthy"
                Track.record("skills_state", ["harness": .token(target.id), "state": "healthy"])
            case .repaired(let linked, let retired):
                Permissions.log("rules (\(trigger)): \(target.id) skills linked, \(linked) linked, "
                    + "\(retired) copies moved aside")
                Track.record("skills_state", ["harness": .token(target.id), "state": "repaired",
                                              "linked": .int(linked), "retired": .int(retired)])
                skillStates[target.id] = "repaired"
            case .unavailable(let reason):
                Permissions.log("rules (\(trigger)): \(target.id) skills NOT linked: \(reason)")
                Track.record("skills_state", ["harness": .token(target.id), "state": "not_repaired",
                                              "reason": .prose(reason)])
                said.append("\(target.label) skills need attention: \(reason)")
                skillStates[target.id] = "not_repaired: " + reason
            }
        }

        // 4. The hq commands on PATH, from the same source.
        let shimSource = desired?.skills
            ?? (try? String(contentsOf: SkillManifest.recordedDirectoryURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        if let shimSource {
            switch SkillManifest.repairShims(source: shimSource) {
            case .healthy: break
            case .repaired(let linked, let retired):
                Permissions.log("rules (\(trigger)): \(linked) hq command(s) linked on PATH, \(retired) moved aside")
            case .unavailable(let reason):
                Permissions.log("rules (\(trigger)): hq commands NOT linked: \(reason)")
            }
        }

        // 5. OpenCode's rules plugin: it has no hooks, so this is how its
        //    sessions get the same rules.
        switch SkillManifest.repairOpenCodePlugin(source: desired?.openCode) {
        case .healthy: break
        case .repaired:
            Permissions.log("rules (\(trigger)): OpenCode rules plugin linked")
            Track.record("skills_state", ["harness": "opencode_rules", "state": "repaired"])
        case .unavailable(let reason):
            Permissions.log("rules (\(trigger)): OpenCode rules plugin NOT linked: \(reason)")
            Track.record("skills_state", ["harness": "opencode_rules", "state": "not_repaired",
                                          "reason": .prose(reason)])
        }

        // 6. A person's own skills that still state a retired rule: named,
        //    never rewritten (30 Sep: a personal deep-research skill told
        //    agents to file reports under the short id).
        let stale = RulesStore.skillsStatingRetiredRules(
            in: SkillManifest.detected().map(\.skillsDir),
            ours: Set(SkillManifest.expected.map(\.name)))
        if !stale.isEmpty {
            Permissions.log("rules (\(trigger)): skills stating a retired rule: " + stale.joined(separator: ", "))
            Track.record("rules_state", ["trigger": .token(trigger), "stale_personal_skills": .int(stale.count)])
            said.append("\(stale.count) of your own skill(s) still state an old page rule: "
                + stale.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                + ". The app does not change them; update or remove them.")
        }
        RulesStore.pruneSeen()

        if !repairedHooks.isEmpty {
            said.insert("Agent hooks updated for " + repairedHooks.joined(separator: " and ")
                + ". New sessions pick them up; running ones on their next message.", at: 0)
        }
        let line = said.joined(separator: " ")
        if !line.isEmpty, line != lastNote {
            note(line)
        }
        lastNote = line.isEmpty ? nil : line

        // 7. Tell the hub, so a Mac on old rules or with reports that never
        //    arrived is seen within the hour, not after six days (30 Sep).
        guard let mirror = HubMirror.shared else { return }
        var approvals: [String: String] = [:]
        for harness in HookManifest.detected() where harness.approvalConfigURL != nil {
            switch HookManifest.approval(for: harness) {
            case .granted: approvals[harness.id] = "granted"
            case .pending: approvals[harness.id] = "pending"
            case .unknown: approvals[harness.id] = "unknown"
            case .notRequired: break
            }
        }
        let report: [String: Any] = [
            "edition": Bundle.main.bundleIdentifier ?? "unknown",
            "app_commit": RulesStore.appCommit ?? "",
            "rules_fingerprint": desired?.fingerprint ?? fingerprint ?? "",
            "rules_source": desired == nil ? "learned" : (desired!.fromCheckout ? "checkout" : "store"),
            "hooks": hookStates, "skills": skillStates, "approvals": approvals,
            "stale_personal_skills": stale.map { ($0 as NSString).lastPathComponent },
            "page_problems": {
                let recent = RulesStore.recentPageProblems()
                return ["count": recent.count,
                        "samples": recent.prefix(5).map { "\($0.kinds): \($0.path)" }] as [String: Any]
            }(),
            "trigger": trigger,
        ]
        let body = (try? JSONSerialization.data(withJSONObject: report)) ?? Data("{}".utf8)
        Task {
            let (status, undelivered) = await mirror.postHealth(body)
            do {
                Permissions.log("rules (\(trigger)): health sent, HTTP \(status), "
                    + "\(undelivered.count) page(s) written and not delivered")
                if !undelivered.isEmpty {
                    let line = "\(undelivered.count) report(s) your agents wrote have not reached the hub, "
                        + "for example " + (undelivered.first.map { ($0 as NSString).lastPathComponent } ?? "") + "."
                    if line != lastUndeliveredNote { note(line) }
                    lastUndeliveredNote = line
                } else {
                    lastUndeliveredNote = nil
                }
            }
        }
    }

    private static var lastUndeliveredNote: String?
}
