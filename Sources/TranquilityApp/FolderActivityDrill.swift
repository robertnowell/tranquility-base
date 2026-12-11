import AppKit
import TranquilityCore

extension StatusHUD {
    /// The user's 150-row problem, through the real panel's drag entry points.
    /// All membership, pins and names live in a disposable store.
    func folderActivityDrill() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("folder-activity-\(UUID())")
        let realStore = projects, modelWas = nameFoldersWithModel
        projects = ProjectStore(url: directory.appendingPathComponent("projects.json"))
        nameFoldersWithModel = false
        defer {
            releaseHeldGrid(because: "folder activity drill finished")
            projects = realStore
            nameFoldersWithModel = modelWas
            undoDrop = nil
            namingFolders = []
            clearReceipt()
            showIdle(rows: [])
            try? FileManager.default.removeItem(at: directory)
        }
        func row(_ id: String, _ time: Double, _ lamp: Lamp = .ready) -> SessionRow {
            SessionRow(id: id, name: id, aux: "", lamp: lamp, hasRecordedTurn: true,
                       lastActivity: Date(timeIntervalSince1970: time))
        }
        let rows = [row("old", 1), row("a", 10), row("b", 20), row("c", 200), row("peer", 2)]
            + (0..<145).map { row("loose\($0)", 300 + Double($0), .working) }
        projects.update {
            $0.create(name: "A", with: ["old", "a"], id: "a")
            $0.create(name: "B", with: ["b"], id: "b")
            $0.create(name: "C", with: ["c"], id: "c")
            $0.setPinned("a", true)
            $0.setPinned("b", true)
        }
        showIdle(rows: rows)
        scrollGridToTop()
        func order() -> [String] { gridLines.map { $0.line.folder?.id ?? $0.line.row!.id } }
        let initial = order()
        let pinsFirst = Array(initial.prefix(5)) == ["a", "a", "old", "b", "b"]
        let recentLooseBeforeFolder = initial.firstIndex(of: "loose144")! < initial.firstIndex(of: "c")!
        let allPresent = gridLines.compactMap(\.line.row).count == 150
        let persisted = ProjectStore(url: projects.url).current == projects.current
        let aHeader = header(for: "a")
        let pinControl = aHeader?.pinButton.toolTip == "Unpin folder"
            && header(for: "c")?.pinButton.toolTip == "Pin folder at the top"
        let refreshed = rows.filter { $0.id != "c" } + [row("c", 50_000, .working)]
        showIdle(rows: refreshed)
        let activityOrder = order()
        let pinsStay = Array(activityOrder.prefix(5)) == Array(initial.prefix(5))
        let folderRises = activityOrder.firstIndex(of: "c")! < activityOrder.firstIndex(of: "loose144")!
        header(for: "b")?.pinButton.performClick(nil)
        let unpinWorks = projects.current.folder(id: "b")?.pinned == false
        header(for: "b")?.pinButton.performClick(nil)
        let repinWorks = projects.current.folders.filter(\.pinned).map(\.id) == ["a", "b"]
        showIdle(rows: rows)
        scrollGridToTop()

