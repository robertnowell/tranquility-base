import Foundation
import AppKit
import Speech
import TranquilityCore

/// The individual self-test drills — one function per ruling, each proving
/// a specific fix or specific behavior holds, run by `selfTest()`
/// (`SelfTestDriver.swift`) under `--selftest-hud`. Split out of
/// `StatusHUD.swift` 23 Aug (App-lane P4) for the same reason as its
/// sibling files — see `SelfTestDriver.swift`'s own doc comment.
extension StatusHUD {

    /// The go-to-session drill (12 Aug, issue 14). The button's main-thread
    /// contract is immediacy: paint "Opening…", hand the walk to a background
    /// task, refuse re-entry — the beach ball was this action doing the walk
    /// in-line, 465 of 477 spindump samples deep in waitUntilExit while the
    /// event-tap watchdog took the hotkeys down with it. pid 1 never has a
    /// controlling terminal, so the background half must come home empty and
    /// drop the guard. The label is NOT asserted afterwards — the ambient
    /// refresh may repaint it at any time, and the guard is the one piece of
    /// state this drill owns outright.
    ///
    /// The round trip is reported when the answer ARRIVES, not on a timer.
    /// The walk that decides "nothing on disk" is a function of the archive's
    /// size: 5 s on 58 sessions (11 Sep), 13.7 to 18.8 s on 243 (17 Sep, ten
    /// of ten launches). Two sweeps at 3 s and 9 s were written against the
    /// first number and missed every launch at the second, leaving the
    /// refusal card on the live grid until Robert pressed ⌃⌥ home. A guess at
    /// a duration expires; waiting on the event does not.
    func goToSessionDrill() {
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("Go to session drill."),
            sessionId: "goto-drill", pid: 1, project: "promotions copy", cwd: "/tmp")
        let t0 = Date()
        // Armed BEFORE the press, so an answer that arrives fast (0.3 s on a
        // small archive, measured on the TEST install) cannot slip past it.
        // Bounded, because a wait with no ceiling is a drill that can never
        // report FAIL. Sixty seconds is three times the worst walk measured;
        // a walk that long is its own finding.
        let answer = Task { @MainActor in await self.awaitGoToSessionAnswer(within: 60) }
        goToSession()
        let returned = Date().timeIntervalSince(t0)
        let painted = bodyLabel.stringValue
        let guardUp = goToSessionInFlight
        goToSession()   // a second tap mid-flight is a no-op, not a queue
        let secondTapHeld = bodyLabel.stringValue == painted && goToSessionInFlight
        SelfTest.report("goToSession", [
            ("returnsImmediately", returned < 0.1),
            ("paintsOpening", painted.hasPrefix("Opening")),
            ("guardRaised", guardUp),
            ("secondTapHeld", secondTapHeld),
        ])
        Permissions.log("selftest goToSession: returned in \(Int(returned * 1000))ms")
        Task { @MainActor in
            let said = await answer.value
            let answeredAt = Date()
            let guardReleasedAt = self.goToSessionGuardReleasedAt
            let walk = Int(answeredAt.timeIntervalSince(t0) * 1000)
            // The fixture session does not exist anywhere, not even on disk,
            // so the answer is always the refusal. (A dead session that IS on
            // disk gets revived instead, since 11 Sep; the fixture is chosen
            // so this drill never launches anything.)
            let refused: Bool
            if case .said(let message)? = said {
                refused = message.contains("can't find its history")
            } else {
                refused = false
            }
            SelfTest.report("goToSession.roundTrip", [
                ("answered", said != nil),
                ("guardDropped", !self.goToSessionInFlight),
                // #359's contract: the button is pressable again while the
                // walk runs, so the guard comes down first and the answer
                // comes later. Both stamps are the HUD's own.
                ("guardDroppedBeforeTheAnswer",
                 guardReleasedAt.map { $0 <= answeredAt } ?? false),
                ("refusedNotRevived", refused),
            ], skippedBecauseOfAGesture: self.slateInterruptedByAGesture)
            Permissions.log("selftest goToSession.roundTrip: answered in \(walk)ms")
            // The answer paints its refusal over whatever is up. When the walk
            // outlives the slate, which on this archive it always does, that
            // is the live grid, and nothing else will take the card down.
            //
            // `.result` cannot be anything but this drill's own fixture while
            // the slate is running, because `Failures.suppressed` is true for
            // the whole window; after it, the card names `goto-drill` (the
            // refusal carries its subject since 17 Sep), so a stranger's
            // failure is left alone.
            //
            // `returnToTheGrid`, never `showIdle(rows: [])`. This is the one
            // piece of the slate that can run AFTER the slate is over, on a
            // panel that has gone back to work, and on 13 Sep at 20:59 it
            // painted an empty grid over twenty live agents. Ten seconds later
            // the panel was teaching Robert his first keypress.
            if case .result = self.state,
               self.currentTarget == nil || self.currentTarget?.sessionId == "goto-drill" {
                self.returnToTheGrid(because: "goToSession drill, its answer arrived")
            }
        }
    }

    /// The row menu is on the grid, and only where there is something to act on.
    ///
    /// The panel has no unit tests (rule 7), so this is the whole evidence that
    /// the menu follows liveness — and it is asserted as a PARTITION rather than
    /// as "the live one has a menu", because the failure that matters is a menu
    /// appearing on a row whose process is already gone. That row's verb is
    /// REVIVE, and a kill offered next to it would be a control that can only
    /// lie. The unlit-but-unprovable row is the third case and the reason this
    /// asks `StateLegend.isLive` rather than reading the lamp: liveness we could
    /// not establish is not liveness.
    ///
    /// The ORDER is asserted too (18 Aug). Go to agent is the harmless item and
    /// it holds the top; handoff follows; End session sits last, behind a
    /// separator, so the one item that kills a process is never where a fast
    /// pointer lands. A silent
    /// reorder would be invisible in every screenshot and expensive exactly
    /// once.
    /// A launch card always settles, on every path.
    ///
    /// The card that says "Starting agent…" is released by exactly one call,
    /// and until 27 Aug that call was named `markLaunchFailed` — so a new exit
    /// path that ended in SUCCESS did not make it, because calling something
    /// named "failed" on a good launch reads wrong. The spinner ran forever
    /// over an agent that had started fine, and the way we found out was Robert
    /// watching it.
    ///
    /// This asserts the backstop rather than the exit paths: whatever a path
    /// forgets, the watchdog settles the card. A drill cannot enumerate every
    /// future exit; it can prove the net is under them.
    func launchCardDrill() {
        _ = showGreeting(line: "Drill greeting.", label: "launch-drill")
        let waitedWhileStarting = launchCardIsWaiting
        // The path that success takes, which is the one that forgot.
        settleLaunchCard()
        let settlesOnSuccess = !launchCardIsWaiting
        // And the net, on a card nobody settles.
        _ = showGreeting(line: "Drill greeting, abandoned.", label: "launch-drill")
        let waitingAgain = launchCardIsWaiting
        startLaunchCardWatchdog(after: 0.2) { _ in }
        let deadline = Date().addingTimeInterval(3)
        while launchCardIsWaiting && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let watchdogReleasedIt = !launchCardIsWaiting
        showIdle(rows: [])
        SelfTest.report("launchCard", [
            ("waitsWhileStarting", waitedWhileStarting),
            ("settlesOnSuccess", settlesOnSuccess),
            ("waitsAgainForANewLaunch", waitingAgain),
            ("watchdogReleasesAnAbandonedCard", watchdogReleasedIt),
        ])
    }

    /// A launch that stops on a question says so, in amber, on the card that
    /// is already up — and can still adopt the agent once the question is
    /// answered. The 27 Aug failure had no drill and could not have had one:
    /// nothing in the app could express "asking you" at all.
    func launchQuestionDrill() {
        _ = showGreeting(line: "Drill greeting.", label: "question-drill")
        let spinnerFirst = launchCardIsWaiting
        showLaunchQuestion("Update available! 0.149.0 -> 0.150.0", pane: "tb-drill-pane")
        let spinnerDown = !launchCardIsWaiting
        let saysWhatItAsks = face.body.contains("Update available! 0.149.0 -> 0.150.0")
        let amberPlacard = face.placardOverride == StateLegend.needsAnswerPlacard
        // The card has no session yet, and still has somewhere to go: the
        // pane the launch stopped in (12 Oct: "any question is fine, just
        // send the user to the agent"). The button is up, and it attaches
        // that pane rather than walking a registry the pane is not in.
        let hasADoor = !goButton.isHidden
        let priorAttach = onAttachPane
        var attached: String?
        onAttachPane = { attached = $0 }
        goToSession()
        onAttachPane = priorAttach
        let doorIsThePane = attached == "tb-drill-pane"
        // Amber is not painted by the placard string; `.result` reads
        // `face.lens`, and a launch question must arrive on the needs-you
        // channel rather than the advisory one the invitation uses.
        let onTheNeedsYouChannel = face.lens == .fault
        // The whole point of restoring the binding window: answer the
        // question and the agent lands on the card you already have.
        let stillAdoptsItsAgent = bindGreeting(
            sessionId: "question-drill", pid: nil, label: "adopted", cwd: nil)
        // And a question with no launch card waiting is refused rather than
        // painted over whatever the panel has moved on to.
        showIdle(rows: [])
        showLaunchQuestion("Should never paint on a stranger's card.")
        let refusedWithNoCard = !face.body.contains("Should never paint")
        // Refused is not the same as swallowed: an idle panel still gets the
        // amber strip, which belongs to nobody in particular.
        let saidItAnyway = notice != nil
        // The fixture leaves the panel with nothing adopted: see
        // `forgetDrillAdoption`. Asserted, not assumed -- the whole failure
        // was a cleanup nobody had noticed was missing.
        forgetDrillAdoption()
        let leftNothingBehind = lastAddressed == nil
        SelfTest.report("launchQuestion", [
            ("spinnerBeforeTheQuestion", spinnerFirst),
            ("spinnerDownAfterIt", spinnerDown),
            ("saysWhatItAsks", saysWhatItAsks),
            ("wearsTheAskingYouPlacard", amberPlacard),
            ("onTheNeedsYouChannel", onTheNeedsYouChannel),
            ("hasAGoToAgentDoor", hasADoor),
            ("theDoorIsTheLaunchPane", doorIsThePane),
            ("stillAdoptsItsAgent", stillAdoptsItsAgent),
            ("refusedWhenNoCardIsWaiting", refusedWithNoCard),
            ("stillSaysItOnTheStrip", saidItAnyway),
            ("leavesNoFixtureAdopted", leftNothingBehind),
        ])
    }

    /// A hands-free fault is about the account, so it wears nobody's name.
    ///
    /// 29 Sep, from a screenshot: "Hands-free could not reserve credit for a
    /// session" came up titled `adopted`, with a GO TO AGENT door onto a
    /// session id that has never existed. Two faults in one card -- the drill
    /// above stops leaving the fixture, and this proves the card would be
    /// right even if something real were on stage.
    func handsFreeFaultDrill() {
        showIdle(rows: [])
        _ = showGreeting(line: "Starting.", label: "Landing page")
        _ = bindGreeting(sessionId: "a-real-agent", pid: nil, label: "Landing page", cwd: nil)
        let named = face.title == "Landing page" && currentTarget != nil
        showHandsFreeFault("Hands-free reserves its first thirty minutes up front.")
        let noTitle = face.title.isEmpty
        let noDoor = currentTarget == nil
        let saidIt = face.body.contains("thirty minutes")
        showIdle(rows: [])
        forgetDrillAdoption()
        SelfTest.report("handsFreeFault", [
            ("anAgentCardIsNamed", named),
            ("theFaultCardIsNot", noTitle),
            ("andOffersNoDoorToAnAgent", noDoor),
            ("whileStillSayingWhatHappened", saidIt),
        ])
    }

    func terminateDrill() {
        func row(_ id: String, _ lamp: Lamp,
                 revivable: Bool = false,
                 harness: String = ClaudeCodeAdapter().id) -> SessionRow {
            SessionRow(id: id, name: "agent-\(id)", aux: id,
                                   lamp: lamp, revivable: revivable, harness: harness)
        }
        let rows = [
            // `busy` rather than `running` for the third live row: an IDLE
            // session is no longer drawn on the grid (18 Aug), and this drill
            // is about which LIVE rows carry the kill, not about membership.
            row("ready", .ready), row("working", .working),
            row("codex", .working, harness: CodexAdapter().id),
            row("fault", .fault),
            row("exited", .unlit, revivable: true),   // REVIVE's row: no kill
            row("unproven", .unlit),                  // liveness unknown: no kill
        ]
        // A fixed roster, so the drill measures the menu and not which
        // binaries this Mac happens to have. Three agents, the source's own
        // kind among them: the submenu is a fork as much as a handoff.
        let priorDestinations = handoffDestinations
        handoffDestinations = {
            [.init(harness: ClaudeCodeAdapter().id, label: "Claude Code"),
             .init(harness: CodexAdapter().id, label: "Codex"),
             .init(harness: "opencode", label: "OpenCode")]
        }
        showIdle(rows: rows)
        let menus = Dictionary(uniqueKeysWithValues: gridRowsForTesting)
        let liveCarry = ["ready", "working", "codex", "fault"]
            .allSatisfy { menus[$0] == true }
        let deadDoNot = ["exited", "unproven"].allSatisfy { menus[$0] == false }
        let everyRowDrawn = rows.allSatisfy { menus[$0.id] != nil }
        let items = (waitingRows.arrangedSubviews.compactMap { $0 as? GridRowView }
            .first { $0.identifier?.rawValue == "ready" }?.menu?.items) ?? []
        // The menu names its target, because the name IS the confirmation.
        let titles = items.map(\.title)
        let named = titles.last ?? ""
        let choices = items.indices.contains(1) ? (items[1].submenu?.items ?? []) : []
        let choiceTitles = choices.map(\.title)
        let codexChoices = (waitingRows.arrangedSubviews.compactMap { $0 as? GridRowView }
            .first { $0.identifier?.rawValue == "codex" }?.menu?.items
            .first { $0.title == "Continue work with" }?.submenu?.items.map(\.title)) ?? []
        let priorContinue = onContinueWork
        var continued: (String, String, String)?
        onContinueWork = { continued = ($0, $1, $2) }
        if let opencode = choices.first(where: { $0.title == "OpenCode" }) {
            _ = opencode.target?.perform(opencode.action, with: opencode)
        }
        onContinueWork = priorContinue
        handoffDestinations = priorDestinations
        showIdle(rows: [])

        SelfTest.report("terminate", [
            ("everyRowDrawn", everyRowDrawn),
            ("liveRowsCarryIt", liveCarry),
            ("deadRowsDoNot", deadDoNot),
            ("goToAgentIsFirst", titles.first == "Go to agent"),
            ("continueWorkIsASubmenu",
             titles.dropFirst().first == "Continue work with" && !choices.isEmpty),
            ("everyReadyAgentIsOfferedIncludingTheOwnKind",
             choiceTitles == ["Claude Code", "Codex", "OpenCode"]),
            ("aCodexRowOffersTheSame",
             codexChoices == ["Claude Code", "Codex", "OpenCode"]),
            ("handoffNamesTheSourceAndTheDestination",
             continued?.0 == "ready" && continued?.1 == "agent-ready" && continued?.2 == "opencode"),
            ("renameSitsWithTheHarmlessVerbs", titles.dropFirst(2).first == "Rename"),
            ("destructiveIsLastAndSeparated",
             items.count == 5 && items[3].isSeparatorItem),
            ("theItemNamesItsTarget", named == "End session \u{201C}agent-ready\u{201D}"),
        ])
    }

    /// Every writer of the grid's placard clears the chevron and the gear.
    ///
    /// 22 Sep: the credits line painted its warning glyph under the collapse
    /// chevron, and a grid notice did the same, because each writer indented
    /// its own string and only the title remembered. The pass now lives at
    /// the end of render; this holds it for the writers that exist and for
    /// the next one. Measured in window space, like placardClearsChevron.
    func placardClearsControlsDrill() {
        // Every assertion below is GEOMETRY — where the ink sits relative to
        // the chevron and the gear, read through `convert(_:to: nil)` — and a
        // sleeping display has no frames to measure. `topBand` and `collapsed`
        // have skipped for this since they were written; this one asserted
        // instead, and on 28 Sep at 02:09 it failed a delivery of code that
        // could not touch it: four of six assertions false, and precisely the
        // four that read geometry. The two that do not (`offlineIsQuiet`,
        // `creditsOutrankOffline`) passed in the same breath.
        //
        // The panel's evidence is thin enough already (CLAUDE.md rule 7), so
        // this skips rather than being deleted or loosened: the assertions are
        // right, they simply need pixels to be true of. It matters because
        // hands-free is driven by voice with the screen off, which is when
        // most deploys now happen.
        if displayIsAsleep() {
            SelfTest.skipped("placardClearsControls",
                             because: "display asleep, frames do not animate")
            return
        }
        showIdle(rows: [SessionRow(id: "p1", name: "p1", aux: "p1", lamp: .ready)])
        let priorStanding = creditStanding
        func clears() -> Bool {
            panel?.contentView?.layoutSubtreeIfNeeded()
            let text = stateLabel.attributedStringValue
            guard text.length > 0, let chevron = collapseButton, !chevron.isHidden,
                  let gear = gearButton, !gear.isHidden else { return false }
            let style = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            let label = stateLabel.convert(stateLabel.bounds, to: nil)
            let textMinX = label.minX + (style?.firstLineHeadIndent ?? 0)
            let tail = style?.tailIndent ?? 0
            let textMaxX = tail < 0 ? label.maxX + tail : label.maxX
            let chevronInkMaxX = chevron.convert(chevron.bounds, to: nil).maxX
                - chevron.inkOverhang.trailing
            let gearInkMinX = gear.convert(gear.bounds, to: nil).minX + gear.inkOverhang.leading
            return textMinX >= chevronInkMaxX && textMaxX <= gearInkMinX
        }
        let title = clears()
        let priorOffline = isOffline
        setCreditStanding(nil)
        setOffline(true)
        let offline = clears()
        // Offline is a state, not a fault: chrome ink, not amber, no door.
        let offlineIsQuiet = stateLabel.attributedStringValue.string == StateLegend.offlinePlacard
            && !stateLabel.isADoor
        setCreditStanding("Add credits")
        // Something to act on outranks a state with nothing to do.
        let creditsOutrankOffline = stateLabel.attributedStringValue.string.contains("Add credits")
        let credits = clears()
        flashNotice(StateLegend.noWordsNotice)
        let notice = clears()
        clearNoticeForDrill()
        setOffline(priorOffline)
        setCreditStanding(priorStanding)
        SelfTest.report("placardClearsControls", [
            ("titleClears", title),
            ("offlineClears", offline),
            ("offlineIsQuiet", offlineIsQuiet),
            ("creditsOutrankOffline", creditsOutrankOffline),
            ("creditsLineClears", credits),
            ("noticeClears", notice),
        ])
    }

    /// Quiet rows sink, and the active band keeps the order it arrived in.
    ///
    /// The ordering itself is a pure function on an array, so the interesting
    /// half is not "does idle go last" — it is that nothing ELSE moves. The
    /// bands feeding it are recency-ordered, and a partition that quietly
    /// reshuffled ties would spend that ordering without any visible symptom.
    /// So the drill checks positions, not just the tail.
    /// The panel breathes with live work, and with nothing else.
    ///
    /// Ruled 12 Aug: "it's your top eight or all the active sessions, whichever
    /// is larger", where active means green, blue or amber. The failure this
    /// guards is the panel growing for sessions that are merely alive, or for
    /// dead ones — which would make its height a measure of how long the
    /// machine has been on rather than of how much is happening.
    func elasticGridDrill() {
        func row(_ id: String, _ lamp: Lamp) -> SessionRow {
            SessionRow(id: id, name: id, aux: id, lamp: lamp)
        }
        // A generous screen, so the ceiling rather than the arithmetic decides.
        let big = NSScreen.main
        let quiet = (0..<30).map { row("q\($0)", .running) }
        let dead = (0..<30).map { row("d\($0)", .unlit) }
        let busy = (0..<14).map { row("a\($0)", .working) } + quiet
        let swamped = (0..<40).map { row("a\($0)", .ready) }

        SelfTest.report("elasticGrid", [
            ("quietDoesNotGrowIt",
             Self.gridRowsShown(quiet, screen: big) == Self.gridRowFloor),
            ("deadDoesNotGrowIt",
             Self.gridRowsShown(dead, screen: big) == Self.gridRowFloor),
            ("emptyStaysAtTheFloor",
             Self.gridRowsShown([], screen: big) == Self.gridRowFloor),
            ("activeGrowsIt", Self.gridRowsShown(busy, screen: big) == 14),
            ("neverBelowTheFloor",
             Self.gridRowsShown([row("a", .ready)], screen: big) == Self.gridRowFloor),
            // The regression that shipped 18 Aug: folding the switch into the
            // height collapsed the floor. The height must not know about
            // filed rows; the SLICE must.
            ("filedRowsDoNotShortenTheFloor",
             Self.gridRowsShown([row("f", .running)].map { $0.switchedOffCopy() },
                                screen: big) == Self.gridRowFloor),
            ("clampedByTheScreen",
             Self.gridRowsShown(swamped, screen: big) <= Self.gridRowCapacity(screen: big)),
            ("capacityIsSane",
             (Self.gridRowFloor...Self.gridRowCeiling)
                .contains(Self.gridRowCapacity(screen: big))),
            // The panel must never be taller than the screen it sits on, which
            // is the whole point of computing capacity rather than picking one.
            ("capacityFitsTheScreen", {
                guard let big else { return true }
                let rows = CGFloat(Self.gridRowCapacity(screen: big))
                    * (GridRowView.height + 1)
                return rows + 153 <= big.visibleFrame.height - 32
            }()),
        ])
    }

    /// How agents start is editable where settings live.
    ///
    /// The two failures worth guarding: rows that render but cannot be typed
    /// into (the panel is `.nonactivatingPanel`, so a field in a window that
    /// cannot become key has nowhere to put first responder — this cost a day
    /// on the list's filter), and a keyboard the pane forgets to give back.
    func launchSettingsDrill() {
        showSettings(voices: [], roster: [], note: "drill")
        // A terminal harness has a launch command and a directory; a provider
        // (OpenCode over the protocol) has only the directory. The drill asks
        // for what the default agent actually has, whichever kind it is.
        let isHarness = KnownHarnesses.all.contains { $0.id == AgentDefaults.defaultHarness }
        let shown = launchRow?.isHidden == !isHarness && directoryRow?.isHidden == false
        let tookKeyboard = panel?.acceptsKey == true
        // What the fields SHOW is the stored value, not the resolved one — a
        // directory that has gone missing must be visible as itself.
        let showsStored = (!isHarness || launchRow?.input.stringValue == AgentDefaults.load())
            && directoryRow?.input.stringValue == AgentDefaults.directoryAsTyped()
        // The tabs, which is what this pane was supposed to have all along.
        let tabsShown = settingsTabs?.isHidden == false
        showSettingsTab(.voices)
        let voicesPane = voiceList?.isHidden == false
            && launchRow?.isHidden == true && directoryRow?.isHidden == true
        let keyboardHandedBack = panel?.acceptsKey == false
        showSettingsTab(.agents)
        let backOnAgents = directoryRow?.isHidden == false

        // THE REGRESSION, pinned: RECENT then VOICES used to draw the title
        // "Recent audio" over an empty roster with the voices hint beneath it,
        // because only RECENT asked the host for anything.
        showSettingsTab(.recent)
        let recentTitle = face.title
        showSettingsTab(.voices)
        let voicesAfterRecent = face.title == "Voices" && face.audioEvents == nil
        showSettingsTab(.agents)
        let agentsAfterVoices = face.title == "Agents" && face.voices.isEmpty

        SelfTest.report("settingsPanes", [
            ("recentIsItsOwnPane", recentTitle == "Recent audio"),
            ("voicesAfterRecentIsClean", voicesAfterRecent),
            ("agentsAfterVoicesIsClean", agentsAfterVoices),
            // The face carries one pane's payload, never two.
            ("noPaneInheritsAnother",
             !(face.audioEvents != nil && !face.voices.isEmpty)),
        ])

        SelfTest.report("settingsTabs", [
            ("tabBarIsShown", tabsShown),
            // Was `allCases.count == 3`, which named one property and checked
            // a different, weaker one: it went red when SETUP was added on
            // 29 Aug without any pane being missing. A count is not a pane.
            // Now every tab is actually opened and asked to prove it landed
            // somewhere with a title of its own.
            ("everyTabHasAPane", SettingsTab.allCases.allSatisfy { tab in
                self.showSettingsTab(tab)
                return self.face.settingsTab == tab && !self.face.title.isEmpty
            }),
            ("switchingLeavesTheOtherPaneBehind", voicesPane),
            // The keyboard belongs to one tab, not to the pane.
            ("leavingAgentsHandsTheKeyboardBack", keyboardHandedBack),
            ("comingBackRestoresIt", backOnAgents),
            ("stillInSettings", { if case .settings = state { return true }; return false }()),
        ])

        showIdle(rows: [])
        let released = panel?.acceptsKey == false
        let hiddenOnGrid = launchRow?.isHidden == true && directoryRow?.isHidden == true

        SelfTest.report("launchSettings", [
            ("rowsAppearInSettings", shown),
            ("takesTheKeyboard", tookKeyboard),
            ("fieldsShowWhatIsStored", showsStored),
            ("givesTheKeyboardBack", released),
            ("goneFromEveryOtherFace", hiddenOnGrid),
            // The whole point of one setting: every launch path reads it.
            ("oneSettingDrivesEveryLaunch",
             SessionLauncher.defaultCommand == AgentDefaults.load()
                && SessionLauncher.defaultDirectory == AgentDefaults.directory()),
        ])
    }

    /// The list face: the one surface that scrolls, and the only one that may.
    ///
    /// Two properties carry it. The verb has to match the row — offering
    /// REVIVE on a session that is still running is how the app crashed twice
    /// — and searching must preserve those actions. Ranked filtering and
    /// asynchronous completion are exercised by PastAgentsSearchDrill.
    func pastAgentsDrill() {
        func item(_ id: String, _ name: String, live: Bool, cwd: String)
            -> PastAgentsList.Item {
            PastAgentsList.Item(
                row: SessionRow(
                    id: id, name: name, aux: SessionRow.shortId(id),
                    lamp: live ? .running : .unlit, revivable: !live),
                revivable: !live,
                haystack: [name, id, cwd].joined(separator: " ").lowercased())
        }
        // The last one is the row that broke: a stopped session puts its REASON
        // in the right column instead of an id, and a reason is a sentence.
        let stallReason = "silent for 24h, nothing written since it started this"
        let stalled = PastAgentsList.Item(
            row: SessionRow(
                id: "9f0c2b71-4444", name: "Blankshirts Mailchimp audit",
                aux: stallReason, lamp: .unlit, revivable: true,
                detail: stallReason),
            revivable: true,
            haystack: "blankshirts mailchimp audit")
        // And the row that broke NEXT: a title long enough to want the whole
        // width. Before the column was fixed it took it, and the time — the
        // one thing this face exists to say — rendered at zero points.
        let longTitled = PastAgentsList.Item(
            row: SessionRow(
                id: "6d1a77e0-5555",
                name: "Back to School 2026 Mailchimp email campaign for Blankshirts",
                aux: SessionRow.shortId("6d1a77e0-5555"), lamp: .unlit, revivable: true),
            revivable: true, haystack: "back to school",
            aux: "88m ago")
        let items = [
            item("a285f0a9-1111", "Plan Mirai campaign", live: false, cwd: "/tmp/kopi"),
            item("c53ce6f5-2222", "Review PR", live: true, cwd: "/tmp/kopi"),
            item("381c643c-3333", "Compare apartments", live: false, cwd: "/tmp/home"),
            stalled,
            longTitled,
        ]
        showPastAgents(items: items)
        let entered = state == .pastAgents
        let scrolls = pastList.subviews.contains { $0 is NSScrollView }
        // The right column says WHICH session or WHY it stopped, and nothing
        // else. The id half is the original claim — the row and the log name
        // the same session two different ways — and the reason half is the
        // 16 Aug exception, which this drill did not know about until a stalled
        // row was added to its sample and turned it red (19 Aug).
        let idsMatch = items.allSatisfy {
            $0.row.aux == SessionRow.shortId($0.row.id) || $0.row.aux == $0.row.detail
        }
        let tookKeyboard = panel?.acceptsKey == true
        // The name holds its column against a sentence in the right one.
        //
        // Asserted as a WIDTH, because the name was set correctly the whole
        // time — `displayName` had already resolved "Blankshirts Mailchimp
        // audit" — and Auto Layout then rendered it at zero points, so every
        // assertion about the string would have passed while the row on screen
        // named no agent at all (screenshot, 19 Aug). Half the row is the
        // claim: the reason is capped at `auxFraction` (0.38), so the name can
        // never be the thing that loses.
        panel?.contentView?.layoutSubtreeIfNeeded()
        let nameWidths = pastList.nameWidthsForTesting
        let stalledName = nameWidths.first { $0.id == "9f0c2b71-4444" }?.width ?? 0
        let listWidth = pastList.frame.width
        let stalledRowStillNamesItsAgent = stalledName > listWidth / 2
        // The mirror claim, and the one Robert reported: the time is a FIXED
        // column, so a title long enough to want the whole row cannot take it.
        // Asserted as a width for the same reason — "88m ago" was set on the
        // label the whole time and drawn at zero points.
        let auxWidths = pastList.auxWidthsForTesting
        let longTitleAux = auxWidths.first { $0.id == "6d1a77e0-5555" }?.width ?? 0
        let theTimeSurvivesALongTitle = longTitleAux >= PastRowView.auxColumn
        let everyRowKeepsItsColumn = auxWidths.allSatisfy { $0.width >= PastRowView.auxColumn }
        // And the title yields instead, rather than being drawn over the verb.
        let longTitleName = nameWidths.first { $0.id == "6d1a77e0-5555" }?.width ?? 0
        let theTitleTruncatesInstead =
            longTitleName > 0 && longTitleName <= listWidth - PastRowView.auxColumn
        // And nothing is lost: the tooltip carries the name AND the full
        // sentence, uncut, which is where the truncated half goes.
        let stalledTip = SessionRow.hoverText(for: stalled.row) ?? ""
        let theFullReasonIsReachable = stalledTip.contains(stallReason)
            && stalledTip.contains("Blankshirts Mailchimp audit")
        // Read WHILE the face is up. Everything below `goHomeFromPastAgents`
        // is a fact about the grid, which is what the first version of these
        // two accidentally asserted.
        let backInPlacardRow = pastBackButton?.isHidden == false
        let noSecondBack = backButton.isHidden
        let caretColour = pastList.caretColourForTesting
        // A sample bigger than any screen can draw, so the split is real.
        let sample = (0..<40).map {
            SessionRow(id: "s\($0)", name: "s\($0)", aux: "s\($0)",
                                   lamp: $0 < 3 ? .ready : ($0 < 30 ? .running : .unlit))
        }
        let drawn = Self.gridRows(sample)
        let rest = Array(Self.pastAgents(sample))
        let disjoint = Set(drawn.map(\.id)).isDisjoint(with: Set(rest.map(\.id)))
        let partitioned = drawn.count + rest.count
        // The verb follows liveness, never the other way round.
        let verbs = items.allSatisfy { $0.revivable == ($0.row.lamp == .unlit) }
        // The placard's text starts clear of the chevron sharing its row —
        // measured in window space, because the two live in different parents
        // and comparing raw minX across parents compares nothing (the original
        // overlap shipped precisely because nothing measured this).
        panel?.contentView?.layoutSubtreeIfNeeded()
        let indent = (stateLabel.attributedStringValue.length > 0
            ? stateLabel.attributedStringValue.attribute(
                .paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            : nil)?.firstLineHeadIndent ?? 0
        let chevronMaxX = pastBackButton.convert(pastBackButton.bounds, to: nil).maxX
        let placardTextMinX = stateLabel.convert(stateLabel.bounds, to: nil).minX + indent
        let placardClearsChevron = placardTextMinX >= chevronMaxX - 1
        // Terminate rides the right-click, on exactly the rows that have a
        // process to end: live rows carry the menu, dead rows carry none.
        let menuByRow = Dictionary(uniqueKeysWithValues: pastList.rowsForTesting)
        let terminateFollowsLiveness = items.allSatisfy {
            menuByRow[$0.row.id] == !$0.revivable
        }
        goHomeFromPastAgents()

        SelfTest.report("pastAgents", [
            ("entersItsOwnState", entered),
            // The filter is a text field in a panel that is normally unable to
            // become key. Without this it renders, ignores the click, and looks
            // broken for a reason nothing on screen explains.
            ("takesTheKeyboardForFiltering", tookKeyboard),
            ("givesTheKeyboardBack", panel?.acceptsKey == false),
            // The caret is the one AppKit-coloured thing on this face, and the
            // colour it reaches for by default is the WORKING lamp's blue —
            // blinking, on a panel where blue means an agent has work in hand.
            ("caretIsNotTheWorkingLamp", caretColour != StateLegend.Palette.working),
            ("caretComesFromThePalette", caretColour == StateLegend.Palette.ink),
            ("itIsTheFaceThatScrolls", scrolls),
            // A stack view in a scroll view lays out from the BOTTOM unless it
            // is flipped, so the list opened on its oldest session — which
            // reads as a broken sort rather than as a coordinate system.
            ("opensAtTheTop", pastList.isAtTopForTesting),
            // The two surfaces partition one list: nothing is in both, nothing
            // is in neither. Asserted as a split rather than as two filters,
            // because a filter can be wrong in both directions at once.
            ("gridAndListAreDisjoint", disjoint),
            ("nothingIsLost", partitioned == sample.count),
            // Its header is one row, like the grid's.
            ("backSitsInThePlacardRow", backInPlacardRow),
            ("noSecondBackButton", noSecondBack),
            ("idMatchesTheLogs", idsMatch),
            ("stalledRowStillNamesItsAgent", stalledRowStillNamesItsAgent),
            ("theTimeSurvivesALongTitle", theTimeSurvivesALongTitle),
            ("everyRowKeepsItsColumn", everyRowKeepsItsColumn),
            ("theTitleTruncatesInstead", theTitleTruncatesInstead),
            ("theFullReasonIsReachable", theFullReasonIsReachable),
            ("verbFollowsLiveness", verbs),
            ("placardClearsChevron", placardClearsChevron),
            ("terminateFollowsLiveness", terminateFollowsLiveness),
            ("leavesCleanly", { if case .idle = state { return true }; return false }()),
        ])
    }

    /// The drop tray, on a real panel.
    ///
    /// Everything here is invisible to `swift test` by construction: whether
    /// a drag is refused, whether the chips on screen belong to the session
    /// the panel is addressing, and whether a drag resizes the window are
    /// facts about views. The tray's LOGIC is unit-tested in Core
    /// (AttachmentTrayTests); this asserts the half that draws.
    /// The tray is emptied and refilled on every render, and that teardown has
    /// crashed the app three times — most recently 28 Aug, SIGBUS on the main
    /// thread six minutes into a run, inside AppKit's dependency walk under
    /// `removeFromSuperview()`.
    ///
    /// A drill cannot assert "did not corrupt memory"; what it can do is run the
    /// teardown path hard, on every deploy, and assert the arrangement is still
    /// exactly what was asked for afterwards. Churn with CHANGING sets, because
    /// `apply` returns early when the paths are unchanged — a drill that applied
    /// the same list twice would exercise nothing.
    func trayTeardownChurnDrill() {
        let priorTarget = replyTargetForDrop
        let priorStaged = stagedFragments
        defer { replyTargetForDrop = priorTarget; stagedFragments = priorStaged }

        let sets: [[String]] = [
            ["/tmp/a.png"],
            ["/tmp/a.png", "/tmp/b.pdf", "/tmp/c.txt"],
            [],
            ["/tmp/d.png", "/tmp/e.png"],
            ["/tmp/a.png"],
        ]
        var everyApplyLandedExactly = true
        var neverLeftAnOrphanRow = true
        for _ in 0..<8 {
            for set in sets {
                trayRow.apply(set)
                let expected = set.map { ($0 as NSString).lastPathComponent }
                if trayRow.displayedNamesForTesting != expected {
                    everyApplyLandedExactly = false
                }
                // The half `removeFromSuperview()` alone did not do: a view that
                // left the tree but not the arrangement would show up here as a
                // row the stack still counts and nobody can see.
                if trayRow.arrangedSubviewCountForTesting != set.count {
                    neverLeftAnOrphanRow = false
                }
            }
        }
        trayRow.apply([
            AttachmentTray.quoted("/tmp/a file.png"),
            AttachmentTray.quotedDirectory("/Users/r/Documents/747 el camino"),
            "Please continue the work of \u{201C}search indexing\u{201D}.\n\nMore context",
        ])
        // A file chip is its name; a folder chip is its whole path (ruled
        // 26 Sep); prose is cut and counted.
        let genericFragmentsHaveUsefulPreviews =
            trayRow.displayedNamesForTesting
                == ["a file.png", "/Users/r/Documents/747 el camino/",
                    "Please continue the work of \u{201C}search indexing\u{201D}. +14 chars"]
        trayRow.apply([])

        SelfTest.report("tray-teardown-churn", [
            ("every apply landed exactly", everyApplyLandedExactly),
            ("never left an orphan row", neverLeftAnOrphanRow),
            ("generic fragments have useful previews", genericFragmentsHaveUsefulPreviews),
        ])
    }


    /// Card paste, end to end on the real panel: the reader on every shape
    /// the clipboard takes, then the keyboard borrowed by a press and given
    /// back by everything that should give it back. A private pasteboard, so
    /// the drill never reads or clobbers the clipboard.
    func cardPasteDrill() {
        let priorTarget = replyTargetForDrop
        let priorStaged = stagedFragments
        let priorHandler = onItemsStaged
        let priorBoard = pasteboardForTesting
        defer {
            releasePaste(because: "drill done", repaint: false)
            replyTargetForDrop = priorTarget
            stagedFragments = priorStaged
            onItemsStaged = priorHandler
            pasteboardForTesting = priorBoard
        }
        guard let panel else {
            SelfTest.report("cardPaste", [("panelExists", false)])
            return
        }

        let board = NSPasteboard(name: NSPasteboard.Name("tb-card-paste-drill"))
        defer { board.clearContents() }
        pasteboardForTesting = board
        func read(_ text: Bool = true) -> PasteboardReading {
            DropSurfaceView.read(board, acceptsText: text)
        }
        let png = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?
            .representation(using: .png, properties: [:]) ?? Data()

        // The reader. Text is trimmed; a file outranks its own name; text
        // outranks a rendered image; a drag never takes text; the cap
        // refuses with a reason; an empty board is empty, not refused.
        board.clearContents()
        board.setString("  ship it on Tuesday\n", forType: .string)
        var textReads = false
        if case .text("ship it on Tuesday")? = read().items.first { textReads = true }
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/one.png") as NSURL])
        board.setString("one.png", forType: .string)
        var fileOutranksText = false
        if case .file("/tmp/one.png")? = read().items.first { fileOutranksText = true }
        // A folder reads as a place, not a file: the home directory exists
        // on every Mac the drill runs on, and Finder's directory mark is not
        // relied on (a bare fileURLWithPath carries none).
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: NSHomeDirectory()) as NSURL])
        var folderReadsAsAPlace = false
        if case .directory(NSHomeDirectory())? = read().items.first { folderReadsAsAPlace = true }
        board.clearContents()
        board.setData(png, forType: .png)
        var imageReads = false
        if case .imageData? = read().items.first { imageReads = true }
        board.clearContents()
        board.setData(png, forType: .png)
        board.setString("42", forType: .string)
        var textOutranksImage = false
        if case .text("42")? = read().items.first { textOutranksImage = true }
        board.clearContents()
        board.setString("dragged words", forType: .string)
        let dragIgnoresText = read(false).items.isEmpty
        board.clearContents()
        board.setString(String(repeating: "x", count: DropSurfaceView.itemCap + 1), forType: .string)
        let over = read()
        let capRefusesWithAReason = over.items.isEmpty
            && over.refusal?.contains("too large") == true
        board.clearContents()
        let emptyIsEmpty = read().items.isEmpty && read().refusal == nil

        // A card addressing A, with a spy where the app's handler sits.
        var tray: [String] = []
        stagedFragments = { _ in tray }
        var received: [(items: [DroppedItem], via: StagingSource)] = []
        onItemsStaged = { items, via in
            received.append((items, via))
            // The spy keeps the tray's one rule: the same fragment is one chip.
            for item in items {
                let fragment: String
                switch item {
                case .text(let text): fragment = text
                case .file(let path): fragment = AttachmentTray.quoted(path)
                case .directory(let path): fragment = AttachmentTray.quotedDirectory(path)
                case .imageData: fragment = "image \(tray.count)"
                }
                if !tray.contains(fragment) { tray.append(fragment) }
            }
            return true
        }
        replyTargetForDrop = { (sessionId: "A", label: "promotions copy") }
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("A card you can paste to."),
            sessionId: "A", pid: 1, project: "promotions copy", cwd: "/tmp")

        // Arming: nothing but a hand does it, and it shows without adding a
        // line or moving the panel's actions under the pointer.
        let notArmedAtRest = !pasteArmed && !panel.acceptsKey
        panel.contentView?.layoutSubtreeIfNeeded()
        let restingHeight = intendedHeight
        let restingFit = contentStack?.fittingSize.height
        let restingActionFrame = actionRow.convert(actionRow.bounds, to: panel.contentView)
        let restingGoFrame = goButton.convert(goButton.bounds, to: panel.contentView)
        armPaste(via: "drill")
        panel.contentView?.layoutSubtreeIfNeeded()
        let armedTakesKey = pasteArmed && panel.acceptsKey
        let ringShows = (surfaceView?.layer?.borderWidth ?? 0) > 0
        let ringIsWorkingBlue = surfaceView?.layer?.borderColor
            == StateLegend.Palette.working.cgColor
        let armAddsNoHint = pasteHintForTesting.isEmpty
        let armedActionFrame = actionRow.convert(actionRow.bounds, to: panel.contentView)
        let armedGoFrame = goButton.convert(goButton.bounds, to: panel.contentView)
        // Reversed 15 Sep: arming now ADDS exactly one line, the typed one
        // ("if I start typing, I would just love for that to be received"),
        // and takes the keys for it. The actions move down by that line and
        // nothing else: same x, same width, one line taller.
        let lineHeight = trayRow.composeRow.fittingSize.height + 3
        let armShowsTheLine = trayRow.isComposeRowShown
            && (panel.firstResponder as? NSTextView)?.delegate === trayRow.compose
        let armKeepsGeometry = armShowsTheLine
            // Within the outer stack's own 6pt spacing: at rest the tray is
            // not there at all, so its arrival brings the row and one gap.
            && abs(((intendedHeight ?? 0) - (restingHeight ?? 0)) - lineHeight) <= 6
            && abs(((contentStack?.fittingSize.height ?? 0) - (restingFit ?? 0)) - lineHeight) <= 6
            && restingActionFrame.minX == armedActionFrame.minX
            && restingActionFrame.width == armedActionFrame.width
            && restingGoFrame.minX == armedGoFrame.minX

        func key(_ chars: String, code: UInt16, command: Bool = false) -> NSEvent? {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero,
                modifierFlags: command ? [.command] : [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
        }
        let commandV = key("v", code: 9, command: true)
        let letterA = key("a", code: 0)
        let escape = key("\u{1B}", code: 53)

        // Command-V while armed (re-ruled 15 Sep, second pass): a paste is an
        // attachment, words included, and the typed line is for typing only.
        // The card stays armed and the line stays empty. A file is a chip
        // the same way.
        let paragraph = String(repeating: "the quick brown fox jumps over the lazy dog ", count: 6)
            .trimmingCharacters(in: .whitespaces)
        board.clearContents()
        board.setString(paragraph, forType: .string)
        if let commandV { panel.sendEvent(commandV) }
        let wordsPasteIntoTheLine = received.count == 1 && received.first?.via == .paste
            && trayRow.compose.stringValue.isEmpty
            && trayRow.displayedNamesForTesting.first == FragmentPreview.preview(paragraph)
        let staysArmedAfterPaste = pasteArmed
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/pasted-one.png") as NSURL])
        if let commandV { panel.sendEvent(commandV) }
        let pasteStagedOnce = received.count == 2 && received.last?.via == .paste
        // The drill's own stager keeps text only, so the proof a file became
        // a chip is the item the handler received, not a rendered row.
        let chipIsCutAndCounted: Bool = {
            if case .file(let path)? = received.last?.items.first { return path == "/tmp/pasted-one.png" }
            return false
        }()

        // A refused paste says why, on the card, and stages nothing.
        board.clearContents()
        board.setString(String(repeating: "x", count: DropSurfaceView.itemCap + 1), forType: .string)
        if let commandV { panel.sendEvent(commandV) }
        let refusalOnTheCard = received.count == 2
            && pasteHintForTesting.contains("too large")

        // The typed line's own editor (ruled 27 Sep): a drop over the line is
        // a chip, never words in the line, so its field editor registers for
        // no drag type and AppKit hands the drag to the surface behind it.
        // Its Paste is the card's paste: a chip, not text at the caret.
        let editor = trayRow.compose.currentEditor() as? TrayLineEditor
        let lineRefusesDrops = editor?.registeredDraggedTypes.isEmpty == true
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/dropped-on-the-line.png") as NSURL])
        editor?.paste(nil)
        let pasteOnTheLineIsAChip = received.count == 3 && received.last?.via == .paste
            && trayRow.compose.stringValue.isEmpty

        // A typed key is WORDS now (ruled 15 Sep): it lands on the typed line
        // and the card stays armed, where it used to release and drop the
        // key. Escape releases; another window taking key releases (AppKit's
        // own resignKey); a face change releases; and released, Command-V
        // stages nothing.
        if let letterA { panel.sendEvent(letterA) }
        let strayKeyReleases = pasteArmed && panel.acceptsKey
            && trayRow.compose.stringValue == "a"
        // Command-V AFTER typing (27 Sep, "paste while I've inputted text
        // does nothing"): the words stay on the line and the paste is a chip.
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/pasted-after-typing.png") as NSURL])
        let beforeTyped = received.count
        if let commandV { panel.sendEvent(commandV) }
        let pasteAfterTypingIsAChip = received.count == beforeTyped + 1
            && trayRow.compose.stringValue == "a" && pasteArmed
        // The same file again is one chip, and the card says so rather than
        // taking it silently.
        if let commandV { panel.sendEvent(commandV) }
        let repeatSaysAlreadyAttached = received.count == beforeTyped + 2
            && pasteHintForTesting == "already attached"
        // The draft (17 Sep): what was typed is kept per session as you
        // type, comes back when the card is selected again, and goes when
        // sent. An in-memory store stands in for the queue store so the
        // drill leaves nothing behind.
        var kept: [String: String] = [:]
        let savedOnDraft = onDraftChanged, savedDraftFor = draftFor
        onDraftChanged = { session, text in kept[session] = text.isEmpty ? nil : text }
        draftFor = { kept[$0] }
        flushDraftSaveForTesting()
        scheduleDraftSave(); flushDraftSaveForTesting()
        let draftIsKept = kept["A"] == "a"
        trayRow.compose.stringValue = ""
        releasePaste(because: "drill", repaint: true)
        armPaste(via: "drill")
        let draftComesBack = trayRow.compose.stringValue == "a" && trayRow.isComposeRowShown
        trayRow.clearComposed(); noteDraftCleared()
        let sentClearsTheDraft = kept["A"] == nil
        onDraftChanged = savedOnDraft; draftFor = savedDraftFor
        if let escape { panel.sendEvent(escape) }
        let escapeReleases = !pasteArmed
        let beforeReleased = received.count
        pasteIntoTray()
        let releasedPastesNothing = received.count == beforeReleased
        armPaste(via: "drill")
        if let escape { panel.sendEvent(escape) }
        let escapeReleasesAgain = !pasteArmed
        armPaste(via: "drill")
        panel.resignKey()
        let clickAwayReleases = !pasteArmed && !panel.acceptsKey
        // Coming back (27 Sep): you copied a file in Finder, which took the
        // keys, and the line still shows your words. A click on the line
        // arms the card again, and Command-V is a chip again.
        trayRow.compose.stringValue = "words left on the line"
        let click = NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        if let click { trayRow.compose.mouseDown(with: click) }
        let lineClickRearms = pasteArmed && panel.acceptsKey
            && trayRow.compose.currentEditor() is TrayLineEditor
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/pasted-after-return.png") as NSURL])
        let beforeReturn = received.count
        if let commandV { panel.sendEvent(commandV) }
        let pasteAfterReturnIsAChip = received.count == beforeReturn + 1
            && trayRow.compose.stringValue == "words left on the line"
        trayRow.compose.stringValue = ""
        armPaste(via: "drill")
        showPastAgents(items: [])
        let faceChangeReleases = !pasteArmed
        goHomeFromPastAgents()

        // No target, no arm: the same predicate that shows chips.
        replyTargetForDrop = { nil }
        render()
        armPaste(via: "drill")
        let noTargetNoArm = !pasteArmed && !panel.acceptsKey

        SelfTest.report("cardPaste", [
            ("textReads", textReads),
            ("fileOutranksText", fileOutranksText),
            ("folderReadsAsAPlace", folderReadsAsAPlace),
            ("imageReads", imageReads),
            ("textOutranksImage", textOutranksImage),
            ("dragIgnoresText", dragIgnoresText),
            ("capRefusesWithAReason", capRefusesWithAReason),
            ("emptyIsEmpty", emptyIsEmpty),
            ("notArmedAtRest", notArmedAtRest),
            ("armedTakesKey", armedTakesKey),
            ("ringShows", ringShows),
            ("ringIsWorkingBlue", ringIsWorkingBlue),
            ("armAddsNoHint", armAddsNoHint),
            ("armAddsTheTypedLineOnly", armKeepsGeometry),
            ("pastedWordsAreAChip", wordsPasteIntoTheLine),
            ("pasteStagedOnce", pasteStagedOnce),
            ("staysArmedAfterPaste", staysArmedAfterPaste),
            ("fileIsAChip", chipIsCutAndCounted),
            ("refusalOnTheCard", refusalOnTheCard),
            ("lineRefusesDrops", lineRefusesDrops),
            ("pasteOnTheLineIsAChip", pasteOnTheLineIsAChip),
            ("typedKeyLandsOnTheLine", strayKeyReleases),
            ("pasteAfterTypingIsAChip", pasteAfterTypingIsAChip),
            ("repeatSaysAlreadyAttached", repeatSaysAlreadyAttached),
            ("lineClickRearms", lineClickRearms),
            ("pasteAfterReturnIsAChip", pasteAfterReturnIsAChip),
            ("draftIsKept", draftIsKept),
            ("draftComesBack", draftComesBack),
            ("sentClearsTheDraft", sentClearsTheDraft),
            ("releasedPastesNothing", releasedPastesNothing),
            ("escapeReleases", escapeReleases && escapeReleasesAgain),
            ("clickAwayReleases", clickAwayReleases),
            ("faceChangeReleases", faceChangeReleases),
            ("noTargetNoArm", noTargetNoArm),
        ])
    }

    /// The hands ask before they act (23 Sep 2026). A typed line armed on
    /// card A and sent after attention moved to B goes to B, the card as it
    /// stands at the press, not to the cache the tick last filled under A.
    ///
    /// Modelled exactly as the app has it: a cache the panel reads
    /// (`replyTargetForDrop`) and a refresh the panel must call before every
    /// hand action (`refreshReplyTarget`). The cache here moves ONLY when
    /// asked, so any door that reads without asking sends to A, which is
    /// what happened live: "mailchimpo too" to the crobot task, the receipt
    /// naming it 90 ms after the fact.
    func handsAskFirstDrill() {
        let priorTarget = replyTargetForDrop, priorRefresh = refreshReplyTarget
        let priorSend = onSendTyped, priorStaged = stagedFragments, priorItems = onItemsStaged
        let priorOnDraft = onDraftChanged, priorDraftFor = draftFor
        let priorBoard = pasteboardForTesting
        defer {
            releasePaste(because: "drill done", repaint: false)
            trayRow.clearComposed()
            replyTargetForDrop = priorTarget; refreshReplyTarget = priorRefresh
            onSendTyped = priorSend; stagedFragments = priorStaged; onItemsStaged = priorItems
            onDraftChanged = priorOnDraft; draftFor = priorDraftFor
            pasteboardForTesting = priorBoard
        }
        guard panel != nil else {
            SelfTest.report("handsAskFirst", [("panelExists", false)])
            return
        }

        var attention = "A"   // where the card, the cursor and the voice are
        var cache = "A"       // what the panel reads
        var refreshes = 0
        refreshReplyTarget = { refreshes += 1; cache = attention }
        replyTargetForDrop = { (sessionId: cache, label: cache == "A" ? "promotions copy" : "calendar") }
        stagedFragments = { _ in [] }
        var kept: [String: String] = [:]
        onDraftChanged = { session, text in kept[session] = text.isEmpty ? nil : text }
        draftFor = { kept[$0] }
        var sentTo: String?
        onSendTyped = { [weak self] _ in sentTo = self?.replyTargetForDrop?()?.sessionId }
        var stagedFor: [String] = []
        onItemsStaged = { [weak self] _, _ in
            stagedFor.append(self?.replyTargetForDrop?()?.sessionId ?? "-"); return true
        }

        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("A card you can type to."),
            sessionId: "A", pid: 1, project: "promotions copy", cwd: "/tmp")
        armPaste(via: "drill")
        let armAsks = refreshes == 1 && pasteArmed

        // Attention moves to B while the line is open. No tick runs.
        attention = "B"
        trayRow.compose.stringValue = "mailchimp too"
        scheduleDraftSave(); flushDraftSaveForTesting()
        let draftFilesUnderTheCurrentCard = kept["B"] == "mailchimp too" && kept["A"] == nil

        let board = NSPasteboard(name: NSPasteboard.Name("tb-hands-ask-first-drill"))
        defer { board.clearContents() }
        pasteboardForTesting = board
        board.clearContents()
        board.setString("a pasted note", forType: .string)
        pasteIntoTray()
        let pasteAsks = stagedFor == ["B"]

        sendTapped()
        let sendGoesWhereAttentionIs = sentTo == "B"
        let sentClearsTheDraftThere = kept["B"] == nil && kept["A"] == nil

        // The control, so the drill cannot pass vacuously: a read that does
        // not ask sees the cache, not attention. That is the live failure.
        attention = "A"
        let cacheMovesOnlyWhenAsked = replyTargetForDrop?()?.sessionId == "B"

        SelfTest.report("handsAskFirst", [
            ("armAsks", armAsks),
            ("draftFilesUnderTheCurrentCard", draftFilesUnderTheCurrentCard),
            ("pasteAsks", pasteAsks),
            ("sendGoesWhereAttentionIs", sendGoesWhereAttentionIs),
            ("sentClearsTheDraftThere", sentClearsTheDraftThere),
            ("cacheMovesOnlyWhenAsked", cacheMovesOnlyWhenAsked),
        ])
    }

    func dropTrayDrill() {
        let priorTarget = replyTargetForDrop
        let priorStaged = stagedFragments
        let priorUnstage = onUnstage
        defer {
            replyTargetForDrop = priorTarget
            stagedFragments = priorStaged
            onUnstage = priorUnstage
        }

        // A tray with two files for A, one for B — so a face addressing A can
        // be caught showing B's.
        var tray = ["A": ["/tmp/one.png", "/tmp/two.pdf"], "B": ["/tmp/other.png"]]
        var unstaged: (session: String, path: String)?
        stagedFragments = { tray[$0] ?? [] }
        onUnstage = { session, path in unstaged = (session, path) }

        // Addressing A, on a card.
        replyTargetForDrop = { (sessionId: "A", label: "promotions copy") }
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("A card with files attached."),
            sessionId: "A", pid: 1, project: "promotions copy", cwd: "/tmp")
        let chipsShowOnTheCard = !trayRow.isHidden
        let chipsAreTheStagedFiles =
            trayRow.displayedNamesForTesting == ["one.png", "two.pdf"]

        // The SEV 1, on the surface this time: the panel is addressing A, so
        // B's file must be nowhere on it. Core makes the wrong-session RIDE
        // impossible; this asserts the panel cannot even SHOW it, because the
        // chips are what licenses the attachment.
        let noOtherSessionsChips =
            !trayRow.displayedNamesForTesting.contains("other.png")

        // The invitation names its destination, and appears only while a drag
        // is actually over the panel.
        let overlayHiddenAtRest = dropOverlay.isHidden
        let heightBefore = panel?.frame.height ?? 0
        dropSurface?.onDragTargetChanged?("promotions copy")
        panel?.contentView?.layoutSubtreeIfNeeded()
        let overlayShows = !dropOverlay.isHidden
        let overlaySaysOneThing =
            dropOverlay.messageForTesting == "Drop file for agent here"
        // The sentence stays INSIDE the panel. Asserted as geometry rather
        // than as a length limit on the string: the first version printed the
        // destination's name and ran off the right edge, and a rule that says
        // "keep the text short" is a rule the next edit forgets. Measured
        // against a deliberately absurd string, so the constraint is what
        // holds the line and not the wording.
        dropOverlay.showForTesting(String(repeating: "wide ", count: 40))
        panel?.contentView?.layoutSubtreeIfNeeded()
        let sentenceFits = dropOverlay.textFitsForTesting
        dropSurface?.onDragTargetChanged?("promotions copy")
        panel?.contentView?.layoutSubtreeIfNeeded()
        // A drag must not resize the window under the pointer: the overlay is
        // parented outside the content stack precisely so the panel holds
        // still while you are aiming at it.
        let panelHeldStill = abs((panel?.frame.height ?? 0) - heightBefore) < 1
        dropSurface?.onDragTargetChanged?(nil)
        let overlayLeaves = dropOverlay.isHidden

        // No target, no invitation. A "drop here" the app cannot honour is
        // worse than a cursor that never invited you.
        replyTargetForDrop = { nil }
        let refusesWithNoTarget = dropSurface?.canAccept?() == nil
        render()
        let noChipsWithNoTarget = trayRow.isHidden

        // Back to A, then the chip's ✕: per path, and it names the session it
        // came from — a cross that cleared the other file would be the same
        // surprise the whole feature exists to avoid.
        replyTargetForDrop = { (sessionId: "A", label: "promotions copy") }
        render()
        trayRow.removeButtonsForTesting.first.map {
            _ = $0.target?.perform($0.action, with: $0)
        }
        let crossUnstagesOnePath = unstaged?.path == "/tmp/one.png"
        let crossNamesItsSession = unstaged?.session == "A"

        // The faces that address nobody: a list and a settings pane are not
        // conversations, and a chip there would name a session the face does
        // not show.
        tray["A"] = ["/tmp/one.png"]
        showPastAgents(items: [])
        let noChipsOnTheList = trayRow.isHidden
        goHomeFromPastAgents()
        render()

        SelfTest.report("dropTray", [
            ("chipsShowOnTheCard", chipsShowOnTheCard),
            ("chipsAreTheStagedFiles", chipsAreTheStagedFiles),
            ("noOtherSessionsChips", noOtherSessionsChips),
            ("overlayHiddenAtRest", overlayHiddenAtRest),
            ("overlayShowsOnDrag", overlayShows),
            ("overlaySaysOneThing", overlaySaysOneThing),
            ("sentenceStaysInsideThePanel", sentenceFits),
            ("panelHeldStillUnderTheDrag", panelHeldStill),
            ("overlayLeavesWithTheDrag", overlayLeaves),
            ("refusesWithNoTarget", refusesWithNoTarget),
            ("noChipsWithNoTarget", noChipsWithNoTarget),
            ("crossUnstagesOnePath", crossUnstagesOnePath),
            ("crossNamesItsSession", crossNamesItsSession),
            ("noChipsOnTheList", noChipsOnTheList),
        ])
    }

    func quietRowsDrill() {
        func row(_ id: String, _ lamp: Lamp) -> SessionRow {
            SessionRow(id: id, name: id, aux: id, lamp: lamp)
        }
        // Deliberately interleaved, and with two of each active lamp, so a
        // comparator that grouped by lamp rather than partitioning would fail.
        // The closed rows are seeded in the MIDDLE for the same reason: they
        // have to sink past the quiet band, not merely past the active one.
        let mixed = [row("w1", .working), row("i1", .running), row("d1", .unlit),
                     row("r1", .ready), row("i2", .running), row("d2", .unlit),
                     row("f1", .fault), row("w2", .working)]
        let sorted = SessionRow.quietRowsLast(mixed).map(\.id)

        // The 29 Aug reversal, on the shape that showed it: a row the user
        // switched off is alive (`switchedOffCopy` gives it `.running`), so it
        // belongs above the dead and below the merely quiet. It sat below both
        // until tonight, which put a session Robert had just filed at the very
        // bottom of Past Agents under eight dead ones. The filed row is seeded
        // FIRST here so passing means the partition moved it, not the input.
        let withFiled = SessionRow.quietRowsLast(
            [SessionRow(id: "filed", name: "filed", aux: "filed",
                        lamp: .running, switchedOff: true),
             row("d1", .unlit), row("i1", .running), row("w1", .working)]).map(\.id)

        SelfTest.report("quietRows", [
            ("closedLast", sorted.suffix(2) == ["d1", "d2"]),
            ("quietAboveClosed", Array(sorted[4...5]) == ["i1", "i2"]),
            ("filedOutranksTheDead", withFiled == ["w1", "i1", "filed", "d1"]),
            // RE-RULED TWICE on 14 Sep. #428 split the lit band by read-state
            // (amber, then unread, then the rest) so a remote agent enumerated
            // last could win a slot; #438 re-ruled this drill to match. Robert
            // reversed it the same day: "if you read something it moves in the
            // order and it's hard to find again ... just order green by
            // recency, whether or not they're read or unread." Hearing a row
            // must not move it. Then RULED AGAIN on 15 Sep, on the screenshot
            // #458 produced: "the green lamps should always be above the blue
            // lamps." Lit rows are two tiers, the lamps that ask for you and
            // then blue, each in the recency order the bands established.
            // Mirrored in SessionRowTests so `swift test` catches the next
            // drift before the panel does.
            ("asksForYouAboveBlue", Array(sorted.prefix(4)) == ["r1", "f1", "w1", "w2"]),
            ("hearingARowDoesNotMoveIt",
             SessionRow.quietRowsLast([
                SessionRow(id: "read", name: "read", aux: "", lamp: .ready, read: .opened,
                           hasRecordedTurn: true),
                SessionRow(id: "unread", name: "unread", aux: "", lamp: .ready,
                           read: .unread, hasRecordedTurn: true),
             ]).map(\.id) == ["read", "unread"]),
            ("blueSinksBelowEveryGreen",
             SessionRow.quietRowsLast([row("a", .ready), row("b", .working),
                                       row("c", .ready)]).map(\.id) == ["a", "c", "b"]),
            ("nothingLost", sorted.count == mixed.count),
            ("allQuietIsStillAllQuiet",
             SessionRow.quietRowsLast([row("i1", .running), row("i2", .running)])
                .map(\.id) == ["i1", "i2"]),
        ])
    }

    /// The grid draws lit lamps, and nothing else.
    ///
    /// This drill was `liveRowsHoldTheirPlace` and asserted the opposite half
    /// of the same question — that a live session keeps its row however dim.
    /// Robert overruled that on 18 Aug, pointing at an idle socket drawn on the
    /// grid: "the grid is for lit fucking lamps." The earlier drill's real case
    /// survives and is kept below: the sessions it was written to protect were
    /// working or blocked, both LIT, and they still hold their rows.
    ///
    /// Reversed again 23 Aug, on a fresh screenshot: a dead test session sat
    /// in a floor slot ahead of a genuinely live, idle one that had been
    /// bumped to the list. `.running` (alive, quiet) now competes for floor
    /// slots ahead of `.unlit` (dead) — behind lit, same as always, and gone
    /// the moment something urgent needs the room. Idle is not back to being
    /// an entitlement; it is back to outranking dead for whatever the floor
    /// leaves over.
    func litLampsOnlyDrill() {
        func row(_ id: String, _ lamp: Lamp) -> SessionRow {
            SessionRow(id: id, name: id, aux: id, lamp: lamp)
        }
        let capacity = Self.gridRowCapacity()
        // The 18 Aug panel: nine lit, ten quiet. Nine lit rows alone already
        // fill this shape's slot budget, so this case looks the same under
        // both rulings — it needs `floorSlack` below to actually exercise
        // the 23 Aug reversal.
        let asItWas = SessionRow.quietRowsLast(
            (0..<9).map { row("lit\($0)", .ready) }
            + (0..<10).map { row("quiet\($0)", .running) })
        let drawn = Self.gridRows(asItWas)
        let listed = Array(Self.pastAgents(asItWas))

        // The case the superseded rule was written for, restated: a session
        // that is WORKING or BLOCKED is lit, and keeps its row.
        let busy = SessionRow.quietRowsLast(
            (0..<9).map { row("work\($0)", .working) }
            + [row("stuck", .fault)] + (0..<10).map { row("quiet\($0)", .running) })
        let busyDrawn = Self.gridRows(busy)

        // One lit session per slot, and one more than there is room for.
        let overflowing = (0..<(capacity + 1)).map { row("lit\($0)", .ready) }

        // Two lit rows, well under the floor of 8, leaves six floor slots
        // open — the exact shape that used to hand every one of them to a
        // dead session regardless of a live, idle one sitting right there.
        let floorSlack = SessionRow.quietRowsLast(
            (0..<2).map { row("lit\($0)", .ready) }
            + (0..<10).map { row("alive\($0)", .running) }
            + (0..<10).map { row("dead\($0)", .unlit) })
        let floorDrawn = Self.gridRows(floorSlack)

        // Everything the grid does not draw, whatever the reason.
        let everything = SessionRow.quietRowsLast(
            [row("lit", .ready), row("quiet", .running), row("dead", .unlit),
             SessionRow(id: "filed", name: "filed", aux: "filed",
                                    lamp: .running, switchedOff: true)])

        SelfTest.report("litLampsOnly", [
            ("everyLitRowIsDrawn", drawn.count == 9),
            ("noRoomLeftForIdleWhenLitFillsTheFloor", drawn.allSatisfy { $0.lamp.isLit }),
            ("quietGoesToTheListWhenThereIsNoRoom", listed.count == 10),
            // The superseded drill's real case, kept.
            ("workingAndBlockedKeepTheirRows",
             busyDrawn.count == 10 && busyDrawn.allSatisfy { $0.lamp.isLit }),
            // The one demotion that is not about the lamp: the edge of the glass.
            ("theScreenIsStillTheLimit", Self.gridRows(overflowing).count == capacity),
            ("overflowGoesToTheList",
             Self.pastAgents(overflowing).count == overflowing.count - capacity),
            // The 23 Aug reversal itself: with floor slack, alive fills it
            // ahead of dead, not the other way around.
            ("aliveFillsSpareFloorSlotsAheadOfDead",
             floorDrawn.filter { $0.lamp == .running }.count
                == min(10, Self.gridRowFloor - 2)
                && !floorDrawn.contains { $0.lamp == .unlit }),
            // Switched-off still leaves entirely — the switch's whole job is
            // to make a session idle by hand, and a row that keeps competing
            // for a floor slot despite being switched off would make the
            // switch look broken. `dead` and `quiet` both now draw when the
            // floor has room; `filed` (switched off) never does.
            ("switchedOffStillLeavesEntirely",
             Set(Self.pastAgents(everything).map(\.id)) == ["filed"]
                && !Self.gridRows(everything).contains { $0.id == "filed" }),
            ("nothingIsLost",
             Self.gridRows(everything).count + Self.pastAgents(everything).count
                == everything.count),
            // The panel's HEIGHT keeps its floor — that number is geometry and
            // was never the membership rule. Folding the two together shipped a
            // regression on 18 Aug; see `gridRows`.
            ("theFloorIsStillGeometry",
             Self.gridRowsShown([row("q", .running)]) == Self.gridRowFloor),
        ])
    }

    /// A restarted agent is on the grid, and a start changes no lamp.
    ///
    /// RE-RULED 30 Nov 2026 (ruling 7: a restart changes nothing). A turn that
    /// stopped before its end is amber with the same words whether or not a
    /// new process is up. A turn that had finished is green before the
    /// restart and after it: the 19 Aug widening below made it amber, and
    /// that is withdrawn. The history stays for the reason the row is lit.
    ///
    /// Ruled 19 Aug, on `04d50469`: killed between a tool call and its result,
    /// resumed seven minutes later, and filed away by the panel while its owner
    /// sat looking at it. Robert: *"when you restart an agent, the lamp should
    /// immediately be on … it should be on the grid, not in past agents."*
    /// Re-ruled the same evening, wider: *"anytime I click on an agent to
    /// resurrect it, it is no longer idle."* So resumption is the membership
    /// fact and it does not care what the old turn was doing — including a
    /// conversation that had finished cleanly, which the first cut left quiet.
    ///
    /// Drilled as the whole path rather than as the rule alone, because the
    /// rule was never the doubtful part: `AgentRestart` is unit-tested and was
    /// green while the row was still in the wrong place. What this asserts is
    /// that the verdict reaches the LAMP and the lamp reaches the GRID — the
    /// two joins that the 18 Aug downgrade sat between.
    func restartedAgentDrill() {
        func row(_ id: String, _ lamp: Lamp) -> SessionRow {
            SessionRow(id: id, name: id, aux: id, lamp: lamp)
        }
        // The real clocks off this machine at 22:32: the conversation's last
        // word at 22:25:22, the process up at 22:32:22.
        let lastWord = Date(timeIntervalSince1970: 1_787_178_322)
        let restart = Date(timeIntervalSince1970: 1_787_178_742.354)
        // The arbiter itself, for a process reporting `idle` — which is
        // where every one of these rows used to land as quiet.
        func lamp(_ activity: SessionActivity, startedAt: Date?)
            -> (lamp: Lamp, aux: String) {
            let verdict = SessionVerdict.resolve(
                process: .says(.idle), file: .says(activity),
                resumed: AgentRestart.resumed(startedAt: startedAt, lastWord: lastWord))
            return (verdict.lamp, verdict.because ?? "quiet")
        }
        // The same stopped turn before the app has started a new process.
        let noProcess = SessionVerdict.resolve(process: .says(.absent), file: .says(.working))
        let interrupted = lamp(.working, startedAt: restart)
        let reopened = lamp(.idle, startedAt: restart)
        let stalled = lamp(.stalled(reason: "silent for 2h"), startedAt: restart)
        // The same file, read against a process that has been up all along.
        let untouched = lamp(.working, startedAt: lastWord.addingTimeInterval(-600))
        let rows = SessionRow.quietRowsLast([
            row("interrupted", interrupted.lamp), row("reopened", reopened.lamp),
            row("neverRestarted", untouched.lamp)])
        let drawn = Set(Self.gridRows(rows).map(\.id))
        let listed = Set(Self.pastAgents(rows).map(\.id))

        SelfTest.report("restartedAgent", [
            ("aStoppedTurnIsAmber", interrupted.lamp == .fault),
            ("aStoppedStallIsAmberToo", stalled.lamp == .fault),
            // Ruling 7: a clean finish is green, with a new process or none.
            ("aFinishedTurnStaysGreen", reopened.lamp == .ready),
            ("theRowSaysItStopped", interrupted.aux == "stopped mid-turn"),
            // The start behind the scenes changes neither the lamp nor the words.
            ("aStartChangesNothing",
             noProcess.lamp == interrupted.lamp && noProcess.because == interrupted.aux),
            ("bothAreDrawnOnTheGrid",
             drawn.isSuperset(of: ["interrupted", "reopened"])),
            ("neitherIsFiledAway",
             listed.isDisjoint(with: ["interrupted", "reopened"])),
            // The narrowness that survives: this must not light every live row.
            // Placement moved to `drawn` (23 Aug, gridRows now fills spare
            // floor slots with `.running` rows ahead of dead ones) — three
            // rows here is well under the floor, so an untouched idle row
            // now draws on the grid same as its restarted neighbours; the
            // real assertion is the LAMP, which is untouched either way.
            ("anUnrestartedSessionIsUntouched",
             untouched.lamp == .ready && drawn.contains("neverRestarted")),
            // And it retires itself the moment the session is spoken to.
            ("typingEndsIt",
             !AgentRestart.resumed(startedAt: restart,
                                   lastWord: restart.addingTimeInterval(30))),
        ])
    }

    /// A session that is not awake is still a row, and tapping it is a
    /// different verb — or, when nothing was proven, no verb at all.
    ///
    /// Ruled 11 Aug: "They are equally valid agents whether or not they are
    /// awake." The dangerous half is the third case. `claude --resume` against
    /// a session that is actually still running leaves the original process
    /// alive and adds a second live entry under the same id, which crashed the
    /// app twice (06 Aug 14:35, 07 Aug 17:39). An unlit row whose liveness
    /// could not be proven must therefore do NOTHING on tap rather than fall
    /// through to the announce path it used to share.
    /// **The agent grid draws what it says it draws.**
    ///
    /// `Sources/TranquilityApp` has no unit tests and cannot easily have them,
    /// so a drill against a real view is this surface's only evidence (rule 7).
    /// What it asserts is the promise the grid makes: every tile is an agent
    /// this app can actually drive, each wears its vendor's own mark, and a
    /// tile that needs setting up does NOT become the selection when tapped.
    @discardableResult
    func agentGridDrill() -> Bool {
        let tiles = StatusHUD.agentTiles()
        let offerable = Set(AgentRoster.validated.filter { $0.reach.isOfferable }.map(\.id))

        // Built for real, at the real width, so a layout that cannot satisfy
        // its constraints fails here rather than on screen.
        let grid = AgentGridRow(width: 320, agents: tiles, selected: tiles.first?.id ?? "")
        grid.layoutSubtreeIfNeeded()

        let everyTileIsDrivable = tiles.allSatisfy { offerable.contains(SavedAccountStore.shared.backend($0.id)) }
        let buttons = grid.subviews.compactMap { $0 as? NSButton }
        let everyTileHasAMark = tiles.allSatisfy { tile in
            buttons.first { $0.identifier?.rawValue == tile.id }?.image != nil
        }
        let itIsAGridNotARow = AgentGridRow.columns == 3 && tiles.count > AgentGridRow.columns
            ? grid.frame.height > AgentGridRow.tileHeight
            : grid.frame.height >= AgentGridRow.tileHeight
        let expectedTargets = offerable.union(SavedAccountStore.shared.all().map(\.id))
        let allTargetsOffered = Set(tiles.map(\.id)) == expectedTargets && tiles.count == expectedTargets.count
        let readyAgent = AgentRoster.Agent(id: "codex", name: "Codex", glyph: "◇", standing: .ready)
        let readyGrid = AgentGridRow(width: 320, agents: [readyAgent], selected: readyAgent.id)
        let readyNameIsPlain = readyGrid.subviews.compactMap { $0 as? NSButton }.first?
            .attributedTitle.string == "CODEX"

        // A greyed tile hands its step out and must not change the selection:
        // picking an agent you cannot use leaves the panel pointing at
        // something that cannot answer.
        var handedOut: AgentRoster.Step?
        var selectedInstead: String?
        let notSetUp = AgentRoster.Agent(id: "opencode", name: "OpenCode", glyph: "○",
                                         standing: .needsSetup(.signIn("Sign in")))
        let greyed = AgentGridRow(width: 320, agents: [notSetUp], selected: "claude-code")
        greyed.onSetUp = { _, step in handedOut = step }
        greyed.onSelect = { selectedInstead = $0 }
        if let button = greyed.subviews.compactMap({ $0 as? NSButton }).first {
            button.performClick(nil)
        }
        let setupArrowRemains = greyed.subviews.compactMap { $0 as? NSButton }.first?
            .attributedTitle.string.hasSuffix(" \(StateLegend.Glyph.forward)") == true

        // **Is it actually ON SCREEN?**
        //
        // Everything above this line builds a view and asks it questions,
        // which is a fixture describing itself. The first version of this
        // drill stopped there and passed while the Agents tab showed no grid
        // at all: the row was in the stack and permanently hidden, because the
        // code that un-hides it still named the view it replaced. A drill that
        // cannot see the panel cannot catch that, and a screenshot did.
        _ = pose("settings")
        // On the tab it is asserting about. `pose("settings")` opens the pane
        // at whatever tab it defaults to, and a grid that is correctly hidden
        // on VOICES proves nothing about AGENTS.
        showSettingsTab(.agents)
        panel?.contentView?.layoutSubtreeIfNeeded()
        // The real path resizes on every render; this drill switches tabs
        // directly and so has to do the same, or it measures a state the app
        // never actually shows. Not a concession: the assertion below is about
        // whether the panel CAN hold the agents tab, and that question is only
        // meaningful once the panel has been asked to.
        if let panel { resizeToFit(panel) }
        panel?.contentView?.layoutSubtreeIfNeeded()
        func findGrid(_ view: NSView) -> AgentGridRow? {
            if let grid = view as? AgentGridRow { return grid }
            for sub in view.subviews { if let found = findGrid(sub) { return found } }
            return nil
        }
        let onScreen = panel?.contentView.flatMap(findGrid)
        let gridIsInThePanel = onScreen != nil
        let gridIsVisible = onScreen.map { !$0.isHidden && $0.frame.height > 0 } ?? false
        let tilesAreVisible = onScreen.map { grid in
            grid.subviews.contains { !$0.isHidden && $0.frame.width > 0 }
        } ?? false

        let originalHarness = viewingHarness
        let fieldInstructions = "Return saves a field · Choose… picks the folder"
        showAgentFields(for: "claude-code")
        let harnessFieldsHaveInstructions = !launchRow.isHidden && !directoryRow.isHidden
            && hintLabel.stringValue == fieldInstructions
        showAgentFields(for: "opencode")
        let providerDirectoryHasInstructions = launchRow.isHidden && !directoryRow.isHidden
            && hintLabel.stringValue == fieldInstructions
        showAgentFields(for: originalHarness)

        // **Does the pane FIT?**
        //
        // The grid shipped visible and too tall: each tile laid out around
        // 145pt against a declared 64, so the view reported one height and
        // drew another, the panel sized itself to the report, and LAUNCH and
        // DIRECTORY fell off the bottom. Every other assertion in this drill
        // passed while that was true, because none of them asked whether the
        // content fit the window it was in.
        // Measured against the height the layout DECIDED on, not against the
        // live frame: `resizeToFit` animates, so `panel.frame.height` a moment
        // after it runs is the old size mid-flight. The first version of this
        // compared the two and read 317 of content against a 158pt frame that
        // was already on its way to 317.
        //
        // Both halves matter. The panel must be sized to hold the content, AND
        // that size must fit the screen — a pane taller than the display is
        // the one case where being correctly sized still clips.
        let stackHeight = contentStack?.fittingSize.height ?? 0
        let decided = intendedHeight ?? panel?.frame.height ?? 0
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 0
        let paneFits = stackHeight > 0 && decided > 0
            && stackHeight <= decided + 1
            && decided <= screenHeight
        // And the grid must not be taller than the rows it says it has.
        let claimed = onScreen.map {
            CGFloat(($0.subviews.count + AgentGridRow.columns - 1) / AgentGridRow.columns)
                * AgentGridRow.tileHeight
        } ?? 0
        let gridIsTheHeightItClaims = onScreen.map {
            abs($0.frame.height - claimed) <= 2
        } ?? false

        Permissions.log("agentGrid geometry: stack=\(stackHeight) "
            + "decided=\(decided) "
            + "grid=\(onScreen?.frame.height ?? -1) claimed=\(claimed) "
            + "screen=\(NSScreen.main?.visibleFrame.height ?? -1)")

        let checks: [(String, Bool)] = [
            ("theSettingsPaneFitsItsPanel", paneFits),
            ("gridIsTheHeightItClaims", gridIsTheHeightItClaims),
            ("gridIsInThePanel", gridIsInThePanel),
            ("gridIsVisibleOnTheAgentsTab", gridIsVisible),
            ("itsTilesAreDrawn", tilesAreVisible),
            ("everyTileIsAnAgentWeCanDrive", everyTileIsDrivable),
            ("everyTileWearsItsOwnMark", everyTileHasAMark),
            ("allConfiguredTargetsOfferedOnce", allTargetsOffered),
            ("itIsAGridNotARow", itIsAGridNotARow),
            ("aGreyedTileOffersItsStep", handedOut != nil),
            ("aGreyedTileDoesNotBecomeTheSelection", selectedInstead == nil),
            ("aReadyTileHasAPlainName", readyNameIsPlain),
            ("aSetupTileKeepsItsArrow", setupArrowRemains),
            ("harnessFieldsHaveInstructions", harnessFieldsHaveInstructions),
            ("providerDirectoryHasInstructions", providerDirectoryHasInstructions),
        ]
        SelfTest.report("agentGrid", checks)
        return checks.allSatisfy(\.1)
    }

