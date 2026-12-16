import CoreGraphics
import Synchronization
import Testing
@testable import SuperdiveMac

@Suite struct TakeoverFilterTests {
    private func move(_ x: CGFloat, _ y: CGFloat, at time: Double = 0, synthetic: Bool = false) -> TakeoverFilter.Input {
        .init(kind: .mouseMoved, location: CGPoint(x: x, y: y), time: time, isSynthetic: synthetic)
    }

    private func key(_ code: Int64, at time: Double, isRepeat: Bool = false, synthetic: Bool = false) -> TakeoverFilter.Input {
        .init(kind: .keyDown(keyCode: code, isRepeat: isRepeat), time: time, isSynthetic: synthetic)
    }

    private let escape = Int64(KeyCodes.escape)

    @Test func jitterIsIgnoredButRealMovesAreNot() {
        var filter = TakeoverFilter()
        filter.reset(anchor: CGPoint(x: 100, y: 100))
        #expect(filter.handle(move(102, 101)) == .ignore)
        #expect(filter.handle(move(101, 102)) == .ignore)
        #expect(filter.handle(move(103, 100)) == .ignore, "exactly 3 pt is still jitter")
        #expect(filter.handle(move(103.1, 100)) == .takeover)
    }

    @Test func slowDriftAddsUp() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        #expect(filter.handle(move(2, 0)) == .ignore)
        #expect(filter.handle(move(3, 0)) == .ignore)
        #expect(filter.handle(move(4, 0)) == .takeover)
    }

    @Test func firstMoveWithoutAnchorOnlySetsIt() {
        var filter = TakeoverFilter()
        #expect(filter.handle(move(500, 500)) == .ignore)
        #expect(filter.handle(move(510, 500)) == .takeover)
    }

    @Test func syntheticEventsAreIgnoredAndMoveTheAnchor() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        #expect(filter.handle(move(800, 400, synthetic: true)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 800, y: 400), time: 0, isSynthetic: true)) == .ignore)
        #expect(filter.handle(key(0, at: 0, synthetic: true)) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 0, isSynthetic: true)) == .ignore)
        // The user's hand barely moved relative to where we left the pointer.
        #expect(filter.handle(move(801, 401)) == .ignore)
        #expect(filter.handle(move(820, 400)) == .takeover)
    }

    @Test func syntheticDragsAreIgnoredAndMoveTheAnchor() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        #expect(filter.handle(.init(kind: .mouseDragged, location: CGPoint(x: 800, y: 400), time: 0, isSynthetic: true))
                == .ignore)
        // The user's hand barely moved relative to where our drag left the pointer.
        #expect(filter.handle(move(801, 401)) == .ignore)
        #expect(filter.handle(move(820, 400)) == .takeover)
    }

    @Test func excludedRectsAreNotATakeover() {
        let hud = CGRect(x: 1000, y: 20, width: 300, height: 80)
        var filter = TakeoverFilter(excludedRects: [hud])
        filter.reset(anchor: .zero)
        #expect(filter.handle(move(1100, 50)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 1100, y: 50), time: 0)) == .ignore)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 1290, y: 99), time: 0)) == .ignore)
        // Leaving the HUD is a real move.
        #expect(filter.handle(move(900, 50)) == .takeover)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 900, y: 50), time: 0)) == .takeover)
    }

    @Test func keysAreNeverExcludedByRects() {
        var filter = TakeoverFilter(excludedRects: [CGRect(x: -10_000, y: -10_000, width: 20_000, height: 20_000)])
        #expect(filter.handle(key(0, at: 0)) == .takeover)
    }

    @Test func clicksAndScrollsAreTakeoversEvenWithoutMovement() {
        var filter = TakeoverFilter()
        filter.reset(anchor: CGPoint(x: 5, y: 5))
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 5, y: 5), time: 0)) == .takeover)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 5, y: 5), time: 0)) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 0)) == .takeover)
    }

    @Test func doubleEscapeWithinOneSecond() {
        var filter = TakeoverFilter()
        #expect(filter.escapeWindow == 1.0, "Skydive's window")
        #expect(filter.handle(key(escape, at: 10.0)) == .ignore, "the first Escape is not a takeover")
        #expect(filter.handle(key(escape, at: 10.95)) == .doubleEscape)
        // A third Escape starts over.
        #expect(filter.handle(key(escape, at: 11.0)) == .ignore)
    }

    @Test func slowEscapesDontStop() {
        var filter = TakeoverFilter()
        #expect(filter.handle(key(escape, at: 1.0)) == .ignore)
        #expect(filter.handle(key(escape, at: 2.01)) == .ignore)
        #expect(filter.handle(key(escape, at: 2.5)) == .doubleEscape, "the late one re-armed the stop")
    }

    @Test func outsideATaskOnlyEscapeTwiceCounts() {
        var filter = TakeoverFilter()
        filter.escapeOnly = true
        filter.reset(anchor: .zero)
        // Talking a request in: nothing the user does is a takeover.
        #expect(filter.handle(move(400, 300)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 400, y: 300), time: 0)) == .ignore)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 400, y: 300), time: 0)) == .ignore)
        #expect(filter.handle(key(0, at: 0.5)) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 0.6)) == .ignore)
        // Escape twice still stops, and moving the pointer between the two doesn't break the pair.
        #expect(filter.handle(key(escape, at: 1.0)) == .ignore)
        #expect(filter.handle(move(900, 700, at: 1.2)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.4)) == .doubleEscape)
        // Back to a task: the same input is a takeover again.
        filter.escapeOnly = false
        #expect(filter.handle(key(0, at: 2.0)) == .takeover)
    }

    @Test func escapeTwiceStopsAcrossTheSwitchFromEscapeAloneToTakeover() {
        // The first Escape while the request was spoken, the second once the task's takeover started.
        var filter = TakeoverFilter()
        filter.escapeOnly = true
        #expect(filter.handle(key(escape, at: 1.0)) == .ignore)
        filter.escapeOnly = false
        filter.reset(anchor: .zero)
        #expect(filter.handle(key(escape, at: 1.4)) == .doubleEscape)
    }

    @Test func autorepeatAndSyntheticEscapesDontCount() {
        var filter = TakeoverFilter()
        #expect(filter.handle(key(escape, at: 1.0)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.1, isRepeat: true)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.2, synthetic: true)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.3)) == .doubleEscape)
    }

    @Test func otherInputBetweenEscapesBreaksThePair() {
        var filter = TakeoverFilter()
        #expect(filter.handle(key(escape, at: 1.0)) == .ignore)
        #expect(filter.handle(key(0, at: 1.1)) == .takeover)
        #expect(filter.handle(key(escape, at: 1.2)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.3)) == .doubleEscape)
    }

    @Test func inputOverTheMovingHUDIsNotATakeover() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        #expect(filter.handle(.init(kind: .mouseMoved, location: CGPoint(x: 600, y: 800), time: 0, isExcluded: true)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 600, y: 800), time: 0, isExcluded: true)) == .ignore)
        // The anchor followed the pointer onto the HUD, so leaving it is measured from there.
        #expect(filter.handle(move(602, 801)) == .ignore)
        #expect(filter.handle(move(620, 801)) == .takeover)
    }

    @Test func passiveIgnoresTheUsersInputButStillStopsOnDoubleEscape() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        filter.passive = true
        #expect(filter.handle(move(400, 300)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 400, y: 300), time: 0)) == .ignore)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 400, y: 300), time: 0)) == .ignore)
        #expect(filter.handle(key(0, at: 1.0)) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.0)) == .ignore)
        #expect(filter.handle(key(escape, at: 2.0)) == .ignore)
        #expect(filter.handle(key(escape, at: 2.3)) == .doubleEscape)

        // Back to active: the pointer is measured from where the user left it, not where the step began.
        filter.passive = false
        #expect(filter.handle(move(401, 301)) == .ignore)
        #expect(filter.handle(move(420, 300)) == .takeover)
    }

    @Test func aDragChangesTheScreenLikeAClick() {
        #expect(TakeoverMonitor.kind(of: .leftMouseDragged, event: CGEvent(source: nil)!) == .mouseDragged)
        #expect(TakeoverMonitor.kind(of: .otherMouseDragged, event: CGEvent(source: nil)!) == .mouseDragged)
        let drag = { (x: CGFloat, time: Double) in TakeoverFilter.Input(kind: .mouseDragged, location: CGPoint(x: x, y: 0), time: time) }
        // During the user's turn a drag is theirs, but remembered: an action decided before it may be blind to it.
        var passive = TakeoverFilter()
        passive.reset(anchor: .zero)
        passive.passive = true
        #expect(passive.handle(drag(200, 1.0)) == .ignore)
        #expect(passive.lastPassiveInput == 1.0)
        // Between a lesson's steps the pointer is free, but a drag is not just the pointer: a takeover.
        var free = TakeoverFilter()
        free.reset(anchor: .zero)
        free.pointerFree = true
        #expect(free.handle(move(200, 0, at: 1.0)) == .ignore)
        #expect(free.handle(drag(260, 2.0)) == .takeover)
    }

    @Test func passiveRemembersTheClicksScrollsAndKeysThatWouldHaveBeenATakeover() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        filter.passive = true
        #expect(filter.handle(move(2, 1, at: 1.0)) == .ignore)
        #expect(filter.lastPassiveInput == nil, "jitter is nothing")
        // Moving the pointer away from the step just done changes nothing on screen an action could be blind to.
        #expect(filter.handle(move(300, 200, at: 2.0)) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.5)) == .ignore)
        #expect(filter.lastPassiveInput == nil, "a pointer move or a modifier alone isn't remembered")
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 300, y: 200), time: 3.0)) == .ignore)
        #expect(filter.lastPassiveInput == 3.0)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 300, y: 200), time: 3.5)) == .ignore)
        #expect(filter.lastPassiveInput == 3.5)
        #expect(filter.handle(key(0, at: 4.0)) == .ignore)
        #expect(filter.lastPassiveInput == 4.0)
        #expect(filter.handle(move(10, 10, at: 4.5)) == .ignore)
        #expect(filter.lastPassiveInput == 4.0)
        // Escape, our own events and the HUD aren't the user working.
        #expect(filter.handle(key(escape, at: 5.0)) == .ignore)
        #expect(filter.handle(move(900, 900, at: 6.0, synthetic: true)) == .ignore)
        #expect(filter.lastPassiveInput == 4.0)
        // Not passive: a takeover as ever, and not remembered.
        filter.passive = false
        #expect(filter.handle(move(400, 400, at: 7.0)) == .takeover)
        #expect(filter.lastPassiveInput == 4.0)
    }

    @Test func betweenALessonsStepsOnlyThePointerIsFree() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        filter.pointerFree = true
        #expect(filter.handle(move(300, 200, at: 1.0)) == .ignore, "moving on from the step just done")
        #expect(filter.lastPassiveInput == nil, "a move isn't remembered")
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 300, y: 200), time: 2.0)) == .takeover)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 300, y: 200), time: 3.0)) == .takeover)
        #expect(filter.handle(key(0, at: 4.0)) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 5.0)) == .takeover)
        #expect(filter.lastPassiveInput == nil)
        #expect(filter.handle(key(escape, at: 6.0)) == .ignore)
        #expect(filter.handle(key(escape, at: 6.2)) == .doubleEscape)
        // The user's turn lets everything through, whatever else is set.
        filter.passive = true
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 300, y: 200), time: 7.0)) == .ignore)
    }

    @Test func anActionIsBlindToInputAfterTheLookItWasDecidedOn() {
        let look = ContinuousClock.now
        #expect(!TakeoverMonitor.isBlind(to: nil, lastLook: look), "no input while passive")
        #expect(!TakeoverMonitor.isBlind(to: look - .milliseconds(200), lastLook: look), "the look saw it")
        #expect(TakeoverMonitor.isBlind(to: look + .milliseconds(200), lastLook: look))
        #expect(TakeoverMonitor.isBlind(to: look, lastLook: nil), "no look at all")
    }

    @Test func passiveKeysStillBreakAnEscapePair() {
        var filter = TakeoverFilter()
        filter.passive = true
        #expect(filter.handle(key(escape, at: 1.0)) == .ignore)
        #expect(filter.handle(key(0, at: 1.1)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.2)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.3)) == .doubleEscape)
    }

    @Test func duringAReviewTravelToTheHUDIsTheUsersButActingElsewhereLeavesTheReview() {
        let hud = CGRect(x: 1000, y: 800, width: 400, height: 120)
        var filter = TakeoverFilter(excludedRects: [hud])
        filter.reset(anchor: CGPoint(x: 100, y: 100))
        filter.reviewing = true
        filter.passive = true // a teach flag left over never hides a review's rules
        #expect(filter.handle(move(600, 500)) == .ignore, "moving to the card")
        #expect(filter.handle(.init(kind: .flagsChanged, time: 0)) == .ignore, "a modifier alone")
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 1100, y: 850), time: 0)) == .ignore,
                "answering on the HUD")
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 1100, y: 850), time: 0)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 600, y: 500), time: 0)) == .leftReview)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 600, y: 500), time: 0)) == .leftReview)
        #expect(filter.handle(key(48, at: 1.0)) == .leftReview, "Cmd-Tab's Tab")
        #expect(filter.handle(key(escape, at: 2.0)) == .ignore)
        #expect(filter.handle(key(escape, at: 2.2)) == .doubleEscape)

        // Answered: back to watching, measured from where the pointer is now.
        filter.reviewing = false
        filter.passive = false
        #expect(filter.handle(move(601, 501)) == .ignore)
        #expect(filter.handle(move(640, 500)) == .takeover)
    }

    @Test func pointerGraceLetsTheUserMoveBackButNotClickOrType() {
        var filter = TakeoverFilter()
        filter.reset(anchor: CGPoint(x: 1100, y: 850))
        let back = TakeoverFilter.Input(kind: .mouseMoved, location: CGPoint(x: 400, y: 300), time: 0, inPointerGrace: true)
        #expect(filter.handle(back) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 400, y: 300), time: 0, inPointerGrace: true))
                == .takeover)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 0, inPointerGrace: true)) == .takeover)
        // Once the grace is over, moving on from where the pointer came to rest is a takeover again.
        #expect(filter.handle(move(402, 301)) == .ignore)
        #expect(filter.handle(move(430, 300)) == .takeover)
    }

    @Test func theGraceCoversOneContinuousTripBackFromTheHUD() {
        var filter = TakeoverFilter()
        filter.reset(anchor: CGPoint(x: 700, y: 860))
        filter.startTrip()
        func graced(_ x: CGFloat, _ y: CGFloat, at time: Double) -> TakeoverFilter.Input {
            TakeoverFilter.Input(kind: .mouseMoved, location: CGPoint(x: x, y: y), time: time, inPointerGrace: true)
        }
        // The hand sweeps from the Resume button back to the work, one move every ~10 ms.
        #expect(filter.handle(graced(650, 780, at: 10.00)) == .ignore)
        #expect(filter.handle(graced(560, 640, at: 10.01)) == .ignore)
        #expect(filter.handle(graced(480, 520, at: 10.03)) == .ignore)
        // The pointer rests, then moves again while the grace still runs: a new gesture, so a takeover.
        #expect(filter.handle(graced(520, 520, at: 10.40)) == .takeover)
        #expect(filter.handle(graced(560, 520, at: 10.41)) == .takeover, "the trip stays over")
        // A new grace (the next Approve) starts a new trip.
        filter.startTrip()
        #expect(filter.handle(graced(300, 300, at: 12.00)) == .ignore)
    }

    @Test func movesOverTheHUDDontStartTheTripClock() {
        var filter = TakeoverFilter()
        filter.reset(anchor: CGPoint(x: 700, y: 860))
        filter.startTrip()
        let onHUD = TakeoverFilter.Input(kind: .mouseMoved, location: CGPoint(x: 705, y: 862), time: 5.0, isExcluded: true,
                                         inPointerGrace: true)
        #expect(filter.handle(onHUD) == .ignore)
        // Leaving the HUD a moment later is still the trip back.
        let off = TakeoverFilter.Input(kind: .mouseMoved, location: CGPoint(x: 600, y: 700), time: 5.5, inPointerGrace: true)
        #expect(filter.handle(off) == .ignore)
    }

    @Test func eventMaskCoversTheEvents() {
        for type in [CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown, .flagsChanged] {
            #expect(TakeoverMonitor.eventMask & (CGEventMask(1) << CGEventMask(type.rawValue)) != 0)
        }
        #expect(TakeoverMonitor.eventMask & (CGEventMask(1) << CGEventMask(CGEventType.keyUp.rawValue)) == 0)
    }

    @Test func everyInputOfTheUsersIsTimedOverTheHUDToo() {
        // What auto-resume waits on: input that isn't a takeover counts as well (moves over the HUD), Superdive's own and
        // jitter don't.
        var filter = TakeoverFilter()
        filter.reset(anchor: CGPoint(x: 100, y: 100))
        #expect(filter.lastUserInput == nil)
        #expect(filter.handle(move(102, 101, at: 1)) == .ignore)
        #expect(filter.lastUserInput == nil, "jitter")
        #expect(filter.handle(move(400, 300, at: 2, synthetic: true)) == .ignore)
        #expect(filter.lastUserInput == nil, "Superdive's own move")
        let overHUD = TakeoverFilter.Input(kind: .mouseMoved, location: CGPoint(x: 420, y: 310), time: 3, isExcluded: true)
        #expect(filter.handle(overHUD) == .ignore, "over the HUD: no takeover")
        #expect(filter.lastUserInput == 3, "but the user's input")
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 420, y: 310), time: 4, isExcluded: true)) == .ignore)
        #expect(filter.lastUserInput == 4)
        #expect(filter.handle(key(escape, at: 5)) == .ignore, "one Escape is no takeover")
        #expect(filter.lastUserInput == 5)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 6, isSynthetic: true)) == .ignore)
        #expect(filter.lastUserInput == 5)
        #expect(filter.handle(move(600, 300, at: 7)) == .takeover)
        #expect(filter.lastUserInput == 7)
    }

    @Test func typingInHUDDoesNotTriggerTakeoverWhileDoubleEscapeAndOutsideMouseStillDo() {
        let hud = CGRect(x: 500, y: 20, width: 400, height: 120)
        var filter = TakeoverFilter(excludedRects: [hud])
        filter.reset(anchor: CGPoint(x: 600, y: 60))
        filter.hudFocused = true

        // Typing letters, Return, and modifiers in the HUD must not trigger takeover.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.0, flags: [.maskShift])) == .ignore)
        #expect(filter.handle(key(0, at: 1.1)) == .ignore, "letter key in HUD")
        #expect(filter.handle(key(36, at: 1.2)) == .ignore, "Return in HUD")
        #expect(filter.lastUserInput == 1.2, "still timed as user input for AutoResume")

        // Mouse over HUD stays ignored; mouse outside HUD still triggers takeover.
        #expect(filter.handle(move(620, 60, at: 1.3)) == .ignore)
        #expect(filter.handle(move(100, 300, at: 1.4)) == .takeover)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 100, y: 300), time: 1.5)) == .takeover)

        // Double-Escape still stops immediately even while HUD holds focus.
        #expect(filter.handle(key(escape, at: 2.0)) == .ignore)
        #expect(filter.handle(key(escape, at: 2.3)) == .doubleEscape)

        // A waiting review card takes precedence over hudFocused.
        filter.reviewing = true
        #expect(filter.handle(key(48, at: 3.0)) == .leftReview)
    }

    @Test func ignoredTypeShortcutDoesNotTriggerTakeoverWhileOtherKeysStillDo() {
        var filter = TakeoverFilter()
        filter.ignoredShortcut = .init(keyCode: 49, modifiers: [.maskAlternate, .maskShift]) // ⌥⇧Space

        // Holding ⌥ then ⌥⇧ then pressing Space opens the HUD without triggering takeover.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.0, flags: [.maskAlternate])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.05, flags: [.maskAlternate, .maskShift])) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 49, isRepeat: false), time: 1.1,
                                    flags: [.maskAlternate, .maskShift])) == .ignore)

        // Unrelated modifiers, bare Shift, empty flags, and non-matching keys still trigger takeover immediately.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.0, flags: [.maskCommand])) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.1, flags: [.maskShift])) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.2, flags: [])) == .takeover)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 49, isRepeat: false), time: 2.3, flags: [])) == .takeover)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 2.4,
                                    flags: [.maskAlternate, .maskShift])) == .takeover)
    }
}

