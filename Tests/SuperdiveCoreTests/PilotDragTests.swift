import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// A drag step: its path is placed on the screenshot its turn was planned on, its target is the area the path must
/// stay inside, and it is never fired twice.
@Suite struct PilotDragTests {
    /// A drag on the canvas from (200, 300) to (600, 700) of the 1000 × 1000 test display.
    private static let drag = Step(kind: .drag, target: "the white canvas", path: [[0.2, 0.3], [0.6, 0.7]])
    private static let points = [CGPoint(x: 200, y: 300), CGPoint(x: 600, y: 700)]
    /// A request the Grammar and the Router can't take: it goes to the Brain.
    private static let request = "draw a box on the canvas, then stop"

    /// Jev boxes the canvas centred at (x, y) on every look and sees every condition at `done`.
    private static func canvas(x: Double = 0.5, y: Double = 0.5, size: Double = 0.8, done: Double = 0.1) -> ScriptedReflexes {
        ScriptedReflexes { _, obs, _ in .found(obs, x: x, y: y, size: size, done: done) }
    }

    private static func drags(_ rig: PilotRig) -> [Action] {
        rig.hands.actions.get().filter { if case .drag = $0 { true } else { false } }
    }

    /// The detail of the frame the Brain was sent for its `index`th request.
    private static func detail(_ rig: PilotRig, request index: Int) -> FrameDetail? {
        let requests = rig.brain.requests.get()
        guard requests.indices.contains(index), let frame = requests[index].observation?.frame else { return nil }
        return rig.eyes.details.get()[frame.sequence]
    }