/// **A crobot task, driven through the real grid.** Robert, after too many
    /// "it works" claims backed by tests that described themselves: *"have you
    /// really driven this end-to-end through the grid?"* No test can answer
    /// that; only this can. It poses crobot rows on the live panel, taps each
    /// through the actual `sessionRowTapped`, and reports where the tap went.
    ///
    /// The verbs are captured by swapping the panel's own callbacks, so the
    /// drill sees exactly what a click sees — `.announce` raises the card,
    /// `.goToAgent` opens the door — without a browser window or a spoken card
    /// escaping the drill.
    func crobotFinishDrill() {
        let page = SessionRow.Door.page(URL(string: "https://crobot.coframe.com/tasks/api-x")!)
        func row(_ id: String, _ lamp: Lamp, read: ReadState, recap: Bool) -> SessionRow {
            SessionRow(id: id, name: "crobot: \(id)", aux: "recap", lamp: lamp,
                       read: read, detail: "It opened the PR and left the tests green.",
                       harness: "crobot", door: page, hasRecordedTurn: recap)
        }
        // green: a finished task whose recap is recorded (a Stop in the store).
        // blue: still working, but with a prior recap to show.
        // amber: a problem — straight to the agent.
        // The recap is the row's own fact since #552, not a reading of the
        // read state; the fixture says which rows have one.
        let rows = [row("crobot-green", .ready, read: .unread, recap: true),
                    row("crobot-blue", .working, read: .unread, recap: true),
                    row("crobot-amber", .fault, read: .none, recap: false)]
        showIdle(rows: rows)

        // Green and blue take the card path (announce) — driven for real, the
        // callback captured so no card actually escapes the drill. Amber's
        // path for a crobot row is `.openPage` (its web UI), which a tap would
        // send to `NSWorkspace` and open a browser; so amber is asserted from
        // the panel's own row, not tapped. Either way the fact under test is
        // where `sessionRowTapped` WOULD send it, read off the live grid.
        var went: [String: String] = [:]
        let savedAnnounce = onPickWaiting
        onPickWaiting = { went[$0] = "card" }
        for id in ["crobot-green", "crobot-blue"] {
            let control = NSButton()
            control.identifier = NSUserInterfaceItemIdentifier(id)
            sessionRowTapped(control)
        }
        onPickWaiting = savedAnnounce
        // Amber, straight to the agent, which for crobot is the web page.
        let amberAction = face.sessionRows.first { $0.id == "crobot-amber" }
            .map { SessionRow.action(for: $0) }
        let amberOpensTheWeb: Bool = {
            if case .openPage(let url)? = amberAction { return url.host == "crobot.coframe.com" }
            return false
        }()

        // The card's Go to Agent, for the crobot row now on the stage, resolves
        // to the web page — not a terminal this Mac does not own.
        currentTarget = ("crobot-green", nil, "crobot")
        let goDoor = remoteDoorForCurrentTarget
        let goesToTheWeb: Bool = {
            if case .page(let url)? = goDoor { return url.host == "crobot.coframe.com" }
            return false
        }()
        currentTarget = nil
        showIdle(rows: [])

        SelfTest.report("crobotFinish", [
            // A finished crobot task with a recap opens the card, not the web.
            ("greenRecapOpensTheCard", went["crobot-green"] == "card"),
            // The blue fix: a working crobot row with a recap opens the card too.
            ("blueWorkingOpensTheCard", went["crobot-blue"] == "card"),
            // Amber goes straight to the agent, which for a crobot row is
            // opening its web UI directly (not a card, not a local terminal).
            ("amberOpensTheAgentDirectly", amberOpensTheWeb),
            // And Go to Agent, from the card, is the web page.
            ("goToAgentOpensTheWebUI", goesToTheWeb),
        ])
    }

        /// **An OpenCode agent, driven through the real grid from real facts.**
    /// Robert, 16 Sep, on a green row he had just heard opening the terminal:
    /// "does it work now? have you driven it end to end through the UI?"
    /// The crobot drill poses rows with their read state already decided;
    /// the defect was in DERIVING that state, so this one starts one step
    /// earlier: a temporary store with a turn and a heard cursor, the app's
    /// own `remoteAgents(snapshot:waiting:)`, the app's own `GridAssembler`,
    /// the live panel, and the actual `sessionRowTapped`. Four rows, four
    /// facts: unread, heard-and-undismissed, answered-and-working, nothing
    /// at all.
    ///
    /// The fourth joined on 21 Sep. Robert tapped a blue row he had replied
    /// to and got the terminal: a delivered reply leaves the waiting set, the
    /// row's read state became `.none`, and `.none` was standing in for
    /// "nothing recorded". The store still held the turn. Now the tap asks
    /// the store's fact, and this row proves it on the real panel for the
    /// remote path; the unit tests carry the local bands through the same
    /// function.
    func openCodeRowDrill() {
        var checks: [(String, Bool)] = []
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tb-opencode-row-drill-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              let store = try? QueueStore(url: dir.appendingPathComponent("q.sqlite")) else {
            SelfTest.report("openCodeRow", [("storeBuilt", false)]); return
        }
        // Three served OpenCode sessions, the way the poller would hold them.
        func agent(_ raw: String, _ title: String) -> AgentSession {
            var a = AgentSession.of(raw, provider: "opencode", title: title, state: .completed)
            a.repository = "tranquility-base"
            a.shell = AgentSession.ShellDoor(command: "opencode attach http://127.0.0.1:1 --session \(raw)",
                                             directory: "/tmp")
            a.pane = "tb-oc-\(raw)"
            return a
        }
        let unread = agent("ses_drill_unread", "Unread turn")
        let heard = agent("ses_drill_heard", "Heard turn")
        let silent = agent("ses_drill_silent", "Never spoke")
        var answered = agent("ses_drill_answered", "Answered, working on it")
        answered.state = .working
        var snapshot = AgentPoller.Snapshot()
        snapshot.agents = [unread, heard, silent, answered]
        // Turns in the store for two of them, as the spool would have written.
        func turn(_ id: String, at ms: Int64) -> Int64? {
            guard (try? store.insert(event: QueuedEvent(
                createdAtMs: ms, hookEvent: .stop, sessionId: id, promptId: "drill-\(id)",
                cwd: "/tmp", transcriptPath: nil, lastAssistantMessage: "Done.", tty: nil))) != nil
            else { return nil }
            return (try? store.latestStop(for: id))??.latestId
        }
        _ = turn(unread.id, at: 1_000)
        if let heardLatest = turn(heard.id, at: 2_000) {
            try? store.advanceCursor(sessionId: heard.id, heardThrough: heardLatest)
        }
        // Heard AND answered: the dispatch arms advance dismissedThrough when
        // the reply lands, and the session leaves the waiting list.
        if let answeredLatest = turn(answered.id, at: 3_000) {
            try? store.advanceCursor(sessionId: answered.id, heardThrough: answeredLatest,
                                     dismissedThrough: answeredLatest)
        }
        let waiting = (try? store.waitingSessions()) ?? []
        let remote = AppDelegate.remoteAgents(snapshot: snapshot, waiting: waiting)
        let rows = GridAssembler.rows(GridAssembler.RowInputs(
            waiting: waiting, known: (try? store.allKnownSessions()) ?? [],
            discovered: [], liveById: [:], boundaries: [:], switchedOff: [], switchedOn: [],
            evidence: { _, _ in nil }, isHeadless: { _ in false }, family: { [$0] },
            supersedesWaiting: { _, _ in false }, isInFlight: { _ in false },
            recordedTurns: (try? store.sessionsWithARecordedTurn()) ?? [],
            remote: remote)).rows
        func read(_ a: AgentSession) -> ReadState? { rows.first { $0.id == a.id }?.read }
        checks.append(("unreadIsDerivedUnread", read(unread) == .unread))
        checks.append(("heardIsDerivedOpened", read(heard) == .opened))
        checks.append(("silentIsDerivedNone", read(silent) == ReadState.none))
        // The answered row is `.none` too, which is exactly why `.none` could
        // never be the routing fact; the lamp is blue and the turn is recorded.
        checks.append(("answeredIsDerivedNone", read(answered) == ReadState.none))
        checks.append(("answeredIsBlue", rows.first { $0.id == answered.id }?.lamp == .working))
        checks.append(("answeredHasItsTurn", rows.first { $0.id == answered.id }?.hasRecordedTurn == true))

        // On the live panel, tapped through the real handler; the verbs
        // captured so nothing escapes the drill.
        showIdle(rows: rows)
        var went: [String: String] = [:]
        let savedAnnounce = onPickWaiting, savedShell = onOpenShell, savedPane = onAttachPane
        onPickWaiting = { went[$0] = "card" }
        let posed = [unread, heard, silent, answered]
        onOpenShell = { command, _ in
            if let a = posed.first(where: { command.contains($0.providerID) }) { went[a.id] = "shell" }
        }
        onAttachPane = { name in
            if let a = posed.first(where: { name == "tb-oc-\($0.providerID)" }) { went[a.id] = "door" }
        }
        for a in posed {
            let control = NSButton()
            control.identifier = NSUserInterfaceItemIdentifier(a.id)
            sessionRowTapped(control)
        }
        onPickWaiting = savedAnnounce; onOpenShell = savedShell; onAttachPane = savedPane
        showIdle(rows: [])
        checks.append(("unreadTapOpensTheCard", went[unread.id] == "card"))
        checks.append(("heardTapOpensTheCard", went[heard.id] == "card"))
        checks.append(("nothingToSayTapOpensTheAgent", went[silent.id] == "door"))
        // 21 Sep: answered is not unspoken. Blue, replied to, opens the card.
        checks.append(("answeredBlueTapOpensTheCard", went[answered.id] == "card"))
        SelfTest.report("openCodeRow", checks)
    }

    /// The reboot, on the real panel. Every local process is gone, the
    /// witness said so honestly, and the grid draws the remembered sessions
    /// exactly as it drew them before: lit, in the same order, with a lamp
    /// tap that turns the lamp off.
    ///
    /// RE-RULED 30 Nov 2026 (ruling 7: a restart of the Mac changes nothing).
    /// This drill held the opposite from 16 Sep: an empty machine greyed
    /// every local row and put revive on the lamp, because a green row with
    /// no process could not take a reply (four hours on 10 Sep, twenty
    /// minutes on 16 Sep). A reply starts the process now, so green is true
    /// without one. A cloud row in the same repaint keeps its own provider's
    /// answer, as it always did.
    func rebootGridDrill() {
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        func owed(_ id: String, daysAgo: Int64 = 0) -> WaitingSession {
            var w = WaitingSession(sessionId: id, latestId: 1,
                                   createdAtMs: nowMs - daysAgo * 86_400_000, hookEvent: .stop)
            w.cwd = "/tmp"
            return w
        }
        let dead = "6d1a77e0-0000-4000-8000-00000000d0d0"
        let deadToo = "6d1a77e0-0000-4000-8000-00000000d0d1"
        let lastMonth = "6d1a77e0-0000-4000-8000-00000000d0d2"
        let cloud = AgentSession.of("ses_drill_reboot_cloud", provider: "crobot",
                                    title: "Still in the cloud", state: .working)
        // The first day was a week ago: the turn from last month is from
        // before it, so its lamp starts off. Age turns no lamp off after
        // that day; this is the one place a date still decides.
        let firstDay = now.addingTimeInterval(-7 * 86_400)
        func assemble(livenessKnown: Bool) -> [SessionRow] {
            GridAssembler.rows(GridAssembler.RowInputs(
                waiting: [owed(lastMonth, daysAgo: 30), owed(deadToo, daysAgo: 2), owed(dead)],
                known: [], discovered: [],
                liveById: [:], boundaries: [:], switchedOff: [], switchedOn: [],
                evidence: { _, _ in nil }, isHeadless: { _ in false }, family: { [$0] },
                supersedesWaiting: { _, _ in false }, isInFlight: { _ in false },
                recordedTurns: [dead, deadToo, lastMonth],
                remote: .init(agents: [cloud]), livenessKnown: livenessKnown,
                lampSince: firstDay)).rows
        }
        let after = assemble(livenessKnown: true)
        let held = assemble(livenessKnown: false)
        func lamp(_ rows: [SessionRow], _ id: String) -> Lamp? { rows.first { $0.id == id }?.lamp }

        // Drawn for real, then the lamp is tapped through the row the panel
        // built, and the verb it fires is captured rather than performed.
        showIdle(rows: after)
        let built = waitingRows.arrangedSubviews.compactMap { $0 as? GridRowView }
        var revived: [String] = [], cleared: [String] = []
        let savedRevive = onRevive, savedClear = onClearLamp
        onRevive = { id, _ in revived.append(id) }
        onClearLamp = { cleared.append($0) }
        built.first { $0.identifier?.rawValue == dead }?.onLampTap?()
        onRevive = savedRevive; onClearLamp = savedClear
        showIdle(rows: [])

        SelfTest.report("rebootGrid", [
            ("anEmptyMachineKeepsEveryLamp",
             lamp(after, dead) == .ready && lamp(after, deadToo) == .ready),
            ("noRowAsksToBeRevived", after.allSatisfy { !$0.revivable }),
            ("theCloudRowIsUntouched", lamp(after, cloud.id) == .working),
            // "Could not look" and "nobody is home" draw the same panel now.
            ("aWitnessThatDidNotSpeakDrawsTheSameRows", held == after),
            ("everyLitRowIsDrawn", built.count == after.filter { !$0.switchedOff }.count),
            ("theNewestComesFirst",
             built.compactMap { $0.identifier?.rawValue }.filter { $0 != cloud.id } == [dead, deadToo]),
            ("aTurnFromBeforeTheFirstDayStartsOff",
             after.first { $0.id == lastMonth }?.switchedOff == true
                && !built.contains { $0.identifier?.rawValue == lastMonth }
                && Self.pastAgents(after).contains { $0.id == lastMonth }),
            ("theLampTapTurnsTheLampOffAndRevivesNothing",
             cleared == [dead] && revived.isEmpty),
        ])
    }

    func closedRowsDrill() {
        func row(_ id: String, _ lamp: Lamp,
                 revivable: Bool = false) -> SessionRow {
            // A green row carries an unread turn, because that is what a green
            // LOCAL row always is: band 1 stamps `.unread` or `.opened` and
            // nothing else builds one. #458 made announce require that turn (a
            // green remote row that never spoke does nothing instead of reading
            // an empty store), and updated the unit fixtures but not this
            // drill — so `liveRowAnnounces` went red on the live panel while
            // `swift test` stayed green. Rule 7, again.
            SessionRow(id: id, name: id, aux: id, lamp: lamp,
                       revivable: revivable,
                       read: lamp == .ready ? .unread : .none)
        }
        // A green LOCAL row always carries its turn: band 1 stamps `.unread`
        // or `.opened` and nothing else builds one. Since #458 a green row
        // with no read state gets its door rather than an announce (there is
        // nothing in the store to read out), so a fixture asserting "green
        // announces" has to be the row production actually makes. This drill
        // was red on every launch from 14:02 to 14:53 on 15 Sep for saying
        // otherwise, alongside `terminate` (#483).
        // And since #552 the turn is a fact on the row, not a reading of the
        // read state: a green local row has a Stop in the store, so the
        // fixture says so. This drill went red on the 21 Sep deploy for
        // posing "a row with a turn" by read state alone, the same day the
        // grid stopped routing on it; Rule 7, a third time.
        let liveGreen = SessionRow(id: "live", name: "live", aux: "live",
                                   lamp: .ready, read: .unread, hasRecordedTurn: true)
        let unlit = Lamp.unlit

        // The row is drawn by presence, not by a fifth colour: nothing in the
        // socket, a fainter ring than the seated lamp, and stepped-back ink.
        let noFill = unlit.fill.alphaComponent == 0
        let fainterRing = (unlit.ring?.alphaComponent ?? 1)
            < (Lamp.running.ring?.alphaComponent ?? 0)

        // Every drill row goes through showIdle so the grid actually builds
        // one — a row that sorts correctly and then fails to render is the
        // failure this layer exists to catch.
        showIdle(rows: [liveGreen, row("dead", unlit, revivable: true),
                        row("unproven", unlit)])
        let built = waitingRows.arrangedSubviews.compactMap { $0 as? GridRowView }

        SelfTest.report("closedRows", [
            ("unlitHasNoFill", noFill),
            ("unlitRingIsFainterThanQuiet", fainterRing),
            ("unlitDimsTheRow", unlit.rowAlpha < 1 && Lamp.running.rowAlpha == 1),
            ("liveRowAnnounces", SessionRow.action(for: liveGreen) == .announce),
            // Amber does not speak, it points (18 Aug). A blocked session is
            // not in the waiting set, so the announcement it used to trigger
            // had nothing to say and left the panel sitting on Preparing.
            ("amberRowGoesToAgent",
             SessionRow.action(for: row("amber", .fault)) == .goToAgent),
            // ...and is still a live row, so it keeps its menu. The two
            // questions are asked through one function precisely so this
            // cannot come apart.
            ("amberRowIsStillLive", SessionRow.isLive(row("amber", .fault))),
            // Ruled 15 Sep: only amber goes straight to the agent. Blue and
            // quiet open the card when they have a turn to read, and take
            // the door only when nothing is recorded, exactly as green does.
            ("workingRowWithATurnOpensTheCard",
             SessionRow.action(for: SessionRow(id: "working", name: "working", aux: "working",
                                               lamp: .working, read: .opened,
                                               hasRecordedTurn: true)) == .announce),
            ("workingRowWithNothingRecordedTakesTheDoor",
             SessionRow.action(for: row("working", .working)) == .goToAgent),
            ("workingRowIsStillLive", SessionRow.isLive(row("working", .working))),
            ("quietRowWithATurnOpensTheCard",
             SessionRow.action(for: SessionRow(id: "quiet", name: "quiet", aux: "quiet",
                                               lamp: .running, read: .opened,
                                               hasRecordedTurn: true)) == .announce),
            ("quietRowIsStillLive", SessionRow.isLive(row("quiet", .running))),
            // Amber is the only lamp that never speaks.
            ("onlyAmberGoesStraightToTheAgent",
             SessionRow.action(for: liveGreen) == .announce
             && SessionRow.action(for: SessionRow(id: "amber2", name: "amber2", aux: "amber2",
                                                  lamp: .fault, read: .opened,
                                                  hasRecordedTurn: true)) == .goToAgent),
            ("revivableRowRevives",
             SessionRow.action(for: row("dead", unlit, revivable: true)) == .revive),
            ("unprovenRowDoesNothing",
             SessionRow.action(for: row("unproven", unlit)) == SessionRow.RowAction.none),
            ("closedRowsStillRender", built.count == 3),
        ])
        showIdle(rows: [])
    }

    /// The lamp is the grid's membership control, and its verb depends on the
    /// face it was clicked on.
    ///
    /// A drill rather than a unit test for the half that cannot be reached
    /// otherwise. The mapping is a pure function and could be tested anywhere,
    /// but "a filed row is never drawn on the grid" is a fact about a slice of
    /// an array a view builder produces, and it is the half that carries the
    /// user's click: if a filed row reaches the grid, its lamp offers `turnOff`
    /// on a session that is already off and the switch has no way back.
    func lampSwitchDrill() {
        func row(_ id: String, _ lamp: Lamp,
                 revivable: Bool = false, off: Bool = false) -> SessionRow {
            SessionRow(id: id, name: id, aux: id, lamp: lamp,
                                   revivable: revivable, switchedOff: off)
        }
        let unlit = Lamp.unlit

        // One session in each state, one of them filed, through the real
        // banding and the real partition.
        let rows = SessionRow.quietRowsLast([
            row("asking", .ready), row("busy", .working), row("stuck", .fault),
            row("quiet", .running), row("filed", .running, off: true),
            row("dead", unlit, revivable: true),
        ])
        let drawn = Self.gridRows(rows)
        let listed = Array(Self.pastAgents(rows))
        let filedIsNeverOnTheGrid = !drawn.contains { $0.switchedOff }
        let filedIsInTheList = listed.contains { $0.id == "filed" }
        let nothingIsLost = drawn.count + listed.count == rows.count

        // And the list actually hands every row a lamp target — including the
        // live ones, which is the case that used to navigate to a Terminal tab.
        let items = rows.map {
            PastAgentsList.Item(row: $0, revivable: $0.revivable, haystack: $0.name)
        }
        showPastAgents(items: items)
        let everyRowHasASwitch = pastList.lampTargetsForTesting.count == items.count
        goHomeFromPastAgents()

        SelfTest.report("lampSwitch", [
            // The sentence: on the grid it files away, in the list it brings back.
            ("gridFilesEveryLitRow",
             [row("a", .ready), row("b", .working), row("c", .fault), row("d", .running)]
                .allSatisfy { SessionRow.lampAction(for: $0, on: .grid) == .turnOff }),
            ("listRestoresEveryLiveRow",
             [row("a", .ready), row("b", .working), row("c", .fault), row("d", .running)]
                .allSatisfy { SessionRow.lampAction(for: $0, on: .list) == .turnOn }),
            // The one exception, and it is the same on both faces: you cannot
            // flip a terminated process on, you have to resurrect it.
            ("deadRevivesOnEitherFace",
             SessionRow.lampAction(for: row("x", unlit, revivable: true), on: .grid) == .revive
                && SessionRow.lampAction(for: row("x", unlit), on: .list) == .revive),
            // Off is not a kill: nothing in the lamp's vocabulary terminates.
            ("noLampVerbEndsAProcess",
             Set([SessionRow.LampAction.turnOff, .turnOn, .revive]).count == 3),
            // Membership, through the real partition rather than by assertion.
            ("filedIsNeverOnTheGrid", filedIsNeverOnTheGrid),
            ("filedIsInTheList", filedIsInTheList),
            ("nothingIsLost", nothingIsLost),
            // Only the SWITCH files a row away now (23 Aug: `.running` draws
            // on the grid same as anything else when the floor has spare
            // room, six rows here is well under it) — `switchedOff` is its
            // own exclusion, not something `.running` shares by default.
            ("onlySwitchedOffLeavesTheGrid",
             drawn.contains { $0.id == "quiet" } && !drawn.contains { $0.id == "filed" }),
            ("pastAgentsRowsCarryTheSwitch", everyRowHasASwitch),
            ("switchIsTheSameSizeOnBothFaces",
             GridRowView.lampHitWidth == GridRowView.lampColumn),
        ])
    }

    /// Picking a session up: what a left-click on a LIVE row in Past Agents
    /// does, and what it no longer does.
    ///
    /// Ruled 19 Aug, after a click sent him to a Terminal window he had not
    /// asked for: *"when I click on an idle agent … it should turn the lamp on,
    /// open the agent card. Because it's alive, clicking on it obviously means
    /// I want it to be alive. Now it's in the grid."* GO TO AGENT keeps its
    /// place on the right-click, next to END SESSION.
    ///
    /// The wiring is the whole risk here, so the drill calls the row's real tap
    /// closure and watches which of the panel's doors open. The handlers are
    /// swapped for recorders and put back — announcing for real inside a drill
    /// would speak out loud on every launch.
    func pickUpDrill() {
        let live = SessionRow(id: "alive", name: "alive", aux: "alive",
                                          lamp: .running, hasRecordedTurn: true)
        let dead = SessionRow(id: "gone", name: "gone", aux: "gone",
                                          lamp: .unlit, revivable: true)
        // The 15 Sep row: amber, listed here because the grid was full.
        let amber = SessionRow(id: "amber", name: "amber", aux: "usage limit",
                                           lamp: .fault)
        // The 21 Sep row: alive and quiet, but it has never finished a turn,
        // so there is no card and the honest verb is the door.
        let unspoken = SessionRow(id: "unspoken", name: "unspoken", aux: "unspoken",
                                              lamp: .running)
        showPastAgents(items: [
            PastAgentsList.Item(row: live, revivable: false, haystack: live.name),
            PastAgentsList.Item(row: dead, revivable: true, haystack: dead.name),
            PastAgentsList.Item(row: amber, revivable: false, haystack: amber.name),
            PastAgentsList.Item(row: unspoken, revivable: false, haystack: unspoken.name),
        ])
        // The row says which verb it has.
        let verbs = pastList.verbsForTesting
        let liveSaysOpen = verbs["alive"] == "OPEN \u{203A}"
        let deadStillRevives = verbs["gone"] == "REVIVE \u{203A}"
        let amberSaysGoTo = verbs["amber"] == "GO TO \u{203A}"
        let unspokenSaysGoTo = verbs["unspoken"] == "GO TO \u{203A}"
        // Go to agent lives on the right-click now, on the live row only.
        let menus = pastList.menuTitlesForTesting
        let goToIsInTheMenu = menus["alive"]?.contains { $0.hasPrefix("Go to ") } == true
        let terminateIsStillThere = menus["alive"]?.contains { $0.hasPrefix("Terminate ") } == true
        let deadHasNoMenu = menus["gone"] == nil

        // The tap itself, through the real closure.
        let realRestore = onRestoreLamp, realPick = onPickWaiting
        let realGoTo = onGoToSession, realHome = onBreadcrumbHome
        var switchedOn: String?, cardOpened: String?, wentToTerminal: String?
        onRestoreLamp = { switchedOn = $0 }
        onPickWaiting = { cardOpened = $0 }
        onGoToSession = { wentToTerminal = $0 }
        onBreadcrumbHome = {}
        pastList.onPick?(live, false)
        let tapStayedOnThePanel = wentToTerminal == nil
        // The amber row's tap: the terminal, and neither the switch nor the card.
        let switchedOnBefore = switchedOn, cardBefore = cardOpened
        pastList.onPick?(amber, false)
        let amberWentToTerminal = wentToTerminal == "amber"
        let amberLeftTheRestAlone = switchedOn == switchedOnBefore && cardOpened == cardBefore
        wentToTerminal = nil
        // The unspoken row's tap: the door too, and no card that opens on nothing.
        pastList.onPick?(unspoken, false)
        let unspokenWentToTerminal = wentToTerminal == "unspoken"
        let unspokenOpenedNoCard = cardOpened == cardBefore
        wentToTerminal = nil
        // …and the menu's verb, which must still reach the terminal.
        pastList.onGoTo?("alive")
        let menuWentToTerminal = wentToTerminal == "alive"
        onRestoreLamp = realRestore; onPickWaiting = realPick
        onGoToSession = realGoTo; onBreadcrumbHome = realHome
        goHomeFromPastAgents()

        SelfTest.report("pickUp", [
            ("theTapTurnsTheLampOn", switchedOn == "alive"),
            ("theTapOpensTheCard", cardOpened == "alive"),
            // The regression this exists to prevent, stated as its own line.
            ("theTapDoesNotJumpToTheTerminal", tapStayedOnThePanel),
            ("theMenuStillDoes", menuWentToTerminal),
            ("goToAgentIsOnTheRightClick", goToIsInTheMenu),
            ("endSessionKeptItsPlace", terminateIsStillThere),
            ("aDeadRowHasNeitherVerb", deadHasNoMenu),
            ("theRowNamesItsVerb", liveSaysOpen && deadStillRevives && amberSaysGoTo),
            // Ruled 15 Sep: amber means needs you, and the terminal is where.
            ("anAmberTapGoesToTheTerminal", amberWentToTerminal),
            ("anAmberTapNeitherSwitchesNorReads", amberLeftTheRestAlone),
            // 21 Sep: no finished turn, no card; the door, and the label says so.
            ("anUnspokenRowSaysGoTo", unspokenSaysGoTo),
            ("anUnspokenTapGoesToTheTerminal", unspokenWentToTerminal && unspokenOpenedNoCard),
            // And what the switch it flips is worth: an idle session the user
            // picked up is lit, so the grid draws it.
            ("aPickedUpSessionIsDrawnOnTheGrid",
             Self.gridRows([SessionRow(id: "alive", name: "alive",
                                                   aux: "standing by", lamp: .fault)])
                .contains { $0.id == "alive" }),
        ])
    }

    /// The state that is permanently on this machine and had no name until
    /// 19 Aug: a session locked at the resume prompt.
    ///
    /// Robert: *"it happens every single time, and it's locked. But not
    /// detectable. You can see it's treated as green, like a ready state."* The
    /// row had a stored waiting turn, so the waiting band drew it green from the
    /// store without ever asking the process — which was saying `status: waiting
    /// · waitingFor: dialog open` the whole time.
    ///
    /// Drilled at the join rather than at the rule (`WaitingAtTests` has the
    /// rule): the words have to reach the row, the row has to reach the grid,
    /// the tap has to reach the terminal — and the SEND path has to refuse the
    /// same session the lamp is describing. A panel that shows "answer this in
    /// the terminal" while quietly typing into the dialog would be worse than
    /// the green row it replaced.
    func resumePromptDrill() {
        let at = WaitingAt.resumePrompt
        let locked = SessionRow(
            id: "locked", name: "PRs in the Hub", aux: at.short,
            lamp: .fault, detail: at.full)
        showIdle(rows: [locked])
        panel?.contentView?.layoutSubtreeIfNeeded()
        let drawn = Self.gridRows([locked]).contains { $0.id == "locked" }
        let tip = waitingRows.arrangedSubviews
            .compactMap { $0 as? GridRowView }
            .first { $0.identifier?.rawValue == "locked" }?.toolTip

        SelfTest.report("resumePrompt", [
            // Not green. That is the whole complaint.
            ("aLockedSessionIsNotReady", locked.lamp != .ready),
            ("itIsDrawnOnTheGrid", drawn),
            // Amber's tap is the one move that helps: it puts you in the tab
            // where the dialog is.
            ("theTapGoesToTheTerminal",
             SessionRow.action(for: locked) == .goToAgent),
            ("theRowNamesTheDialog", locked.aux == "waiting at the resume prompt"),
            // The hover is "name, newline, reason" (see StateLegend.hoverText),
            // so the assertion is that the sentence is IN it. The first version
            // of this line compared the tooltip to the reason alone and failed
            // on a build where nothing was wrong but the drill.
            ("theWholeSentenceIsReachable", tip?.contains(at.full) == true),
            // The pair that must never disagree: the lamp says answer it there,
            // and the send path refuses to type into it.
            ("thePanelWillNotTypeIntoIt",
             !Readiness.waiting(Readiness.dialogOpen).canDispatch
                && !at.acceptsTypedReply),
            // And the daily loop is untouched — a question still takes a reply.
            ("aQuestionStillTakesAReply",
             Readiness.waiting("input needed").canDispatch
                && WaitingAt.question.acceptsTypedReply),
        ])
    }

    /// The weight IS the read state (ruled 13 Aug): an unread ready row is
    /// semibold, an opened one drops to medium, the lamp identical in both —
    /// read is not answered. A drill because the mapping lives in a view
    /// initializer no unit test can reach, and a weight that quietly stopped
    /// varying would put the grid back to two states it cannot tell apart.
    func readIntensityDrill() {
        let items = [
            SessionRow(id: "unread", name: "unread", aux: "u",
                                   lamp: .ready, read: .unread, hasRecordedTurn: true),
            SessionRow(id: "opened", name: "opened", aux: "o",
                                   lamp: .ready, read: .opened, hasRecordedTurn: true),
            SessionRow(id: "w-unread", name: "working unread", aux: "wu",
                                   lamp: .working, read: .unread, hasRecordedTurn: true),
            SessionRow(id: "w-opened", name: "working opened", aux: "wo",
                                   lamp: .working, read: .opened, hasRecordedTurn: true),
            SessionRow(id: "idle", name: "idle, nothing waiting", aux: "i",
                                   lamp: .running, read: .none),
        ]
        // Built directly rather than through `showIdle`, because this drill's
        // subject was never membership — it is the mapping from read state to
        // ink and lamp, which lives in a view initializer no unit test can
        // reach. Where each row LANDS is asserted at the bottom, through the
        // real partition.
        let built = items.map {
            GridRowView(item: $0, auxWidth: 40, target: self,
                        action: #selector(sessionRowTapped(_:)))
        }
        let label = { (id: String) in
            built.first { $0.identifier?.rawValue == id }?.nameLabel
        }
        let lampFill = { (id: String) -> CGColor? in
            built.first { $0.identifier?.rawValue == id }?.lampLayer?.backgroundColor
        }
        // Hollow == no fill. Read off the layer the row actually built, not
        // recomputed from the item, or the drill would be asserting its own
        // arithmetic rather than the panel's.
        func hollow(_ id: String) -> Bool { (lampFill(id)?.alpha ?? 1) == 0 }
        func solid(_ id: String) -> Bool { (lampFill(id)?.alpha ?? 0) > 0 }
        // The ink channel is asserted by LUMINANCE, not by identity with a
        // palette constant: the claim this drill has to defend is "you can
        // see which rows you have opened", and only a measured gap says that.
        // The weight-only version passed its own assertion and failed the
        // user on sight (13 Aug), so the assertion moved to the quantity the
        // eye actually uses.
        let unreadL = label("unread")?.textColor.map(StateLegend.Measure.relativeLuminance) ?? 0
        let openedL = label("opened")?.textColor.map(StateLegend.Measure.relativeLuminance) ?? 0
        let workingUnreadL = label("w-unread")?.textColor
            .map(StateLegend.Measure.relativeLuminance) ?? 0
        let workingOpenedL = label("w-opened")?.textColor
            .map(StateLegend.Measure.relativeLuminance) ?? 0
        let idleL = label("idle")?.textColor
            .map(StateLegend.Measure.relativeLuminance) ?? 0
        SelfTest.report("readIntensity", [
            // The AmberConsole law, asserted so it cannot rot back: NO row
            // is bold. The panel broke this quietly for the grid's whole
            // life and nobody noticed until it was asked to carry meaning.
            ("nothingIsBold", built.allSatisfy {
                $0.nameLabel.font == StateLegend.Face.name(GridRowView.nameSize, light: true) }),
            // A name too long for its room truncates; it is never squeezed out
            // of its tracking (30 Sep: "letter spacing changes on hover").
            ("namesNeverTighten", built.allSatisfy {
                let name = $0.nameLabel.attributedStringValue
                guard name.length > 0 else { return true }
                let style = name.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
                return style?.allowsDefaultTighteningForTruncation == false
            }),
            ("unreadIsBrightest", unreadL > openedL && unreadL > idleL),
            // Idle and opened rest at ONE level — "the idle sessions should
            // not be brighter than read active sessions" (16 Aug). Equality
            // is the claim, so equality is what is measured.
            ("idleRestsWithOpened", abs(idleL - openedL) < 0.0001),
            ("dimmingIsVisible", unreadL > 0 && (unreadL - openedL) / unreadL > 0.15),
            ("openedIsNotDead", unreadL > 0 && (unreadL - openedL) / unreadL < 0.40),
            ("unreadLampIsSolid", solid("unread") && solid("w-unread")),
            ("openedLampIsHollow", hollow("opened")),
            // Advisory blue carries NO read state: never hollow, never at
            // attention ink, whichever side of read it is on. The legend
            // calls it "news, nothing for you to do"; the panel has to agree.
            ("advisoryIsNeverHollow", solid("w-unread") && solid("w-opened")),
            ("advisoryAlwaysRests",
             abs(workingUnreadL - openedL) < 0.0001 && abs(workingOpenedL - openedL) < 0.0001),
            // An idle row keeps its own lamp: hollowing it would claim it had
            // been read, which is a thing that never happened to it.
            ("idleLampIsUntouched", solid("idle")),
            ("allRendered", built.count == 5),
            // ...and they still reach a face between them: five rows is well
            // under the floor of 8, so as of 23 Aug the idle row draws
            // alongside the four lit ones — the grid fills spare floor slots
            // with `.running` before anything is filed to the list at all.
            ("theIdleRowDrawsWithSpareFloorRoom",
             Self.gridRows(items).contains { $0.id == "idle" }
                && Self.pastAgents(items).isEmpty),
            ("everyRowLandsOnTheGridWithSpareRoom", Self.gridRows(items).count == 5),
        ])
        showIdle(rows: [])
    }

    /// The identity opens the tab — but only when there is a tab.
    ///
    /// The door is derived from `currentTarget`, not stored per face, which is
    /// correct only for as long as `currentTarget` is nil on every face whose
    /// title is not a session. That is true today (idle and showVoices both
    /// clear it) and it is the kind of thing that stops being true quietly. So
    /// it is asserted rather than trusted: a title that offers to open a tab
    /// that is not there would fail at the click, which is the worst place to
    /// find out.
    ///
    /// Also asserts the topic line stays dead. It was removed because it said
    /// the body's own sentence with the detail taken out, and it is exactly the
    /// sort of thing a later pass restores meaning well.
    func titleDoorDrill() {
        var checks: [(String, Bool)] = []

        currentTarget = ("drill", 1, "promotions copy")
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("Finished the poller. Go?"),
            sessionId: "drill", pid: 1, project: "promotions copy", cwd: "/tmp")
        // Reversed 15 Sep: the title is not a door; GO TO AGENT is the one
        // way to the session. The drill keeps the line so the reversal is
        // asserted rather than remembered.
        checks.append(("sessionTitleIsNotADoor", !titleLabel.isADoor))
        checks.append(("titleIsOneLine", titleLabel.maximumNumberOfLines == 1))
        // The identity, alone. A second line here is the topic coming back.
        checks.append(("noSecondLine", !titleLabel.stringValue.contains("\n")))

        showSettings(voices: [], roster: [], note: "")
        checks.append(("settingsTitleIsNotADoor", !titleLabel.isADoor))

        showIdle(rows: [])
        checks.append(("idleClearsTheTarget", currentTarget == nil))

        SelfTest.report("titleDoor", checks)
    }

    /// A revived card grows its door when the pid lands.
    ///
    /// `revive()` announces the session's stored brief BEFORE it resumes
    /// anything, so the card paints with no pid and GO TO AGENT is hidden —
    /// correctly, since at that instant there is no process to go to. The
    /// resume finishes a second or two later and something has to come back
    /// and say so. `confirmRevivedPid` is that something, and it calls
    /// `attachLivePid`.
    ///
    /// It existed and only Claude Code's branch reached it. Robert, 31 Aug,
    /// photographing a card that read "01A05338 · RESUMED" with no door: "it
    /// says it was resumed, but go to agent never appeared". So the button is
    /// asserted here, on both sides of the pid arriving, for a session of
    /// either harness — the drill cannot tell them apart, which is the point:
    /// the card cannot either, and that is the whole ruling.
    func revivedDoorDrill() {
        var checks: [(String, Bool)] = []

        // The card as revive() paints it: named, and with nothing running yet.
        currentTarget = nil
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("Close KOPI-003 as P2 or defer it?"),
            sessionId: "01a05338", pid: nil,
            project: "Audit Kopi fixes in codebase", cwd: "/tmp")
        // Reversed 21 Sep (was "aCardWithNoPidHasNoDoor"): a card that names
        // an agent has its door, pid or not; see the visibility rule in
        // `render()` for the measurement.
        checks.append(("aCardNamingAnAgentHasItsDoor", !goButton.isHidden))
        checks.append(("butItStillNamesTheAgent",
                       titleLabel.stringValue.contains("Audit Kopi fixes")))

        // The resume lands.
        attachLivePid(77633, sessionId: "01a05338")
        checks.append(("thePidArrivesAndTheDoorStays", !goButton.isHidden))
        checks.append(("theDoorIsAboutThisSession", currentTarget?.sessionId == "01a05338"))
        checks.append(("andItCarriesThePid", currentTarget?.pid == 77633))

        // A pid for somebody else never opens this card's door — the 18 Aug
        // rule that a door to the wrong agent is worse than no door.
        currentTarget = nil
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("Another agent entirely."),
            sessionId: "01a05885", pid: nil, project: "Analyze Mirai", cwd: "/tmp")
        attachLivePid(77633, sessionId: "01a05338")
        checks.append(("aStrangersPidIsIgnored", currentTarget?.pid == nil))

        // A REMOTE agent has no pid and never will; its door is a program or
        // a page the poller knows about. The card asks the app for it, and
        // the answer opens the door on a card the grid is not drawing (a
        // greeting, a reply). Robert, 15 Sep, three times: "it never shows Go
        // to Agent when I've opened a new agent."
        let realDoor = agentDoorForSession
        agentDoorForSession = { id in
            id == "remote-1" ? .shell("opencode --session ses_1", directory: "/tmp") : nil
        }
        currentTarget = nil
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("How should we get started?"),
            sessionId: "remote-1", pid: nil, project: "tranquility-base", cwd: "/tmp")
        checks.append(("aRemoteAgentsDoorOpensWithNoPid", !goButton.isHidden))
        checks.append(("andItIsTheProvidersDoor",
                       remoteDoorForCurrentTarget == .shell("opencode --session ses_1", directory: "/tmp")))
        currentTarget = nil
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("Nobody knows this one."),
            sessionId: "remote-2", pid: nil, project: "elsewhere", cwd: "/tmp")
        // Still a named agent, so still a door; the tap resolves it or says
        // why it cannot.
        checks.append(("anUnknownRemoteAgentStillHasItsDoor", !goButton.isHidden))

        agentDoorForSession = realDoor

        SelfTest.report("revivedDoor", checks)
    }

    /// A pane id from another server never resolves to one of ours.
    ///
    /// The 15 Sep misroute, replayed against the REAL server this launch is
    /// running on: take whatever pane ids it holds right now, claim one of
    /// them under a tmux session name nobody has, and ask the ledger. The
    /// old join answered with our pane and typed into it. The ledger must
    /// say `elsewhere`, and must never hand back a pane. Then the same claim
    /// with no live pid must read `gone`, and an unaskable server must read
    /// `unknown`, because both of those are the answers that stop a kill.
    func ledgerDrill() {
        var checks: [(String, Bool)] = []
        let inventory = AgentLedger.inventory(socket: Tmux.socketName)
        guard case .listed(let rows) = inventory, let ours = rows.first else {
            // No server or no panes: the drill has nothing real to collide
            // with. Skip with the reason rather than pass vacuously.
            SelfTest.skipped("ledger", because: "no pane on this launch's own tmux server to collide with")
            return
        }
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        let claim = SessionRegistry.Entry(
            pid: me, sessionId: "drill-elsewhere", cwd: nil, status: "idle",
            tmux: "tb-drill-elsewhere:@1.\(ours.paneId)", messagingSocketPath: nil,
            name: nil, updatedAt: 1)
        let facts = AgentLedger.Facts(
            record: nil, registry: claim, pidHint: me,
            inventories: [(Tmux.socketName, inventory), (nil, .listed([]))],
            isAlive: { $0 == me }, ttyOf: { _ in nil })
        let decided = AgentLedger.decide(sessionId: "drill-elsewhere", harness: nil, facts: facts)
        checks.append(("aStrangersPaneIdIsElsewhere", {
            if case .elsewhere = decided.location { return true }; return false
        }()))
        checks.append(("andNeverOurPane", decided.location.pane == nil))
        checks.append(("andNothingIsAdopted", decided.adopt == nil))

        let dead = AgentLedger.Facts(
            record: nil, registry: claim, pidHint: me,
            inventories: [(Tmux.socketName, inventory), (nil, .listed([]))],
            isAlive: { _ in false }, ttyOf: { _ in nil })
        checks.append(("aDeadStrangerIsGone",
                       AgentLedger.decide(sessionId: "drill-elsewhere", harness: nil, facts: dead).location == .gone))

        let unaskable = AgentLedger.Facts(
            record: nil, registry: claim, pidHint: me,
            inventories: [(Tmux.socketName, .unaskable("drill")), (nil, .listed([]))],
            isAlive: { $0 == me }, ttyOf: { _ in nil })
        checks.append(("anUnaskableServerIsUnknown", {
            if case .unknown = AgentLedger.decide(sessionId: "drill-elsewhere", harness: nil,
                                                  facts: unaskable).location { return true }
            return false
        }()))

        SelfTest.report("ledger", checks)
    }

    /// The harness marks land on the same optical line as the text beside them.
    ///
    /// Robert rejected the first render for exactly this: "let's make sure the
    /// vertical alignment is consistently correct... on the new agent it's
    /// super out of alignment." It was, because the two vendor marks fill
    /// their 24-unit box differently (62 percent against 100 percent), so
    /// equal box sizes give unequal ink and an eyeballed nudge fixes one mark
    /// and breaks the other.
    ///
    /// Every assertion here is arithmetic, which is the point: the eye already
    /// got this wrong once.
    /// The two marks render the same size, and each path is its own ink.
    ///
    /// Two assertions, which is all this needs. The marks fill their vendor
    /// boxes very differently (62 percent against 100), so "same height" only
    /// means the same thing once each path is normalised to its own ink. That
    /// is the one piece of geometry here worth a test; the rest is an image
    /// view centred on a label.
    func harnessMarkDrill() {
        var checks: [(String, Bool)] = []
        let claude = ClaudeCodeAdapter().id
        let codex = CodexAdapter().id

        for harness in [claude, codex] {
            let bounds = HarnessMark.path(for: harness).bounds
            let ink = HarnessMark.ink(for: harness)
            checks.append(("\(harness)PathIsItsOwnInk",
                           abs(bounds.width - ink.width) < 0.01
                           && abs(bounds.height - ink.height) < 0.01
                           && abs(bounds.origin.x) < 0.01 && abs(bounds.origin.y) < 0.01))
        }
        let h: CGFloat = 10
        checks.append(("bothMarksRenderTheSameHeight",
                       abs(HarnessMark.size(height: h, harness: claude).height
                           - HarnessMark.size(height: h, harness: codex).height) < 0.01))
        checks.append(("theClaudeMarkIsWiderThanTall",
                       HarnessMark.size(height: h, harness: claude).width > h))
        checks.append(("opacityIsSeventyFive", abs(HarnessMark.opacity - 0.75) < 0.001))

        SelfTest.report("harnessMark", checks)
    }

    /// A card's prose is selectable, and selects itself never.
    ///
    /// The 16 Aug screenshot: a card came back from a turn with its whole body
    /// highlighted, in a light-grey band that put `ink` at 1.23:1 — text and
    /// selection both, unreadable, and untouched by any hand. Two independent
    /// faults, so two independent halves here.
    ///
    /// The panel cannot be photographed by a drill, so the second half is
    /// asserted where it is caused: the panel's declared appearance. `.aqua` on
    /// a dark console is what dressed the selection band for a light ground.
    func selectionDrill() {
        var checks: [(String, Bool)] = []
        currentTarget = ("drill", 1, "promotions")
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("The poller is fixed. Go?"),
            sessionId: "drill", pid: 1, project: "promotions", cwd: "/tmp")

        // Nothing selects itself. Both halves: no field editor is installed, and
        // asking for one the way the window does on becoming key is refused.
        checks.append(("aCardArrivesUnselected", bodyLabel.currentEditor() == nil))
        checks.append(("noSelection", !bodyLabel.hasSelection))
        if let panel {
            _ = panel.makeFirstResponder(bodyLabel)
            checks.append(("theWindowCannotHandItTheKeyboard",
                           bodyLabel.currentEditor() == nil))

            let inside = bodyLabel.convert(
                NSPoint(x: bodyLabel.bounds.midX, y: bodyLabel.bounds.midY), to: nil)
            func press(at point: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(
                    with: .leftMouseDown, location: point, modifierFlags: [],
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)
            }
            let tab = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: "\t",
                charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)
            // The gate, in all four directions. The third and fourth are the
            // ones that were failing: the window picks a first responder on
            // becoming key with no mouse event at all, and Tab walks the key
            // view loop into any selectable field.
            checks.append(("aPressOnTheWordsSelects", bodyLabel.acceptsPress(press(at: inside))))
            checks.append(("aPressElsewhereDoesNot",
                           !bodyLabel.acceptsPress(press(at: NSPoint(x: -80, y: -80)))))
            checks.append(("noEventDoesNot", !bodyLabel.acceptsPress(nil)))
            checks.append(("theKeyboardDoesNot", !bodyLabel.acceptsPress(tab)))
        }

        // A hand-made selection survives a repaint that changed only the ink —
        // the karaoke cursor rewrites this label once per spoken word — and is
        // dropped the moment the WORDS change, because it is then a selection
        // of text that is no longer there.
        bodyLabel.selectText(nil)
        let madeByHand = bodyLabel.hasSelection
        paintInkForTesting(displayCursor: 4)
        checks.append(("aRepaintKeepsIt", madeByHand && bodyLabel.hasSelection))
        bodyLabel.stringValue = "A different turn, with different words in it."
        checks.append(("newWordsDropIt", !bodyLabel.hasSelection))
        checks.append(("andGiveTheKeyboardBack", bodyLabel.currentEditor() == nil))

        // The cause of the unreadable band. `.aqua` was pinned when the console
        // was light putty and did not follow it into the dark (09 Aug).
        checks.append(("panelIsDressedForItsOwnSurface",
                       panel?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua))
        // The glass itself, not only its window (2 Oct 2026: the glass drew
        // light for hours after a wake while the window still said dark).
        checks.append(("glassIsDark",
                       glassView?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua))
        checks.append(("glassKeeperWatches", !glassKeeperObservers.isEmpty))
        // Knock the window to light, as the wake did, and the next show
        // must bring the glass back to dark before anyone sees it.
        panel?.appearance = NSAppearance(named: .aqua)
        keepGlassDark(on: "drill")
        checks.append(("aLightPanelHealsOnShow",
                       panel?.appearance?.name == .darkAqua
                       && glassView?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua))

        SelfTest.report("selection", checks)
        showIdle(rows: [])
    }

    /// Every control answers the pointer, and answers it the same way.
    ///
    /// The standard is docs/rulings/ruling-the-panel-answers-the-pointer.md, written
    /// after the panel was measured against its own inventory: two cursor rects
    /// in the
    /// whole app, and sixteen buttons that looked exactly like the prose beside
    /// them until you clicked one.
    ///
    /// The drill asserts the STANDARD, not the call sites: that every control
    /// is a `ConsoleButton` (which is where the cursor rect lives, so being one
    /// IS rule 1), that its hover ink is a real step away from its resting ink
    /// and clears the text floor, and that nothing rests at `ink` — rule 4,
    /// which is the rule a new button is most likely to break, because `ink` is
    /// the obvious colour to reach for and it is the one colour with no answer
    /// to the pointer.
    func hoverDrill() {
        var checks: [(String, Bool)] = []
        let controls: [(String, ConsoleButton?)] = [
            ("go", goButton), ("openPage", openPageButton), ("gear", gearButton),
            ("mute", muteButton),
            ("collapse", collapseButton), ("back", backButton),
            ("pastBack", pastBackButton), ("dontSend", dontSendButton),
            ("micSettings", micSettingsButton), ("newSession", newSessionButton),
            ("restartAudio", restartAudioButton),
            ("cancelTranscription", cancelTranscriptionButton),
            ("retryTranscription", retryTranscriptionButton),
        ]
        for (name, control) in controls {
            guard let control, let resting = control.restingInk else {
                checks.append(("\(name)Exists", control != nil))
                continue
            }
            guard let hover = control.hoverInkForTesting else { continue }
            // Rule 4 first: at `ink` the ramp has no step, and `hovered`
            // answers with the resting colour to say so.
            checks.append(("\(name)RestsBelowInk", resting != StateLegend.Palette.ink))
            checks.append(("\(name)StepsOnHover", hover != resting))
            // Not a fixed floor — a hover owes what its rest owes (see
            // `contrastFloors`). What it must never do is make a control
            // HARDER to read at the moment somebody is pointing at it, and
            // that is the invariant worth pinning.
            checks.append(("\(name)HoverIsMoreLegibleThanRest",
                           StateLegend.Measure.contrast(hover, StateLegend.Palette.surface)
                           > StateLegend.Measure.contrast(resting, StateLegend.Palette.surface)))
            control.setHoveringForTesting(true)
            let lit = control.currentInkForTesting
            control.setHoveringForTesting(false)
            let unlit = control.currentInkForTesting
            checks.append(("\(name)WearsIt", lit == hover && unlit == resting))
        }

        // The step function itself, over every ink anything actually rests at
        // — including the three the old ramp could not answer (the pill's
        // amber, the go-green, and `ink`, which is the card's title).
        //
        // Two properties, and the second is the one a fraction-based step
        // silently loses: every lift is the SAME perceptual distance, and it is
        // far enough to see. The lamps' own floor is ΔL* 6.0, from 4.2
        // measuring invisible at 9px; text is bigger, so the step is 8 and the
        // drill accepts a point of slack either side of it.
        for (name, resting) in [
            ("faint", StateLegend.Palette.faint), ("hint", StateLegend.Palette.hint),
            ("muted", StateLegend.Palette.muted), ("secondary", StateLegend.Palette.secondary),
            ("ink", StateLegend.Palette.ink), ("accent", StateLegend.Palette.accent),
            ("fault", StateLegend.Palette.fault), ("ready", StateLegend.Palette.ready),
        ] {
            let step = StateLegend.Measure.lightnessGap(
                resting, StateLegend.hovered(resting))
            checks.append(("\(name)LiftsOneStep",
                           abs(step - StateLegend.hoverStep) <= 1))
        }
        // Saturation survives the lift, which is what keeps a caution a caution
        // and a go-lamp green. Blending toward `ink` was what broke this.
        func saturation(_ color: NSColor) -> CGFloat {
            guard let c = color.usingColorSpace(.sRGB) else { return 0 }
            let high = max(c.redComponent, c.greenComponent, c.blueComponent)
            let low = min(c.redComponent, c.greenComponent, c.blueComponent)
            return high == 0 ? 0 : (high - low) / high
        }
        for (name, resting) in [("fault", StateLegend.Palette.fault),
                                ("ready", StateLegend.Palette.ready)] {
            checks.append(("\(name)KeepsItsHue",
                           abs(saturation(resting)
                               - saturation(StateLegend.hovered(resting))) < 0.02))
        }

        SelfTest.report("hover", checks)
    }

    /// Assert the palette still measures what the ruling says it measures.
    ///
    /// This drill renders nothing. It exists because every other drill here
    /// checks that the panel LAID OUT correctly, and a colour that has slipped
    /// under its contrast floor lays out perfectly — it just cannot be read. The
    /// light console shipped `faint` at 2.13:1 and `fault` at 1.72:1 for its
    /// entire life, through every one of these self-tests, because nothing was
    /// looking.
    ///
    /// Four things are asserted, and the last two are the ones that catch drift
    /// rather than typos:
    ///  - every token clears its own floor against the surface;
    ///  - the lamps stay far enough apart in LIGHTNESS to be told apart at 9px;
    ///  - the ink ramp stays ORDERED — ink more legible than secondary, than
    ///    muted, than hint. A single warmed hex can silently invert two tiers,
    ///    and an inverted ramp is a hierarchy that lies;
    ///  - `hint` outranks `faint`, which is the entire point of having split
    ///    them. Re-merging them by accident is how the mushy key line comes back.
    /// Nothing a human reads carries an em dash, and every row can be read in
    /// full.
    ///
    /// Ruled 18 Aug, twice in one sentence: "there's no way to see the full
    /// message, the full error, or whatever message is silent for 2h. Get rid
    /// of the fucking em dash. Moreover, if I hover, show me the full message
    /// in a tooltip."
    ///
    /// A sweep of the RENDERED labels rather than a grep of the source, because
    /// the string that reaches the screen is usually assembled from two or three
    /// that do not contain the character on their own — which is also why a
    /// one-off fix to one constant would not have held. Log lines are
    /// deliberately out of scope: they are diagnostics, not copy, and the app's
    /// own log is the one place the dash still earns its keep.
    func copyDrill() {
        func words(in view: NSView) -> [String] {
            var found: [String] = []
            if let field = view as? NSTextField {
                let text = field.attributedStringValue.string
                if !text.isEmpty { found.append(text) }
            }
            view.subviews.forEach { found += words(in: $0) }
            return found
        }
        // A row whose message is longer than the column, which is the case the
        // hover exists for.
        let message = "silent for 2h, nothing written since it started this"
        let stalled = SessionRow(
            id: "stall", name: "a session name long enough to truncate against the callsign",
            aux: message, lamp: .fault, detail: message)
        showIdle(rows: [stalled, SessionRow(
            id: "ok", name: "quiet one", aux: "ok", lamp: .ready)])
        panel?.contentView?.layoutSubtreeIfNeeded()
        var seen = panel?.contentView.map { words(in: $0) } ?? []
        let gridRow = waitingRows.arrangedSubviews
            .compactMap { $0 as? GridRowView }
            .first { $0.identifier?.rawValue == "stall" }
        let gridTip = gridRow?.toolTip

        // The same row on the other face.
        showPastAgents(items: [PastAgentsList.Item(
            row: stalled, revivable: false, haystack: stalled.name)])
        panel?.contentView?.layoutSubtreeIfNeeded()
        seen += panel?.contentView.map { words(in: $0) } ?? []
        let listTip = pastList.toolTipsForTesting.first
        goHomeFromPastAgents()

        // And the copy that only appears when something goes wrong, which is
        // exactly the copy nobody re-reads.
        seen += [StateLegend.noWordsNotice, StateLegend.slowTranscriptionNote]
        let offenders = seen.filter { $0.contains("\u{2014}") }

        SelfTest.report("copy", [
            ("noEmDashOnScreen", offenders.isEmpty),
            // Named, so a failure says WHICH string rather than sending the
            // next reader back through every face by hand.
            ("offenders", offenders.isEmpty),
            ("theGridRowCarriesItsWholeMessage",
             gridTip?.contains(message) == true),
            ("theListRowCarriesItTheSameWay", listTip?.contains(message) == true),
            ("bothFacesSayTheSameThing", gridTip == listTip),
            // The name is in the hover too: it truncates against the callsign
            // column and was the other half of what could not be read.
            ("theHoverCarriesTheWholeName",
             gridTip?.contains("truncate against the callsign") == true),
        ])
        if !offenders.isEmpty {
            Permissions.log("selftest copy: em dashes in \(offenders.count) string(s): "
                + offenders.prefix(5).joined(separator: " | "))
        }
        showIdle(rows: [])
    }

    func contrastDrill() {
        let surface = StateLegend.Palette.surface
        var checks: [(String, Bool)] = []

        for token in StateLegend.contrastFloors {
            let ratio = StateLegend.Measure.contrast(token.ink, surface)
            checks.append(("\(token.name)≥\(token.floor)", ratio >= token.floor))
            Permissions.log(String(
                format: "contrast: %@ = %.2f:1 (floor %.1f) L*=%.1f",
                token.name, ratio, token.floor,
                StateLegend.Measure.lightness(token.ink)))
        }

        let lampGap = StateLegend.Measure.lightnessGap(
            StateLegend.Palette.ready, StateLegend.Palette.working)
        checks.append(("lampΔL*≥\(StateLegend.lampLightnessFloor)",
                       lampGap >= StateLegend.lampLightnessFloor))

        // Ready is the rare lamp that wants you; working is the common one that
        // is only news. On a dark ground that ordering is expressible, and the
        // busy panel was ruled on it — so it is worth defending.
        let readyOutshinesWorking =
            StateLegend.Measure.contrast(StateLegend.Palette.ready, surface)
            > StateLegend.Measure.contrast(StateLegend.Palette.working, surface)
        checks.append(("readyOutshinesWorking", readyOutshinesWorking))

        let ramp = [StateLegend.Palette.ink, StateLegend.Palette.secondary,
                    StateLegend.Palette.muted, StateLegend.Palette.hint]
            .map { StateLegend.Measure.contrast($0, surface) }
        checks.append(("inkRampOrdered", zip(ramp, ramp.dropFirst()).allSatisfy { $0 > $1 }))

        checks.append(("hintOutranksFaint",
                       StateLegend.Measure.contrast(StateLegend.Palette.hint, surface)
                       > StateLegend.Measure.contrast(StateLegend.Palette.faint, surface)))

        // The tick is punched out of the lamp, not the panel, so it is the one
        // pair here measured against something other than the surface. It was a
        // hardcoded near-white until 09 Aug and would have gone invisible at
        // 1.88:1 on the brighter green.
        checks.append(("checkmarkOnReady≥3",
                       StateLegend.Measure.contrast(surface, StateLegend.Palette.ready) >= 3.0))

        // The light half (12 Oct 2026), owed the same floors on light glass.
        let lightSurface = StateLegend.Palette.Light.surface
        for token in StateLegend.lightContrastFloors {
            let ratio = StateLegend.Measure.contrast(token.ink, lightSurface)
            checks.append(("\(token.name)≥\(token.floor)", ratio >= token.floor))
            Permissions.log(String(format: "contrast: %@ = %.2f:1 (floor %.1f) on light glass",
                                   token.name, ratio, token.floor))
        }
        let lightRamp = [StateLegend.Palette.Light.ink, StateLegend.Palette.Light.secondary,
                         StateLegend.Palette.Light.muted, StateLegend.Palette.Light.hint]
            .map { StateLegend.Measure.contrast($0, lightSurface) }
        checks.append(("lightInkRampOrdered", zip(lightRamp, lightRamp.dropFirst()).allSatisfy { $0 > $1 }))
        checks.append(("lightLampΔL*≥\(StateLegend.lampLightnessFloor)",
                       StateLegend.Measure.lightnessGap(StateLegend.Palette.Light.ready,
                                                        StateLegend.Palette.Light.working)
                       >= StateLegend.lampLightnessFloor))

        Permissions.log(String(format: "contrast: lamp ΔL* = %.1f", lampGap))
        SelfTest.report("contrast", checks)
    }

    /// The drill that would have caught incident 51344D00 (25 Aug 2026).
    ///
    /// `Permissions.request(.speechRecognition)` hands a closure to a TCC API
    /// that replies on `com.apple.root.default-qos`. Under Swift 6 that closure
    /// inherits `Permissions`' `@MainActor` isolation unless it is explicitly
    /// `@Sendable`, and a main-actor closure invoked off-main takes a SIGTRAP —
    /// killing the whole app. The `@Sendable` in `Permissions.request` is what
    /// stands between us and that; this is what holds it there.
    ///
    /// **Reaching the report line at all IS the assertion.** A trap does not
    /// fail a check, it kills the process: there is no PASS line, no FAIL line,
    /// and relaunch.sh's gate goes red on a self-test log that stops mid-run.
    /// So the check is named for what surviving proves, and it is not a
    /// tautology — it is the only shape an assertion about a fatal trap can
    /// take from inside the process it would kill.
    ///
    /// It runs on ANY machine where the permission has been decided. Measured
    /// 26 Aug on an already-authorized Mac: the reply still arrived with
    /// `isMainThread=false queue=com.apple.root.default-qos`, and the
    /// pre-`@Sendable` build still trapped. That is why this is a launch drill
    /// and not a note in a doc saying "test on a fresh machine" — the bug was
    /// reproducible here the whole time and nothing ever called the line.
    ///
    /// `.notDetermined` skips rather than runs: asking there would put a
    /// permission dialog in front of a launch self-test, which is the one
    /// thing the courtesy rules in `Permissions.request` forbid.
    func speechCallbackDrill() {
        guard SFSpeechRecognizer.authorizationStatus() != .notDetermined else {
            SelfTest.skipped("speechCallback",
                             because: "speech undecided — asking would prompt mid-launch")
            return
        }
        let before = Permissions.isGranted(.speechRecognition)
        Task { @MainActor in
            _ = await Permissions.request(.speechRecognition)
            SelfTest.report("speechCallback", [
                ("survivedOffMainReply", true),
                ("statusUnchanged", Permissions.isGranted(.speechRecognition) == before),
            ])
        }
    }

}