@Suite struct TakeoverMonitorBrakeTests {
    private func moved(to point: CGPoint) -> CGEvent {
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)!
    }

    @Test func aTakeoverEngagesTheBrakeBeforeItsCallbackRuns() {
        let monitor = TakeoverMonitor()
        let brake = ActionBrake()
        monitor.brake = brake
        let engagedAtCallback = Mutex<[Bool]>([])
        monitor.onTakeover = { engagedAtCallback.withLock { $0.append(brake.isEngaged) } }
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 100, y: 100)))
        #expect(!brake.isEngaged, "the first move only sets where the pointer is")
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 300, y: 250)))
        #expect(brake.isEngaged)
        #expect(engagedAtCallback.withLock { $0 } == [true], "engaged on the tap's thread, before any hop")
        #expect(monitor.userInputAt != nil)
    }

    @Test func inputThatIsNoTakeoverLeavesTheBrakeAlone() {
        let monitor = TakeoverMonitor()
        let brake = ActionBrake()
        monitor.brake = brake
        monitor.reviewing = true
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 100, y: 100)))
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 300, y: 250)))
        #expect(!brake.isEngaged, "travel to the review card")
        monitor.escapeOnly = true
        monitor.reviewing = false
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 600, y: 500)))
        #expect(!brake.isEngaged, "no task: nothing to brake")
    }
}