        func event(_ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDragged, location: point, modifierFlags: [], timestamp: 0,
                              windowNumber: panel!.windowNumber, context: nil, eventNumber: 0,
                              clickCount: 1, pressure: 1)!
        }
        func start(_ id: String) {
            let view = gridLines.first { $0.line.row?.id == id }!.view
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            rowDragged(id, from: view, phase: .began, event: event(point))
        }
        func center(_ view: NSView) -> NSPoint {
            view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }
        var leaveAtGap = false, movedAgentVisible = false, joinedMember = false, pairHasTwo = false
        var outsideIsNoDrop = false, previewSaysMoveOut = false, reorderedPins = false
        var edgeScrolls = false, gapsReorderPins = false
        if !displayIsAsleep() {
            let bHeader = header(for: "b")!
            let at = gridDoc.arrangedSubviews.firstIndex { $0 === bHeader }!
            let gap = gridDoc.arrangedSubviews[at - 1]
            start("old")
            let viewport = gridScroll.convert(gridScroll.bounds, to: nil)
            let edge = NSPoint(x: viewport.minX + 80, y: viewport.minY + 2)
            let was = gridScroll.contentView.bounds.origin.y
            scrollDragViewport(at: edge)
            let down = gridScroll.contentView.bounds.origin.y > was
            scrollDragViewport(at: NSPoint(x: viewport.minX + 80, y: viewport.maxY - 2))
            edgeScrolls = down && gridScroll.contentView.bounds.origin.y == was
            scrollGridToTop()
            moveDrag(to: center(gap))
            leaveAtGap = gridDrag?.target == .leave && gap is FolderDropGapView
            previewSaysMoveOut = gridDrag?.hint?.stringValue == "Move out of folder"
            endDrag()
            let old = gridLines.first { $0.line.row?.id == "old" }!.view
            movedAgentVisible = projects.current.folder(of: "old") == nil
                && gridScroll.contentView.documentVisibleRect.contains(old.convert(old.bounds, to: gridDoc))
            // Both agents now sit at the bottom. A direct drop makes exactly this pair.
            start("old")
            let peer = gridLines.first { $0.line.row?.id == "peer" }!.view
            moveDrag(to: center(peer))
            gridDrag?.resting?.since = Date().addingTimeInterval(-1)
            retarget()
            endDrag()
            if let pair = projects.current.folder(of: "old") {
                pairHasTwo = projects.current.folder(of: "peer")?.id == pair.id
                    && projects.current.memberCount(of: pair.id) == 2 && !pair.pinned
            }
            // A member target means its enclosing folder, even after the same hold.
            start("old")
            revealFolderOrAgent(folder: "c")
            let member = gridLines.first { $0.line.row?.id == "c" }!.view
            moveDrag(to: center(member))
            joinedMember = gridDrag?.target == .join(folder: "c")
            endDrag()
            joinedMember = joinedMember && projects.current.folder(of: "old")?.id == "c"
            start("old")
            moveDrag(to: NSPoint(x: -100, y: -100))
            outsideIsNoDrop = gridDrag?.target == nil
            endDrag()
            scrollGridToTop()
            let header = header(for: "b")!
            dragged(.folder("b"), view: header, phase: .began, event: event(center(header)))
            let target = self.header(for: "a")!
            moveDrag(to: target.convert(NSPoint(x: 80, y: target.bounds.maxY - 2), to: nil))
            endDrag()
            reorderedPins = projects.current.folders.filter(\.pinned).map(\.id) == ["b", "a"]
            let moving = self.header(for: "a")!
            dragged(.folder("a"), view: moving, phase: .began, event: event(center(moving)))
            moveDrag(to: center(gridDoc.arrangedSubviews[0]))
            gapsReorderPins = gridDrag?.target == .reorder(folder: "b", after: false)
            endDrag()
            gapsReorderPins = gapsReorderPins && projects.current.folders.filter(\.pinned).map(\.id) == ["a", "b"]
        }
        SelfTest.report("folderActivity", [
            ("pinsFirst", pinsFirst), ("recentLooseBeforeFolder", recentLooseBeforeFolder),
            ("all150AgentsPresent", allPresent), ("pinsSurviveReload", persisted),
            ("pinControl", pinControl), ("activityNeverMovesPins", pinsStay),
            ("latestMemberMovesUnpinnedFolder", folderRises),
            ("unpinButtonWorks", unpinWorks), ("repinningAppends", repinWorks),
        ])
        if displayIsAsleep() {
            SelfTest.skipped("folderActivityDrag", because: "display asleep, frames do not animate")
        } else {
            SelfTest.report("folderActivityDrag", [
                ("gapBetweenFoldersMovesOut", leaveAtGap), ("dropSaysMoveOut", previewSaysMoveOut),
                ("oldAgentRevealedAfterDrop", movedAgentVisible), ("pairContainsOnlyTwoAgents", pairHasTwo),
                ("memberTargetJoinsItsFolder", joinedMember), ("outsideViewportCancels", outsideIsNoDrop),
                ("manualDragReordersPins", reorderedPins), ("gapsAlsoReorderPins", gapsReorderPins),
                ("viewportEdgeScrolls", edgeScrolls),
            ])
        }
    }
}