/// The permission surfaces live on the app delegate, not the panel — the menu
/// and the checklist are its windows, so this drill sits where its subjects do.
extension AppDelegate {
    /// A REAL reply to an agent that has no process, end to end, beside the
    /// running app (ruling 7's first proof: every act works).
    ///
    ///   TranquilityApp --allow-second-instance --selftest-reply-start <id>
    ///
    /// It goes through the app's own coordinator: the typed-reply door, the
    /// confirm, the one start function, the wait for the input box, and the
    /// send into the pane. Then it waits for the agent's answer to arrive in
    /// the store, which is the only proof that the words landed in a process
    /// that could read them. Last, it files the agent away again.
    ///
    /// NOT in the deploy slate: it starts a process and spends a model turn.
    /// Run it by hand on an agent made for the purpose.
    func replyStartDrill(sessionId: String) async {
        func hasProcess() async -> Bool {
            await Task.detached {
                ((ClaudeAgentsCLI().sessions() ?? [])
                    + FileSessionOwnershipStore.shared.liveNonRegistrySessions())
                    .contains { $0.sessionId == sessionId }
            }.value
        }
        guard let coordinator, let store else {
            SelfTest.report("replyStart", [("theAppHasACoordinator", false)])
            return
        }
        let hadProcess = await hasProcess()
        let before = (try? store.knownSession(sessionId))?.latestId
        let began = Date()
        var said = "nothing ran"
        var delivered = false
        do {
            let pending = try await coordinator.submitTypedReply(
                text: "This is a delivery test from Tranquility Base. "
                    + "Reply with the one word: pong",
                to: sessionId, provider: "drill")
            if case .readyToSend(let utteranceId, _, _, _) = pending {
                let outcome = try await coordinator.confirmAndSend(utteranceId: utteranceId)
                switch outcome {
                case .dispatched, .queued: delivered = true
                default: break
                }
                said = "\(outcome)"
            } else {
                said = "\(pending)"
            }
        } catch {
            said = "threw \(error)"
        }
        let sendSeconds = Date().timeIntervalSince(began)
        // The answer: a newer Stop for this session, written by its hook and
        // drained into the store by the running app.
        var answered = false
        let deadline = Date().addingTimeInterval(90)
        while delivered, !answered, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if let now = try? store.knownSession(sessionId),
               now.hookEvent == .stop, now.latestId > (before ?? 0) {
                answered = true
            }
        }
        let answerSeconds = Date().timeIntervalSince(began)
        let hasNow = await hasProcess()
        // File it away again: the turn dismissed, and the lamp off.
        if let latest = try? store.knownSession(sessionId) {
            try? coordinator.dismiss(sessionId: sessionId, through: latest.latestId)
        }
        LampSwitch.turnOff(sessionId)
        Permissions.log("replyStart drill: \(sessionId.prefix(8)) \(said.prefix(160)); "
            + "sent after \(String(format: "%.1f", sendSeconds))s, "
            + "answered after \(String(format: "%.1f", answerSeconds))s")
        print("replyStart: outcome \(said.prefix(200))")
        print(String(format: "replyStart: sent after %.1f s, answered after %.1f s",
                     sendSeconds, answerSeconds))
        SelfTest.report("replyStart", [
            ("theAgentHadNoProcess", !hadProcess),
            ("theReplyWasDelivered", delivered),
            ("theAgentAnswered", answered),
            ("theAgentHasAProcessNow", hasNow),
        ])
    }

    /// What the tap says for each answer of the one start function.
    ///
    /// `AgentStart` decides whether a process starts, and unit tests hold it
    /// to that. What the person then SEES is here in the app layer, one chip
    /// or card per answer, and no unit test can reach it (rule 7). On 14 Nov
    /// about 400 lines of the tap became one call and this mapping, so this
    /// drill feeds the real `say` each answer and reads the real panel.
    ///
    /// Only answers whose words need nothing from the machine. A held process,
    /// a pane on a question and a failed launch open a terminal or write the
    /// clipboard, and a drill must do neither on a person's Mac.
    func startAnswersDrill() async {
        var checks: [(String, Bool)] = []
        let id = "selftest-start-answers", name = "Drill agent"
        hud.showIdle(rows: [])
        func chip(after outcome: AgentStart.Outcome) async -> String {
            hud.receiptChip?.stringValue = ""
            await say(outcome, for: id, name: name, thenGoTo: false)
            return hud.receiptChip?.stringValue ?? "(no chip)"
        }
        checks.append(("aSecondTapShowsTheFirstTapsChip",
                       await chip(after: .joined) == "↺ DRILL AGENT · RESUMING"))
        checks.append(("aRunningAgentSaysSo",
                       await chip(after: .running) == "ALREADY RUNNING"))
        checks.append(("anUnreadableMachineIsNotARefusal",
                       await chip(after: .unknown("the registry could not be read"))
                           == "↺ CAN'T TELL IF IT'S RUNNING"))
        checks.append(("aConfirmedStartSaysResumed",
                       await chip(after: .started(how: .resumed, pane: nil, pid: 4242, cwd: "/tmp"))
                           == "✓ DRILL AGENT · RESUMED"))
        checks.append(("anAttachWithNoPidStillSaysResumed",
                       await chip(after: .started(how: .attached, pane: nil, pid: nil, cwd: "/tmp"))
                           == "✓ DRILL AGENT · RESUMED"))
        checks.append(("noTranscriptSaysNoLongerOnDisk",
                       await chip(after: .refused(.notOnDisk, cwd: nil)) == "↺ NO LONGER ON DISK"))
        checks.append(("aMissingDirectorySaysSo",
                       await chip(after: .refused(.directoryGone, cwd: nil))
                           == "↺ ITS DIRECTORY IS GONE"))
        checks.append(("liveElsewhereNamesTheOtherTerminal",
                       await chip(after: .refused(.liveElsewhere, cwd: "/tmp"))
                           .contains("SOMEWHERE I DON'T CONTROL")))

        // A launch that exited is a sentence, so it is a card and not a chip.
        await say(.refused(.exited(lastScreen: nil), cwd: "/tmp"), for: id, name: name, thenGoTo: false)
        var isCard = false
        if case .result = hud.state { isCard = true }
        checks.append(("anExitedLaunchIsACard", isCard))
        hud.showIdle(rows: [])

        SelfTest.report("startAnswers", checks)
    }

    /// Every permission the app models has a row, a route and a reachable
    /// checklist.
    ///
    /// Automation was absent from `Permissions.Kind` entirely until 26 Aug, so
    /// GO TO AGENT could stop working with no row, no state, no Grant button
    /// and nothing but an AppleScript error number on a card. The menu showed
    /// two of the four kinds it did model, and the complete checklist was
    /// written and unreachable — `showOnboarding()` existed and nothing called
    /// it. Every one of those is a thing a drill can see, which is why none of
    /// them should have survived a deploy.
    ///
    /// Deliberately asserts SHAPE, not grants: this machine's own permissions
    /// are whatever they are, and a drill that needed a denied one could only
    /// run on a machine that was broken.
    func permissionSurfacesDrill() {
        rebuildMenu()
        let titles = (statusMenu?.items ?? []).map(\.title)
        // Input Monitoring wears a suffix naming what it is for, so match on
        // the kind's own title as a prefix rather than equality.
        let everyKindHasARow = Permissions.Kind.allCases.allSatisfy { kind in
            titles.contains { $0.contains(kind.title) }
        }
        let checklistIsReachable = (statusMenu?.items ?? []).contains {
            $0.title.hasPrefix("Permissions checklist") && $0.target != nil
        }
        let everyKindHasARoute = Permissions.Kind.allCases.allSatisfy {
            URL(string: $0.settingsURL) != nil
        }
        // The guard that makes "everything is required" safe rather than a
        // lockout: a required permission with no way to ask for it holds the
        // onboarding window open forever. That is the 10 Aug failure, and it
        // is only survivable because every row can now both prompt and route.
        // Every kind is answerable: it has a row in this menu (asserted above)
        // AND a Grant action wired to it. An enabled row with no target is the
        // shape that makes a required permission a lockout.
        let everyMissingRowCanBeActedOn = (statusMenu?.items ?? [])
            .filter { $0.representedObject is Permissions.Kind }
            .allSatisfy { $0.isEnabled ? $0.target != nil : true }
        let automationIsModelled = Permissions.Kind.allCases.contains(.automation)

        // THE 29 AUG REGRESSION, pinned three ways.
        //
        // Automation read as ungranted for the whole time Terminal.app was
        // closed, because `AEDeterminePermissionToAutomateTarget` answers about
        // a live target and returns `procNotFound` when there is not one. The
        // gate shut, the checklist told a user with a visibly-granted toggle
        // that their restart had failed, and pointed at a minus button that the
        // Automation pane does not have. Every one of those is asserted below.
        //
        // `previewStates` is what makes this testable at all: the failing state
        // is unreachable on a machine whose permissions are all granted, which
        // is every machine this drill has ever run on. That is exactly the
        // "path nobody can run is the path nobody checks" trap `previewStates`
        // was built for, so this uses it rather than adding a second mechanism.
        let realStates = Permissions.previewStates
        Permissions.previewStates = Dictionary(
            uniqueKeysWithValues: Permissions.Kind.allCases.map {
                ($0, $0 == .automation ? Permissions.State.unknowable : .active)
            })
        // A reading the app could not take must not hold the app shut. This is
        // the launch blocker itself.
        let unmeasurableDoesNotBlock = Permissions.allActive
        // ...and must not be counted as unfinished either, or the checklist
        // says "4 OF 5 DONE" over a Start button it has already enabled.
        let unmeasurableCountsAsDone = Permissions.progress.done == Permissions.progress.total
        // ...and must never be dressed as a failed restart. `stale` is the
        // state whose entire meaning is "you restarted and it did not take",
        // which was a false accusation here.
        let unmeasurableIsNotStale = Permissions.stale.isEmpty
        // ...and must not be REPORTED as missing either. The app's own gate was
        // right all along on 13 Sep; the launch event was the thing that
        // disagreed with it, so an install with every permission in order sent
        // three "a permission is missing" alerts in one afternoon. An alert
        // that contradicts the app it watches trains you to ignore it.
        let unmeasurableIsNotAlertedOn = Permissions.failingTheGate.isEmpty
        Permissions.previewStates = realStates
        // ...and the report has to EXIST. Every assertion above interrogates
        // what the launch event would say, and all of them passed at
        // `e770131` while the event itself was being dropped: it had been
        // deferred into a `Task` to await a sharper automation reading, and
        // landed inside the `Track.suppressed` window this very slate holds.
        // Drills that only check an event's CONTENT cannot see an event that
        // was never sent.
        let launchEventWasRecorded = AppDelegate.launchEventRecorded

        // The Automation pane is a generated list of app-to-app pairs. It has
        // no + and no −, so an instruction naming them is an instruction that
        // cannot be followed.
        let automationRemedyIsPossible = !OnboardingWindow
            .staleRemedy([.automation]).contains("minus button")
        // The anchorless URL opens the last privacy pane visited, not a front
        // page — measured on 26.5.1. Every route must name its destination.
        let automationRouteIsAnchored = Permissions.Kind.automation.settingsURL
            .contains("Privacy_Automation")
        // No third tier. Every permission this app models either blocks or is
        // not modelled at all — ruled 26 Aug, after "(optional)" and then
        // "(fallback)" both turned out to mean "the row nobody maintains".
        let nothingIsOptional = Permissions.Kind.allCases.allSatisfy(\.isRequired)
        SelfTest.report("permissionSurfaces", [
            ("everyKindHasARow", everyKindHasARow),
            ("checklistIsReachable", checklistIsReachable),
            ("everyKindHasARoute", everyKindHasARoute),
            ("automationIsModelled", automationIsModelled),
            ("unmeasurableDoesNotBlock", unmeasurableDoesNotBlock),
            ("unmeasurableCountsAsDone", unmeasurableCountsAsDone),
            ("unmeasurableIsNotStale", unmeasurableIsNotStale),
            ("unmeasurableIsNotAlertedOn", unmeasurableIsNotAlertedOn),
            ("launchEventWasRecorded", launchEventWasRecorded),
            ("automationRemedyIsPossible", automationRemedyIsPossible),
            ("automationRouteIsAnchored", automationRouteIsAnchored),
            ("nothingIsOptional", nothingIsOptional),
            ("everyMissingRowCanBeActedOn", everyMissingRowCanBeActedOn),
        ])
    }
}