    @Test func aPathIsMappedFromTheTurnsScreenshot() async {
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag])])
        #expect(await rig.run(Self.request) == .done(nil))
        #expect(rig.hands.actions.get() == [.drag(Self.points)])
        // The HUD moves off the whole path.
        #expect(rig.events.get().contains(.target(CGRect(x: 200, y: 300, width: 400, height: 400), label: "the white canvas")))
    }

    @Test func aDragNeverSkipsOnADoneWhenAlreadyTrue() async {
        var outline = Self.drag
        outline.doneWhen = "a rectangle is on the canvas"
        let rig = PilotRig(reflexes: Self.canvas(done: 0.95), plans: [Plan(steps: [outline])])
        #expect(await rig.run(Self.request) == .done(nil))
        #expect(rig.hands.actions.get() == [.drag(Self.points)])
        // A drawing adds up: the locate look doesn't ask whether it is done already.
        let locate = rig.reflexes.asks.get().first { $0.target != nil }
        #expect(locate != nil && locate?.doneWhen == nil)
    }

    @Test func aPathLeavingTheTargetReplansWithoutActing() async {
        let off = Step(kind: .drag, target: "the white canvas", path: [[0.3, 0.3], [0.98, 0.98]])
        let rig = PilotRig(reflexes: Self.canvas(x: 0.4, y: 0.4, size: 0.4),
                           plans: [Plan(steps: [off]), Plan(reply: "Left it.", steps: [])])
        _ = await rig.run(Self.request)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "The path leaves the white canvas, so nothing was dragged.")
        #expect(Self.detail(rig, request: 1) == .look)
    }

    @Test func aMovedWindowReplans() async {
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag]), Plan(reply: "Left it.", steps: [])])
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 800, height: 600))
        // The window moves after the Brain's look, before the drag.
        rig.reflexes.verdictHandler.set { [ax = rig.ax] ask, obs, _ in
            if ask.target != nil { ax.windowFrame.set(CGRect(x: 140, y: 100, width: 800, height: 600)) }
            return .found(obs, x: 0.5, y: 0.5, size: 0.8)
        }
        _ = await rig.run(Self.request)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().map(\.replanReason)
            == [nil, "The window moved since the plan, so nothing was dragged."])
        #expect(Self.detail(rig, request: 1) == .look)
        // Within 2 pt it hasn't moved.
        #expect(!Pilot.windowMoved(CGRect(x: 100, y: 100, width: 800, height: 600),
                                   CGRect(x: 102, y: 98, width: 801, height: 600)))
    }

    @Test func aBrainBoxFencesThePathToItsEdges() async {
        // The Brain boxed the canvas on the path's look: a stroke may reach its edges, never past them.
        let boxed = Step(kind: .drag, target: "the white canvas", at: [0.2, 0.3, 0.6, 0.7], path: [[0.2, 0.3], [0.6, 0.7]])
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [boxed])])
        #expect(await rig.run(Self.request) == .done(nil))
        #expect(rig.hands.actions.get() == [.drag(Self.points)])

        var past = boxed
        past.path = [[0.2, 0.3], [0.615, 0.7]] // 15 pt into the panel beside it, inside 2 % of the display
        let bleeding = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [past]), Plan(reply: "Left it.", steps: [])])
        _ = await bleeding.run(Self.request)
        #expect(bleeding.hands.actions.get().isEmpty)
        #expect(bleeding.brain.requests.get().last?.replanReason == "The path leaves the white canvas, so nothing was dragged.")
    }

    @Test func aDropOnDiskUtilitysEraseIsRefused() async {
        let disk = AppInfo(name: "Disk Utility", bundleID: SafetyRules.diskUtility, pid: 9)
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag])])
        rig.eyes.app.set(disk)
        rig.ax.front.set(disk)
        rig.ax.elements.set([button(1, "Erase", CGRect(x: 590, y: 690, width: 20, height: 20))])
        let outcome = await rig.run(Self.request)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.steps.get().isEmpty, "refused, never asked")
        #expect(outcome == .failed("Superdive won't erase, partition or restore a disk. Do it yourself in Disk Utility if you're sure."))
    }

    @Test func anOKCoversTheControlsAtBothEnds() async {
        // The folder under the drop turns into another while the Guard asks: that OK isn't for it.
        let photo = button(1, "Photo", CGRect(x: 190, y: 290, width: 20, height: 20))
        let projects = button(2, "Projects", CGRect(x: 590, y: 690, width: 20, height: 20))
        let clients = button(2, "Clients", projects.frame)
        var move = Self.drag
        move.risky = true
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [move])]) { $0.approval = .countdown(seconds: 3) }
        rig.ax.elements.set([photo, projects])
        rig.guardian.onConfirm.set { [ax = rig.ax] _ in ax.elements.set([photo, clients]) }
        #expect(await rig.run(Self.request) == .done(nil))
        #expect(rig.guardian.steps.get().map(\.target) == ["Photo to Projects", "Photo to Clients"])
        #expect(rig.hands.actions.get() == [.drag(Self.points)])
    }

    @Test func draggingSelectedFilesToTheTrashNeedsAnExplicitOK() async {
        // Finder's selection can't be read here, so it may be many files: a countdown isn't enough.
        let finder = AppInfo(name: "Finder", bundleID: SafetyRules.finder, pid: 7)
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag])]) {
            $0.approval = .countdown(seconds: 3)
        }
        rig.eyes.app.set(finder)
        rig.ax.front.set(finder)
        rig.ax.elements.set([UIElement(id: 1, role: "AXDockItem", label: "Trash",
                                       frame: CGRect(x: 590, y: 690, width: 20, height: 20), ownerBundleID: "com.apple.dock")])
        _ = await rig.run(Self.request)
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get() == [.drag(Self.points)])
    }

    @Test func aDragInFinderAsksTheGuardAndADeclineFiresNothing() async {
        let finder = AppInfo(name: "Finder", bundleID: "com.apple.finder", pid: 7)
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag])])
        rig.eyes.app.set(finder)
        rig.ax.front.set(finder)
        rig.guardian.answer.set(false)
        let outcome = await rig.run(Self.request)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.steps.get().map(\.kind) == [.drag])
        if case .stopped = outcome {} else { Issue.record("\(outcome)") }
        // Moving files, Dock items or mail is risky by rule; a canvas isn't.
        #expect(DragRisk.movesItems(app: nil, owners: ["com.apple.dock"]))
        #expect(DragRisk.movesItems(app: AppInfo(name: "Mail", bundleID: nil), owners: []))
        #expect(DragRisk.movesItems(app: testApp, owners: [nil, "com.microsoft.Outlook"]))
        #expect(!DragRisk.movesItems(app: AppInfo(name: "Sketch", bundleID: "com.bohemiancoding.sketch3"), owners: [nil]))
    }

    @Test func aDropOnASensitiveWindowNeedsAnExplicitOK() async {
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag])]) {
            $0.approval = .countdown(seconds: 3)
        }
        let end = Self.points[1]
        rig.ax.windowOwnerAnswer.set { $0 == end ? "com.apple.Terminal" : nil }
        _ = await rig.run(Self.request)
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.ax.windowOwnerCalls.get().contains(Self.points[0]))
        #expect(rig.ax.windowOwnerCalls.get().contains(end))
        #expect(rig.hands.actions.get() == [.drag(Self.points)])
    }

    @Test func aDragIsNeverReFired() async {
        var outline = Self.drag
        outline.doneWhen = "a rectangle is on the canvas"
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [outline]), Plan(reply: "Left it.", steps: [])])
        _ = await rig.run(Self.request)
        #expect(Self.drags(rig).count == 1)
        #expect(rig.brain.requests.get().last?.replanReason
            == "Did \"Drag in the white canvas (2 points)\", but \"a rectangle is on the canvas\" didn't happen (outcome unknown).")
    }

    @Test func aHeldDragLooksAgainThenFiresOnce() async {
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag])])
        rig.hands.holds.set(1)
        #expect(await rig.run(Self.request) == .done(nil))
        #expect(rig.hands.held.get() == [.drag(Self.points)])
        #expect(rig.hands.actions.get() == [.drag(Self.points)])
        #expect(rig.reflexes.asks.get().filter { $0.target != nil }.count == 2)
    }

    @Test func aRegionChangeBeforeFiringRelocates() async {
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag])])
        rig.eyes.changedAnswers.set([true])
        #expect(await rig.run(Self.request) == .done(nil))
        #expect(rig.reflexes.asks.get().filter { $0.target != nil }.count == 2)
        #expect(rig.hands.actions.get() == [.drag(Self.points)])

        let retries = PilotSettings().maxRetries
        let moving = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag]), Plan(reply: "Left it.", steps: [])])
        moving.eyes.changedAnswers.set(Array(repeating: true, count: retries + 1))
        _ = await moving.run(Self.request)
        #expect(moving.hands.actions.get().isEmpty)
        #expect(moving.brain.requests.get().last?.replanReason == "the white canvas kept moving.")
        // Only the pixels under the path are watched, never the whole canvas (drawing changes it).
        let path = CGRect(x: 192, y: 292, width: 416, height: 416)
        #expect(moving.eyes.changedRegions.get() == Array(repeating: path, count: retries + 1))
    }

    @Test func aDragReportsDragTiming() async {
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag])])
        _ = await rig.run(Self.request)
        #expect(rig.events.get().contains { if case .timing(let timing) = $0 { timing.kind == .drag } else { false } })
        #expect(Pilot.timingKind(Self.drag) == .drag)
    }

    @Test func aDragCutPartWayReplansAndNeverRepeats() async {
        let rig = PilotRig(reflexes: Self.canvas(), plans: [Plan(steps: [Self.drag]), Plan(reply: "Left it.", steps: [])])
        rig.hands.cuts.set([ActionInterrupted(partial: true)])
        let pilot = rig.pilot
        Task {
            for _ in 0..<400 {
                if await pilot.isPaused { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            await pilot.resume()
        }
        #expect(await rig.run(Self.request) == .done("Left it."))
        #expect(rig.hands.actions.get() == [.drag(Self.points)], "what was drawn stays: never drawn again")
        #expect(rig.brain.requests.get().last?.replanReason == Pilot.cutOffReason(Self.drag))
        #expect(Self.detail(rig, request: 1) == .look)
    }

    @Test func aDragAreaIsNeverScrolledFor() async {
        // A second miss on the same canvas re-plans instead of scrolling: a scroll would leave the path's screenshot
        // behind.
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.1) },
                           plans: [Plan(steps: [Self.drag]), Plan(steps: [Self.drag]), Plan(reply: "Left it.", steps: [])])
        _ = await rig.run(Self.request)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().map(\.replanReason)
            == [nil, "Couldn't find the white canvas.", "Couldn't find the white canvas."])
    }
}