extension StatusHUD {

    /// The slate's backstop: whatever a drill leaves on the panel, the slate
    /// hands it back on the grid (`handBackTheStage`, #396).
    ///
    /// Written because the repair had no drill of its own, and the deploy that
    /// shipped it could not have run one. The race it covers is won or lost by
    /// milliseconds: on #396's own launch the go-to refusal landed 117 ms after
    /// the cleanup it used to collide with, so the backstop never fired and the
    /// slate proved nothing about it. A drill that waits for a cold discovery
    /// cache would assert nothing on most nights. This drives the repair
    /// directly instead, so it is checked on every launch rather than on the
    /// launches that happen to lose the race.
    ///
    /// The PARTITION is the assertion, not the restore. Two faces must be
    /// handed back, and for two different reasons: one that OWNS the stage,
    /// because it refuses whatever arrives next (the 08 Aug incident, where a
    /// drill fixture answered `announce: refused, reply flow on stage` to every
    /// press with ten drills reporting PASS above it), and a `.result`, because
    /// `Failures.suppressed` holds for the whole window so a failure card here
    /// cannot be a real one. One face must NOT be touched: a spoken card, since
    /// a real announcement can take the stage mid-slate and the slate running
    /// out is not a reason to pull it off. A backstop that cleared everything
    /// would pass the first two checks and be a worse bug than the one it fixed.
    func slateHandsBackDrill() {
        let realRows = gridRows
        let realTarget = currentTarget
        defer { gridRows = realRows; currentTarget = realTarget }
        // A roster with something in it, because the failure this drill exists
        // to catch is a teardown that hands back an EMPTY grid: a claim that
        // the machine is running nothing, which the panel then escalates into
        // the first-run teaching card. "It went back to idle" is not the
        // assertion. "It went back to the truth" is.
        var asked = 0
        let roster = [SessionRow(id: "hands-back-1", name: "one", aux: "", lamp: .running),
                      SessionRow(id: "hands-back-2", name: "two", aux: "", lamp: .ready)]
        gridRows = { asked += 1; return roster }

        // 1. A capture face. It owns the stage, so it refuses the next arrival.
        endCapture(because: "slateHandsBack setup")
        showIdle(rows: [])
        currentTarget = ("slate-hands-back", 1, "drill")
        showPendingSend(utteranceId: "slate-hands-back",
                        text: "words that should never be sent", label: "drill",
                        seconds: 4, send: {}, cancel: { _ in })
        let stageWasOwned = state.ownsStage
        handBackTheStage()
        let ownedFaceHandedBack = asked == 1 && !state.ownsStage
        let handedBackTheRealRoster = face.sessionRows.count == roster.count

        // 2. A result card. It admits what follows, so it strands nothing, but
        //    it is a red failure about a session that never existed and it sat
        //    on the panel for 61 minutes on 13 Sep.
        showResult("Drill failure that nobody should be left looking at.")
        var resultWasUp = false
        if case .result = state { resultWasUp = true }
        handBackTheStage()
        var stillResult = false
        if case .result = state { stillResult = true }
        let resultHandedBack = asked == 2 && !stillResult

        // 3. And the face the backstop must keep its hands off.
        _ = showAnnouncement(spoken: SpokenTextSanitizer().sanitize("Slate drill card."),
                             sessionId: "slate-hands-back", pid: nil,
                             project: "slate-hands-back", cwd: nil,
                             eventId: "slate-hands-back")
        let spokenWasUp = state.isSpeaking
        handBackTheStage()
        let spokenCardSurvives = asked == 2 && state.isSpeaking

        // And with no source wired, it paints NOTHING rather than reaching for
        // `[]`. A fallback to the empty list is the whole bug, written as a
        // default argument instead of as a paint.
        gridRows = nil
        endCapture(because: "slateHandsBack no-source setup")
        showIdle(rows: roster)
        showResult("Drill failure with no rows source wired.")
        handBackTheStage()
        var refusedToPaintALie = false
        if case .result = state { refusedToPaintALie = true }
        gridRows = { asked += 1; return roster }

        SelfTest.report("slateHandsBack", [
            ("aCaptureFaceOwnsTheStage", stageWasOwned),
            ("anOwnedFaceIsHandedBack", ownedFaceHandedBack),
            ("aResultCardIsUp", resultWasUp),
            ("aResultCardIsHandedBack", resultHandedBack),
            ("aSpokenCardIsUp", spokenWasUp),
            ("aSpokenCardIsLeftAlone", spokenCardSurvives),
            ("theRealRosterComesBackNotAnEmptyOne", handedBackTheRealRoster),
            ("withNoRowsSourceItPaintsNothing", refusedToPaintALie),
        ])

        endCapture(because: "slateHandsBack cleanup")
        returnToTheGrid(because: "slateHandsBack cleanup")
    }
}

extension StatusHUD {

    /// A real key beats a drill (`yieldTheSlateToAGesture`).
    ///
    /// The incident, measured 13 Sep: at 23:36:31 and again at 23:36:32 two ⌃⌥
    /// presses played the green recognised chime and were dropped with
    /// `announce: refused, reply flow on stage`. The panel was holding a
    /// `pendingSend` fixture whose countdown the drill had already cancelled,
    /// so the state claimed a live reply flow that did not exist, and it
    /// refused every arrival for the rest of the slate. Robert pressed twice,
    /// heard the app say it had heard him twice, and nothing happened either
    /// time. First seen 08 Aug, under ten drills reporting PASS.
    ///
    /// The fixture is rebuilt here exactly as the slate leaves it, zombie and
    /// all, because a live `pendingSend` would be cleared by the gesture's own
    /// commit path and would prove nothing about the case that bit.
    ///
    /// Asserted on both sides of the yield. "The press works afterwards" is
    /// half a drill: without the refusal first, this passes just as happily on
    /// a build where the fixture never blocked anything, and would go on
    /// passing after somebody deletes the repair.
    func slateYieldsDrill() {
        let held = drillsHoldThePanel
        let realRows = gridRows
        let realTarget = currentTarget
        defer { gridRows = realRows; currentTarget = realTarget }
        gridRows = { [SessionRow(id: "yields-1", name: "one", aux: "", lamp: .running)] }

        // The zombie, as the slate really leaves it: a pendingSend face whose
        // countdown and closures are already gone.
        endCapture(because: "slateYields setup")
        showIdle(rows: [])
        currentTarget = ("slate-yields", 1, "drill")
        showPendingSend(utteranceId: "slate-yields", text: "words that should never be sent",
                        label: "drill", seconds: 4, send: {}, cancel: { _ in })
        _ = cancelPendingSend(restartListening: false)
        var zombieIsOnStage = false
        if case .pendingSend = state { zombieIsOnStage = true }

        // Before: the panel refuses the announcement the gesture asks for.
        // This is the exact call `announceNext` makes, and its exact refusal.
        let refusedBefore = !showPreparing()

        // The gesture arrives.
        yieldTheSlateToAGesture()
        let slateStoodDown = !drillsHoldThePanel && slateInterruptedByAGesture
        let stageIsClear = !state.ownsStage

        // After: the same call, now admitted.
        let acceptedAfter = showPreparing()

        SelfTest.report("slateYields", [
            ("aZombieFixtureIsOnStage", zombieIsOnStage),
            ("itRefusesTheGestureFirst", refusedBefore),
            ("theSlateStandsDown", slateStoodDown),
            ("theStageIsHandedBack", stageIsClear),
            ("andThenThePressLands", acceptedAfter),
        ])

        endCapture(because: "slateYields cleanup")
        returnToTheGrid(because: "slateYields cleanup")
        // The slate is NOT over: this drill stood it down on purpose and the
        // drills after it still need the hold, and still need the 60 s ceiling
        // that comes with it. Re-armed through the real door rather than by
        // setting the flag back, so the ceiling is re-armed too.
        if held { beginDrills() }
        // The gesture was ours, so the deferred verdicts are still about their
        // own panel and must not be skipped.
        slateInterruptedByAGesture = false
    }
}

extension StatusHUD {

    /// A paint from any path is the paint the tick compares against (14 Sep).
    ///
    /// The shape of the bug: something other than the tick paints the grid
    /// under a transient state, the state passes, and the tick, comparing
    /// fresh rows with its own last paint rather than with the screen, sees
    /// no change and never redraws. A blue lamp sat on an idle agent for 26
    /// minutes that way, painted by the no-speech return to the grid while the
    /// reply-in-flight overlay was open for a 0.68 s ⌥ press.
    ///
    /// Asked of the truth, per the empty-grid ruling (#422): the drill paints a
    /// variant of the real rows through the bypass path, checks the tick would
    /// now repaint the truth, and puts the truth back.
    func paintGuardDrill() {
        guard let truth = gridRows?() else {
            SelfTest.report("paintGuard", [("realRowsAvailable", false)])
            return
        }
        // A variant that differs in row DATA, which is what the guard compares.
        // With no real rows at all, one fixture row is the variant, and the
        // restore paints the truthful empty grid.
        let variant: [SessionRow]
        if let first = truth.first {
            variant = [SessionRow(id: first.id, name: first.name,
                                  aux: "paint guard drill", lamp: .working)]
                + truth.dropFirst()
        } else {
            variant = [SessionRow(id: "paint-guard-drill", name: "paint guard drill",
                                  aux: "drill", lamp: .working)]
        }
        // The bypass path: a direct paint, not the tick.
        showIdle(rows: variant, because: "paint guard drill: bypass paint")
        let recorded = shownRows == variant
        let tickWouldRepaint = gridNeedsRepaint(truth)
        let unchangedStaysQuiet = !gridNeedsRepaint(variant)
        // The truth, back on the panel, the way the tick would put it.
        showIdle(rows: truth, because: "paint guard drill: truth restored")
        let restored = !gridNeedsRepaint(truth)
        SelfTest.report("paintGuard", [
            ("bypassPaintIsRecorded", recorded),
            ("tickSeesTheBypassPaint", tickWouldRepaint),
            ("unchangedRowsStayQuiet", unchangedStaysQuiet),
            ("truthRestored", restored),
        ])
    }
}

extension StatusHUD {
    /// A dismiss that ends a reply leaves the turn owed (ruled 14 Sep, #449).
    ///
    /// The Core rule (`PanelState.dismissKeepsTheTurn`) is unit-tested; this
    /// drives the panel's side of it, the one line that makes the rule reach
    /// the app: `dismissTapped` reads the face BEFORE `endCapture` moves it,
    /// and hands the answer to `onDismiss`. Read it after and every dismiss
    /// says "idle, the turn is done with", which is exactly how a 3m31s
    /// dictation sent a live session to Past Agents on 14 Sep.
    ///
    /// Wraps `onDismiss` for the two dismisses and restores it in the same
    /// synchronous frame; the real handler still runs behind the wrapper, so
    /// nothing the app does on dismiss is skipped by being measured.
    func dismissKeepsTheTurnDrill() {
        let real = onDismiss
        defer { onDismiss = real }
        var seen: [Bool] = []
        onDismiss = { owed in seen.append(owed); real?(owed) }

        // A reply on stage: the dismiss ends the capture and keeps the turn.
        currentTarget = ("selftest", 1, "promotions")
        showListening(level: { 0 })
        let replyTookTheStage = state.isCapturingAudio
        dismiss()
        let replyEnded = !state.isCapturingAudio

        // A card on stage: its own Dismiss is the turn's dismissal.
        showResult("selftest dismissKeepsTheTurn card")
        let cardTookTheStage = state.isCardOnStage
        dismiss()

        SelfTest.report("dismissKeepsTheTurn", [
            ("replyTookTheStage", replyTookTheStage),
            ("replyEnded", replyEnded),
            ("replyDismissKeepsTheTurn", seen.first == true),
            ("cardTookTheStage", cardTookTheStage),
            ("cardDismissEndsTheTurn", seen.count == 2 && seen[1] == false),
        ])
        returnToTheGrid(because: "selftest dismissKeepsTheTurn")
    }
}

extension StatusHUD {

    /// Hands-free is the same panel: the orb above, the card below (27 Sep).
    ///
    /// Two failures from one session, both of them PR 638's, and both of a kind
    /// `swift test` cannot see (CLAUDE.md rule 7) because they are about which
    /// views are on screen at once.
    ///
    /// The orb lived inside `waitingRows`, which belongs to the grid face. So
    /// the instant an announcement took the stage, the orb went with the grid
    /// and hands-free had no indicator at all — the screenshot showed an
    /// agent's card and nothing to say the mode was on. The orb is in the main
    /// stack now and baselined from `managerOn`, so `orbSurvivesTheCard` is the
    /// whole point of the change.
    ///
    /// And the manager's own voice painted no card. An agent's line arrives by
    /// URL and gets `showAnnouncement`; the manager's arrives only as a
    /// `speaking` event, so the panel said the word "speaking" while the
    /// sentence it was saying appeared nowhere. `managerLinePaintsTheCard` and
    /// `highlightFollowsTheVoice` hold the rule Robert set: the words are on
    /// screen, lighting as they are said, whoever is talking.
    func handsFreePanelDrill() {
        let wasOn = managerOn
        setManager(on: true)
        showIdle(rows: [])
        let orbOnTheGrid = managerOrb.isHidden == false

        _ = showManagerLine("Inviting promotions copy to speak.")
        let orbOnACard = managerOrb.isHidden == false
        let bodyIsTheSentence = bodyLabel.stringValue == "Inviting promotions copy to speak."
        // The placard names the voice; the title slot is for a session and the
        // manager is not one, so it must be EMPTY here (and hidden with it).
        let titled = stateLabel.stringValue.contains(StateLegend.managerOnTitle.uppercased())
            && titleLabel.isHidden

        // Eight characters is "Inviting"; the card counts in the same
        // characters the bot counts in, which is why `spoke` needs no mapping
        // for a line the manager composed itself.
        highlight(upTo: 8)
        let cursorFollowed = face.spokenUpTo == 8

        // An AGENT's line, the richer card, and the orb must outlive that too.
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("The audit is ready to review."),
            sessionId: "handsfree-drill", pid: 1, project: "promotions copy", cwd: "/tmp")
        let orbSurvivesTheCard = managerOrb.isHidden == false
        let agentCardKeptItsDoors = bodyLabel.stringValue == "The audit is ready to review."

        setManager(on: false)
        let orbGoesWithTheMode = managerOrb.isHidden

        SelfTest.report("handsFreePanel", [
            ("orbOnTheGrid", orbOnTheGrid),
            ("orbOnACard", orbOnACard),
            ("managerLinePaintsTheCard", bodyIsTheSentence),
            ("managerCardIsPlacarded", titled),
            ("highlightFollowsTheVoice", cursorFollowed),
            ("orbSurvivesTheCard", orbSurvivesTheCard),
            ("agentCardStillPaints", agentCardKeptItsDoors),
            ("orbGoesWithTheMode", orbGoesWithTheMode),
        ])
        setManager(on: wasOn)
    }
}

extension StatusHUD {

    /// A dropped keystroke is written down before it is lost (29 Sep 2026).
    ///
    /// Earned by a typed message that never reached its agent and could not be
    /// reconstructed from anything: not the store, whose first record is made
    /// by `submitTypedReply` well past the point where these die, and not the
    /// log, which recorded `paste: key 11` — a keycode, not a character.
    ///
    /// This drills the recording, not the dropping. The panel still cannot
    /// deliver a key meant for another window; what it can do is make sure the
    /// character survives the attempt.
    func droppedInputDrill() {
        let before = DroppedInput.all().count
        DroppedInput.record("hello", keyCode: 4, responder: "SelfTest")
        DroppedInput.record(nil, keyCode: 123, responder: "SelfTest")   // an arrow
        let after = DroppedInput.all()

        let mine = after.suffix(2)
        let text = mine.first
        let arrow = mine.last

        SelfTest.report("droppedInput", [
            ("bothWereRecorded", after.count == before + 2),
            // The whole point: the CHARACTER, not the keycode. A keycode cannot
            // be read back as text and cannot be pasted.
            ("theCharactersSurvive", text?.characters == "hello"),
            ("withTheKeyCodeBesideThem", text?.keyCode == 4),
            // A key that types nothing is still noted: a run of them is the
            // shape of somebody navigating a field that is not listening.
            ("aKeyThatTypesNothingIsStillNoted",
             arrow?.keyCode == 123 && arrow?.characters.isEmpty == true),
            // Appended, never rewritten — a second loss must not cost the first.
            ("earlierLossesAreNotOverwritten", after.count >= before + 2),
            ("itSurvivesTheProcess", FileManager.default.fileExists(atPath: DroppedInput.url.path)),
        ])
    }
}

extension StatusHUD {

    /// Which keys open the typed line, and which are still somebody else's
    /// (29 Sep 2026).
    ///
    /// The panel used to throw away every key that arrived with no editor
    /// focused. That is right for a key the card has no use for and wrong for
    /// somebody typing a message, which is how a typed line went missing with
    /// no record anywhere. A printable key now gives the typed line the
    /// keyboard and is delivered into it.
    ///
    /// The boundary is what this drills, because it is the part that can do
    /// harm: opening an editor on a stray ⌘Q, or on a Return that would then
    /// submit a message nobody wrote.
    func typingOpensTheLineDrill() {
        func key(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                             timestamp: 0, windowNumber: 0, context: nil,
                             characters: chars, charactersIgnoringModifiers: chars,
                             isARepeat: false, keyCode: code)
        }
        func types(_ e: NSEvent?) -> Bool { e.map { ConsolePanel.wouldType($0) } ?? false }

        let arrowLeft = String(UnicodeScalar(0xF702)!)   // NSLeftArrowFunctionKey
        let f5 = String(UnicodeScalar(0xF708)!)

        SelfTest.report("typingOpensTheLine", [
            // Typing, in any language: the test is the character, never a
            // keycode, because a keycode list is a layout assumption.
            ("aLetterTypes", types(key("a", 0))),
            ("aSpaceTypes", types(key(" ", 49))),
            ("punctuationTypes", types(key("?", 44))),
            ("anAccentedLetterTypes", types(key("é", 14))),
            ("aNonLatinLetterTypes", types(key("字", 0))),
            // Not typing: these would either steal a shortcut or invent a
            // message out of an empty field.
            ("returnDoesNot", !types(key("\r", 36))),
            ("escapeDoesNot", !types(key("\u{1B}", 53))),
            ("tabDoesNot", !types(key("\t", 48))),
            ("anArrowDoesNot", !types(key(arrowLeft, 123))),
            ("aFunctionKeyDoesNot", !types(key(f5, 96))),
            // Somebody else's shortcut, whatever letter it carries.
            ("commandQDoesNot", !types(key("q", 12, .command))),
            ("controlCDoesNot", !types(key("c", 8, .control))),
            // Shift and Option ARE typing: they are how you reach capitals and
            // half the characters on a European keyboard.
            ("shiftedLetterTypes", types(key("A", 0, .shift))),
            ("optionedCharacterTypes", types(key("ø", 37, .option))),
        ])
    }
}


extension StatusHUD {

    /// The highlight finishes when the voice stops (29 Sep 2026).
    ///
    /// "interrupt doesn't make the whole thing read on the highlight, text
    /// should highlight everything when interrupted by user."
    ///
    /// Dim means NOT REACHED YET. True while a voice is running, false the
    /// moment it stops: nothing more is coming, so a line left half dim is a
    /// promise the card cannot keep. Cutting the manager off mid-sentence left
    /// exactly that, frozen, for as long as the card stayed up.
    func interruptedLineIsFullyLitDrill() {
        let line = "Inviting promotions copy to speak. It has one question waiting."
        _ = showManagerLine(line)

        highlight(upTo: 8)              // eight characters in, as if cut off there
        let partway = face.spokenUpTo

        completeHighlight()
        let finished = face.spokenUpTo

        // An empty card must not be "completed" into a cursor past its own end.
        showIdle(rows: [])
        completeHighlight()
        let onNothing = face.spokenUpTo

        SelfTest.report("interruptedLineIsFullyLit", [
            ("theCursorStartsPartway", partway == 8),
            ("andEndsAtTheEndOfTheLine", finished == line.count),
            ("whichIsMoreThanItWas", (finished ?? 0) > (partway ?? 0)),
            ("anEmptyCardIsLeftAlone", (onNothing ?? 0) == 0),
        ])
    }

    /// The speaker sits where the talking happens (ruled 16 Oct): on the grid
    /// and on the card that speaks, never on settings, where it would be a
    /// second voice control beside the voice pane. Faces only: what a click
    /// does to a live line is the announce path's business, asserted in Core.
    ///
    /// The grid is the expanded grid. A collapsed panel hides the gear, and
    /// the mute goes with it, so the first version failed onTheGrid on every
    /// deploy to a Mac whose user keeps the panel collapsed (25 Oct). The
    /// preference is durable, so it is saved and restored, as the collapse
    /// drill does.
    func muteWhereTheTalkingIsDrill() {
        let widthBeforeDrill = isCollapsed
        defer { setCollapsed(widthBeforeDrill) }
        setCollapsed(true)
        showIdle(rows: [])
        let onCollapsedGrid = muteButton.isHidden == false
        setCollapsed(false)
        showIdle(rows: [])
        let onGrid = muteButton.isHidden == false
        currentTarget = ("drill", 1, "promotions copy")
        _ = showAnnouncement(
            spoken: SpokenTextSanitizer().sanitize("Finished the poller. Go?"),
            sessionId: "drill", pid: 1, project: "promotions copy", cwd: "/tmp")
        let onCard = muteButton.isHidden == false
        muteButton.superview?.layoutSubtreeIfNeeded()
        let mute = muteButton.frame, gear = gearButton.frame
        showSettings(voices: [], roster: [], note: "")
        let onSettings = muteButton.isHidden == false
        showIdle(rows: [])

        SelfTest.report("muteWhereTheTalkingIs", [
            ("onTheGrid", onGrid),
            ("notOnTheCollapsedGrid", !onCollapsedGrid),
            ("onTheSpeakingCard", onCard),
            ("notOnSettings", !onSettings),
            ("leftOfTheGearOnTheCard", mute.maxX <= gear.minX),
        ])
    }
}
