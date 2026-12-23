import CoreGraphics
import SuperdiveCore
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
        #expect(filter.jitter == 8)
        filter.reset(anchor: CGPoint(x: 100, y: 100))
        #expect(filter.handle(move(102, 101)) == .ignore)
        #expect(filter.handle(move(105, 104)) == .ignore)
        #expect(filter.handle(move(108, 100)) == .ignore, "exactly 8 pt is still jitter")
        #expect(filter.handle(move(108.1, 100)) == .hold, "a real move: Superdive lets go of the pointer at once")

        // Custom jitter remains configurable.
        var tight = TakeoverFilter(jitter: 3)
        tight.reset(anchor: CGPoint(x: 100, y: 100))
        #expect(tight.handle(move(103, 100)) == .ignore)
        #expect(tight.handle(move(103.1, 100)) == .hold)
    }

    @Test func slowDriftAddsUp() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        #expect(filter.handle(move(3, 0, at: 1.00)) == .ignore)
        #expect(filter.handle(move(6, 0, at: 1.02)) == .ignore)
        #expect(filter.handle(move(8, 0, at: 1.04)) == .ignore)
        #expect(filter.handle(move(9, 0, at: 1.06)) == .hold, "held from the same move that paused before")
        // It goes on, slowly: a hand steering, not a bump.
        var decision = TakeoverFilter.Decision.hold
        var time = 1.06
        while decision == .hold, time < 3 {
            time += 0.02
            decision = filter.handle(move(9 + 60 * (time - 1.06), 0, at: time))
        }
        #expect(decision == .takeover)
        #expect(time < 1.65)
        #expect(filter.lastCause == .moved)
    }

    @Test func withNothingToHoldEveryRealMoveIsATakeover() {
        // Paused already, or no brake to hold with (`TakeoverMonitor`): the rule from before nudges were told apart.
        var filter = TakeoverFilter()
        filter.holdsNudges = false
        filter.reset(anchor: CGPoint(x: 100, y: 100))
        #expect(filter.handle(move(108, 100)) == .ignore)
        #expect(filter.handle(move(108.1, 100)) == .takeover)
        filter.reset(anchor: .zero)
        #expect(filter.handle(move(3, 0, at: 1.00)) == .ignore)
        #expect(filter.handle(move(8, 0, at: 1.04)) == .ignore)
        #expect(filter.handle(move(9, 0, at: 1.06)) == .takeover, "slow drift adds up")
    }

    @Test func firstMoveWithoutAnchorOnlySetsIt() {
        var filter = TakeoverFilter()
        #expect(filter.handle(move(500, 500)) == .ignore)
        #expect(filter.handle(move(510, 500)) == .hold)
        #expect(filter.handle(move(700, 500)) == .takeover)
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
        #expect(filter.handle(move(820, 400)) == .hold)
        #expect(filter.handle(move(940, 400)) == .takeover)
    }

    @Test func syntheticDragsAreIgnoredAndMoveTheAnchor() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        #expect(filter.handle(.init(kind: .mouseDragged, location: CGPoint(x: 800, y: 400), time: 0, isSynthetic: true))
                == .ignore)
        // The user's hand barely moved relative to where our drag left the pointer.
        #expect(filter.handle(move(801, 401)) == .ignore)
        #expect(filter.handle(move(820, 400)) == .hold)
        #expect(filter.handle(move(940, 400)) == .takeover)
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
        #expect(filter.handle(.init(kind: .flagsChanged, time: 0, flags: [.maskCommand])) == .takeover)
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
        #expect(filter.handle(move(620, 801)) == .hold)
        #expect(filter.handle(move(740, 801)) == .takeover)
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
        #expect(filter.handle(move(420, 300)) == .hold)
        #expect(filter.handle(move(540, 300)) == .takeover)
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

    @Test func onlyClicksScrollsDragsAndKeysCountAsActing() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        _ = filter.handle(.init(kind: .mouseMoved, location: CGPoint(x: 90, y: 90), time: 1))
        _ = filter.handle(.init(kind: .flagsChanged, time: 2, flags: .maskAlternate))
        #expect(filter.lastUserInput == 2 && filter.lastUserAct == nil)
        for (time, kind) in [(3.0, TakeoverFilter.Kind.mouseDown), (4, .scroll), (5, .mouseDragged), (6, .keyDown(keyCode: 0, isRepeat: false))] {
            _ = filter.handle(.init(kind: kind, location: CGPoint(x: 90, y: 90), time: time))
            #expect(filter.lastUserAct == time && filter.lastUserInput == time)
        }
        _ = filter.handle(.init(kind: .mouseDown, time: 7, isSynthetic: true))
        #expect(filter.lastUserAct == 6, "Superdive's own click isn't the user's")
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
        #expect(filter.handle(.init(kind: .flagsChanged, time: 5.0, flags: [.maskCommand])) == .takeover)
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
        // Superdive's own shortcuts are no step away from it (Talk is how it is answered by voice); any other key is.
        filter.ignoredShortcuts = [.init(keyCode: 49, modifiers: [.maskAlternate])]
        #expect(filter.handle(.init(kind: .flagsChanged, time: 3.0, flags: [.maskAlternate])) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 49, isRepeat: false), time: 3.1, flags: [.maskAlternate])) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 49, isRepeat: true), time: 3.6, flags: [.maskAlternate])) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 49, isRepeat: false), time: 3.7)) == .leftReview, "a plain Space")

        // Answered: back to watching, measured from where the pointer is now.
        filter.reviewing = false
        filter.passive = false
        #expect(filter.handle(move(601, 501)) == .ignore)
        #expect(filter.handle(move(640, 500)) == .hold)
        #expect(filter.handle(move(740, 500)) == .takeover)
    }

    /// Audit item 0: a card that counts down stops doing so at the user's first touch of the mouse, and waits for a click.
    @Test func movingTheMouseStopsACountdownOnceAndNeverPausesOrAnswers() {
        func counting() -> TakeoverFilter {
            var filter = TakeoverFilter(excludedRects: [CGRect(x: 1000, y: 800, width: 400, height: 120)])
            filter.reset(anchor: CGPoint(x: 100, y: 100))
            filter.reviewing = true
            filter.countingDown = true
            return filter
        }
        var filter = counting()
        #expect(filter.handle(move(104, 103, at: 1)) == .ignore, "a bumped desk")
        #expect(filter.handle(move(300, 250, at: 1.1, synthetic: true)) == .ignore, "Superdive's own pointer")
        #expect(filter.handle(move(303, 252, at: 1.5)) == .ignore)
        #expect(filter.countingDown)
        #expect(filter.handle(move(330, 270, at: 1.6)) == .stoppedCountdown)
        #expect(!filter.countingDown)
        #expect(filter.handle(move(700, 600, at: 1.7)) == .ignore, "once: the way to the card is the user's")
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 1100, y: 850), time: 2)) == .ignore,
                "the answer on the card")
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 600, y: 500), time: 3)) == .leftReview)

        // Clicking or scrolling on the HUD without a move first (the pointer rested there) stops it too.
        filter = counting()
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 1100, y: 850), time: 1)) == .stoppedCountdown)
        filter = counting()
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 1100, y: 850), time: 1)) == .stoppedCountdown)

        // Everything else is as in any review: elsewhere leaves it, Escape twice stops the task.
        filter = counting()
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 600, y: 500), time: 1)) == .leftReview)
        filter = counting()
        #expect(filter.handle(key(48, at: 1)) == .leftReview)
        filter = counting()
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.1)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.3)) == .doubleEscape)

        // Only a review counts down: a flag left over changes nothing.
        filter = counting()
        filter.reviewing = false
        #expect(filter.handle(move(330, 270, at: 1)) == .takeover)
    }

    @Test func pointerGraceLetsTheUserMoveBackButNotClickOrType() {
        var filter = TakeoverFilter()
        filter.reset(anchor: CGPoint(x: 1100, y: 850))
        let back = TakeoverFilter.Input(kind: .mouseMoved, location: CGPoint(x: 400, y: 300), time: 0, inPointerGrace: true)
        #expect(filter.handle(back) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 400, y: 300), time: 0, inPointerGrace: true))
                == .takeover)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 0, inPointerGrace: true)) == .takeover)
        // Once the grace is over, moving on from where the pointer came to rest is the user's hand again.
        #expect(filter.handle(move(402, 301)) == .ignore)
        #expect(filter.handle(move(430, 300)) == .hold)
        #expect(filter.handle(move(540, 300)) == .takeover)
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
        // The pointer rests, then moves again while the grace still runs: a new gesture, read as any other.
        #expect(filter.handle(graced(520, 520, at: 10.40)) == .hold)
        #expect(filter.handle(graced(610, 520, at: 10.41)) == .takeover, "the trip stays over")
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

        // A nudge isn't one: an Escape pressed with it still counts.
        #expect(filter.handle(key(escape, at: 2.5)) == .ignore)
        #expect(filter.handle(move(112, 300, at: 2.55)) == .hold)
        #expect(filter.handle(key(escape, at: 2.7)) == .doubleEscape)

        // A review card that waits until they have finished typing isn't left by it, only by going elsewhere.
        filter.reviewing = true
        #expect(filter.handle(key(48, at: 3.0)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 100, y: 300), time: 3.1)) == .leftReview)
        filter.hudFocused = false
        #expect(filter.handle(key(48, at: 3.2)) == .leftReview)
    }

    @Test func ignoredTypeShortcutDoesNotTriggerTakeoverWhileOtherKeysStillDo() {
        var filter = TakeoverFilter()
        filter.ignoredShortcut = .init(keyCode: 49, modifiers: [.maskAlternate, .maskShift]) // ⌥⇧Space

        // Holding ⌥ then ⌥⇧ then pressing Space opens the HUD without triggering takeover.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.0, flags: [.maskAlternate])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.05, flags: [.maskAlternate, .maskShift])) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 49, isRepeat: false), time: 1.1,
                                    flags: [.maskAlternate, .maskShift])) == .ignore)

        // Unrelated modifiers and non-matching keys still trigger takeover immediately; releasing a modifier key (empty
        // flags) does not, nor does its Shift going down first.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.0, flags: [.maskCommand])) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.1, flags: [.maskShift])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.2, flags: [])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.25, flags: [.maskShift, .maskControl])) == .takeover)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 49, isRepeat: false), time: 2.3, flags: [])) == .takeover)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 2.4,
                                    flags: [.maskAlternate, .maskShift])) == .takeover)
    }

    private func chord(_ code: Int64, _ flags: CGEventFlags, repeats: Bool = false, at time: Double) -> TakeoverFilter.Input {
        .init(kind: .keyDown(keyCode: code, isRepeat: repeats), time: time, frontPID: 42, flags: flags)
    }

    /// Holding Talk until a sentence is in, and a little longer: its key repeats all the while, also once the card it
    /// answered is gone, and after ⌥ was let go before Space.
    @Test func aHeldShortcutNeverTakesOverHoweverLongItRepeats() {
        for scope in [TakeoverScope.foreground, .background(targetPID: 42)] {
            var filter = TakeoverFilter(scope: scope)
            filter.ignoredShortcuts = [.init(keyCode: 49, modifiers: [.maskAlternate])]
            filter.reviewing = true
            #expect(filter.handle(chord(49, [.maskAlternate], at: 1)) == .ignore)
            #expect(filter.handle(chord(49, [.maskAlternate], repeats: true, at: 1.5)) == .ignore)
            filter.reviewing = false // answered
            #expect(filter.handle(chord(49, [.maskAlternate], repeats: true, at: 1.6)) == .ignore)
            #expect(filter.handle(.init(kind: .flagsChanged, time: 1.65, frontPID: 42)) == .ignore)
            #expect(filter.handle(chord(49, [], repeats: true, at: 1.7)) == .ignore)
            // Any other key, a plain Space pressed anew and its repeats are the user's.
            #expect(filter.handle(chord(0, [], at: 2)) == .takeover)
            #expect(filter.handle(chord(49, [], repeats: true, at: 2.1)) == .takeover)
            #expect(filter.handle(chord(49, [], at: 2.2)) == .takeover)
        }
    }

    /// A card that counts down: Talk is how it is answered, and the talking holds the countdown. Type and Dictate are for
    /// something else, and nothing goes ahead by itself after them.
    @Test func typeOrDictateStopsACountdownAndNeverLeavesTheCard() {
        let talk = TakeoverFilter.ShortcutMatch(keyCode: 49, modifiers: [.maskAlternate])
        let dictate = TakeoverFilter.ShortcutMatch(keyCode: 2, modifiers: [.maskAlternate])
        var filter = TakeoverFilter()
        filter.ignoredShortcuts = [talk, dictate]
        filter.answerShortcut = talk
        filter.reviewing = true
        filter.countingDown = true
        #expect(filter.handle(chord(49, [.maskAlternate], at: 1)) == .ignore)
        #expect(filter.countingDown)
        #expect(filter.handle(chord(2, [.maskAlternate], at: 2)) == .stoppedCountdown)
        #expect(filter.handle(chord(2, [.maskAlternate], repeats: true, at: 2.5)) == .ignore)
        // Cards aren't answered by voice: Talk is for something else too.
        filter.answerShortcut = nil
        filter.countingDown = true
        #expect(filter.handle(chord(49, [.maskAlternate], at: 3)) == .stoppedCountdown)
        #expect(filter.handle(chord(0, [], at: 4)) == .leftReview)
    }

    /// A shortcut on the Escape key pressed twice is that shortcut twice, not a stop.
    @Test func escapeWithModifiersCanBeAShortcut() {
        var filter = TakeoverFilter()
        filter.ignoredShortcuts = [.init(keyCode: 53, modifiers: [.maskAlternate])]
        #expect(filter.handle(chord(53, [.maskAlternate], at: 1)) == .ignore)
        #expect(filter.handle(chord(53, [.maskAlternate], at: 1.3)) == .ignore)
        #expect(filter.handle(chord(53, [], at: 2)) == .ignore)
        #expect(filter.handle(chord(53, [], at: 2.3)) == .doubleEscape)
    }

    @Test func theMonitorKnowsWhenTheUserDidSomethingElsewhereAlsoWhilePaused() throws {
        let monitor = TakeoverMonitor()
        let brake = ActionBrake()
        monitor.brake = brake
        monitor.ignoredShortcuts = [.init(keyCode: 49, modifiers: [.maskAlternate])]
        monitor.isExcluded = { $0.x < 100 }
        brake.engage() // paused already
        let start = ContinuousClock.now
        func press(_ code: CGKeyCode, _ flags: CGEventFlags, at offset: Double) throws {
            let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            event.flags = flags
            monitor.handle(type: .keyDown, event: event, now: start + .seconds(offset))
        }
        func mouse(_ type: CGEventType, x: CGFloat, at offset: Double) throws {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: x, y: 50),
                                             mouseButton: .left))
            monitor.handle(type: type, event: event, now: start + .seconds(offset))
        }
        try press(49, [.maskAlternate], at: 1)
        try mouse(.leftMouseDown, x: 50, at: 2) // on the HUD
        try mouse(.mouseMoved, x: 700, at: 3)
        #expect(monitor.actedElsewhereAt == nil, "Talk, a click on the HUD and moving the mouse are nothing of the kind")
        try mouse(.leftMouseDown, x: 700, at: 4)
        #expect(monitor.actedElsewhereAt == start + .seconds(4))
        try press(0, [], at: 5)
        #expect(monitor.actedElsewhereAt == start + .seconds(5))
    }

    @Test func modifierKeyUpCapsLockAndFnDoNotTriggerTakeover() {
        var filter = TakeoverFilter()
        // Pressing a modifier DOWN takes over; releasing it does not.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.0, flags: [.maskCommand])) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.1, flags: [.maskCommand, .maskShift])) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.2, flags: [.maskCommand])) == .ignore, "Shift key-up")
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.3, flags: [])) == .ignore, "Command key-up")

        // Caps Lock and Fn alone never trigger takeover.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.0, flags: [.maskAlphaShift])) == .ignore, "Caps Lock down")
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.1, flags: [])) == .ignore, "Caps Lock up")
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.2, flags: [.maskSecondaryFn])) == .ignore, "Fn down")
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.3, flags: [])) == .ignore, "Fn up")

        // Releasing modifiers that were already held when the filter reset never takes over.
        filter.reset(anchor: .zero, modifiers: [.maskCommand, .maskShift])
        #expect(filter.handle(.init(kind: .flagsChanged, time: 3.0, flags: [.maskCommand])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 3.1, flags: [])) == .ignore)

        // Pressing a fresh modifier afterward still takes over immediately.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 3.2, flags: [.maskControl])) == .takeover)
    }

    @Test func multipleIgnoredShortcutsAndConvenienceAlias() {
        let typeShortcut = TakeoverFilter.ShortcutMatch(keyCode: 49, modifiers: [.maskAlternate, .maskShift]) // ⌥⇧Space
        let talkShortcut = TakeoverFilter.ShortcutMatch(keyCode: 9, modifiers: [.maskCommand, .maskShift]) // ⌘⇧V
        var filter = TakeoverFilter()
        filter.ignoredShortcuts = [typeShortcut, talkShortcut]
        #expect(filter.ignoredShortcut == typeShortcut)

        // First shortcut (press + keyDown + modifier key-up).
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.0, flags: [.maskAlternate])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.05, flags: [.maskAlternate, .maskShift])) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 49, isRepeat: false), time: 1.1,
                                    flags: [.maskAlternate, .maskShift])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.15, flags: [.maskAlternate])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.2, flags: [])) == .ignore)

        // Second shortcut (press + keyDown + modifier key-up).
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.0, flags: [.maskCommand])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.05, flags: [.maskCommand, .maskShift])) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 9, isRepeat: false), time: 2.1,
                                    flags: [.maskCommand, .maskShift])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.15, flags: [.maskCommand])) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.2, flags: [])) == .ignore)

        // Unrelated modifier or non-matching key still takes over.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 3.0, flags: [.maskControl])) == .takeover)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 3.1,
                                    flags: [.maskCommand, .maskShift])) == .takeover)

        // Convenience alias updates and clears `ignoredShortcuts`.
        filter.ignoredShortcut = talkShortcut
        #expect(filter.ignoredShortcuts == [talkShortcut])
        filter.ignoredShortcut = nil
        #expect(filter.ignoredShortcuts.isEmpty)
    }

    @Test func syntheticPointerCoalescingGraceAbsorbsMicroJitterWithoutMissingRealInput() {
        var filter = TakeoverFilter()
        filter.reset(anchor: CGPoint(x: 100, y: 100))
        let t0 = ContinuousClock.now
        filter.noteSyntheticPointer(at: CGPoint(x: 500, y: 500), at: t0)

        // Tiny resting jitter at the old anchor before the synthetic move lands stays ignored (anchor not clobbered).
        #expect(filter.handle(move(102, 100, at: 1.0), now: t0 + .milliseconds(1)) == .ignore)

        // WindowServer-coalesced untagged mouseMoved within 40 ms and 3 pt of the synthetic target is absorbed.
        #expect(filter.handle(move(502, 501, at: 1.015), now: t0 + .milliseconds(15)) == .ignore)
        #expect(filter.anchor == CGPoint(x: 502, y: 501))
        #expect(filter.lastUserInput == nil, "coalesced synthetic jitter does not count as user input")

        // A real move afterward is the user's hand.
        #expect(filter.handle(move(520, 501, at: 1.03), now: t0 + .milliseconds(30)) == .hold)
        #expect(filter.handle(move(640, 501, at: 1.04), now: t0 + .milliseconds(40)) == .takeover)

        // Beyond 3 pt radius -> not absorbed.
        var radiusFilter = TakeoverFilter()
        radiusFilter.reset(anchor: CGPoint(x: 100, y: 100))
        radiusFilter.noteSyntheticPointer(at: CGPoint(x: 500, y: 500), at: t0)
        #expect(radiusFilter.handle(move(504, 500, at: 1.01), now: t0 + .milliseconds(10)) == .takeover)

        // Beyond 40 ms window -> not absorbed.
        var expiredFilter = TakeoverFilter()
        expiredFilter.reset(anchor: CGPoint(x: 100, y: 100))
        expiredFilter.noteSyntheticPointer(at: CGPoint(x: 500, y: 500), at: t0)
        #expect(expiredFilter.handle(move(501, 500, at: 1.041), now: t0 + .milliseconds(41)) == .takeover)

        // Mouse down at the synthetic target is NEVER absorbed (user clicking still takes over immediately).
        var clickFilter = TakeoverFilter()
        clickFilter.reset(anchor: CGPoint(x: 100, y: 100))
        clickFilter.noteSyntheticPointer(at: CGPoint(x: 500, y: 500), at: t0)
        #expect(clickFilter.handle(.init(kind: .mouseDown, location: CGPoint(x: 500, y: 500), time: 1.01),
                                   now: t0 + .milliseconds(10)) == .takeover)
    }

    @Test func idleAnchorDecayPreventsIsolatedVibrationsFromAccumulating() {
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)

        // Repeated 4 pt trackpad vibrations separated by >= 250 ms reset the anchor and never accumulate to takeover.
        #expect(filter.handle(move(4, 0, at: 1.00)) == .ignore)
        #expect(filter.handle(move(8, 0, at: 1.30)) == .ignore)
        #expect(filter.anchor == CGPoint(x: 8, y: 0))
        #expect(filter.handle(move(12, 0, at: 1.60)) == .ignore)
        #expect(filter.anchor == CGPoint(x: 12, y: 0))
        #expect(filter.handle(move(16, 0, at: 1.90)) == .ignore)
        #expect(filter.anchor == CGPoint(x: 16, y: 0))
        #expect(filter.lastUserInput == nil, "resting vibrations never bump lastUserInput")

        // A real move (> 8 pt from resting position) after an idle gap still stops Superdive on the first event.
        #expect(filter.handle(move(30, 0, at: 2.30)) == .hold)
        #expect(filter.lastUserInput == 2.30)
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

    @Test func theFirstMoveDuringACountdownCallsBackOnceAndBrakesNothing() {
        let monitor = TakeoverMonitor()
        let brake = ActionBrake()
        monitor.brake = brake
        let calls = Mutex<[String]>([])
        monitor.onStoppedCountdown = { calls.withLock { $0.append("stopped") } }
        monitor.onTakeover = { calls.withLock { $0.append("takeover") } }
        monitor.onLeftReview = { calls.withLock { $0.append("left") } }
        monitor.reviewing = true
        monitor.countingDown = true
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 100, y: 100)))
        #expect(monitor.countingDown)
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 300, y: 250)))
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 500, y: 400)))
        #expect(calls.withLock { $0 } == ["stopped"])
        #expect(!monitor.countingDown)
        #expect(!brake.isEngaged)
    }

    @Test func monitorAbsorbsSyntheticPointerJitterAndSupportsMultipleIgnoredShortcuts() {
        let monitor = TakeoverMonitor()
        let brake = ActionBrake()
        monitor.brake = brake
        let takeovers = Mutex(0)
        monitor.onTakeover = { takeovers.withLock { $0 += 1 } }

        let t0 = ContinuousClock.now
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 100, y: 100)), now: t0)
        monitor.noteSyntheticPointer(at: CGPoint(x: 500, y: 500), at: t0 + .milliseconds(5))
        // Coalesced untagged mouseMoved within 40 ms & 3 pt does not fire takeover or engage brake.
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 501, y: 502)), now: t0 + .milliseconds(20))
        #expect(!brake.isEngaged)
        #expect(takeovers.withLock { $0 } == 0)
        #expect(monitor.userInputAt == nil)

        // Multiple ignored shortcuts exposed cleanly on TakeoverMonitor.
        let s1 = TakeoverFilter.ShortcutMatch(keyCode: 49, modifiers: [.maskAlternate, .maskShift])
        let s2 = TakeoverFilter.ShortcutMatch(keyCode: 9, modifiers: [.maskCommand, .maskShift])
        monitor.ignoredShortcuts = [s1, s2]
        #expect(monitor.ignoredShortcuts == [s1, s2])
        #expect(monitor.ignoredShortcut == s1)
    }
}

@Suite struct BackgroundTakeoverFilterTests {
    private let targetPID: Int32 = 500
    private let userPID: Int32 = 200
    private let otherPID: Int32 = 300
    private let escape = Int64(KeyCodes.escape)

    private func backgroundFilter(excludedRects: [CGRect] = []) -> TakeoverFilter {
        TakeoverFilter(excludedRects: excludedRects, scope: .background(targetPID: targetPID, targetWindowID: 1001))
    }

    @Test func scopeMapsFromVenue() {
        #expect(TakeoverScope(venue: .foreground) == .foreground)
        #expect(TakeoverScope.foreground.targetPID == nil)
        let target = TargetWindow(app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 4242),
                                  windowID: 777)
        let scope = TakeoverScope(venue: .background(target))
        #expect(scope == .background(targetPID: 4242, targetWindowID: 777))
        #expect(scope.targetPID == 4242)
    }

    @Test func continuousMouseMovesNeverPauseInBackgroundMode() {
        var filter = backgroundFilter()
        filter.reset(anchor: .zero)
        for step in 1...30 {
            let x = CGFloat(step * 45)
            let y = CGFloat(step * 25)
            let decision = filter.handle(.init(kind: .mouseMoved, location: CGPoint(x: x, y: y),
                                               time: Double(step) * 0.05, windowPID: targetPID, frontPID: userPID))
            #expect(decision == .ignore)
        }
        // Dragging in the user's app across the screen also never pauses.
        #expect(filter.handle(.init(kind: .mouseDragged, location: CGPoint(x: 1350, y: 750), time: 2.0,
                                    windowPID: targetPID, frontPID: userPID)) == .ignore)
        // Switching back to foreground keeps the anchor where the pointer actually is, so jitter doesn't pause.
        filter.scope = .foreground
        #expect(filter.handle(.init(kind: .mouseMoved, location: CGPoint(x: 1351, y: 751), time: 2.1)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseMoved, location: CGPoint(x: 1380, y: 750), time: 2.2)) == .hold)
        #expect(filter.handle(.init(kind: .mouseMoved, location: CGPoint(x: 1500, y: 750), time: 2.21)) == .takeover)
    }

    @Test func clicksAndScrollsInUsersAppNeverPause() {
        var filter = backgroundFilter()
        let point = CGPoint(x: 400, y: 300)
        #expect(filter.handle(.init(kind: .mouseDown, location: point, time: 1.0, windowPID: userPID, frontPID: userPID))
                == .ignore)
        #expect(filter.handle(.init(kind: .scroll, location: point, time: 1.1, windowPID: userPID, frontPID: userPID))
                == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: point, time: 1.2, windowPID: otherPID, frontPID: userPID))
                == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: point, time: 1.3, windowPID: nil, frontPID: userPID))
                == .ignore, "clicking the desktop pauses nothing")
        #expect(filter.handle(.init(kind: .scroll, location: point, time: 1.4, windowPID: nil, frontPID: userPID))
                == .ignore)
    }

    @Test func clickOrScrollOnTargetWindowPausesWithinOneEvent() {
        var filter = backgroundFilter()
        let targetPoint = CGPoint(x: 900, y: 400)
        #expect(filter.handle(.init(kind: .mouseDown, location: targetPoint, time: 1.0, windowPID: targetPID,
                                    frontPID: userPID)) == .takeover)
        #expect(filter.handle(.init(kind: .scroll, location: targetPoint, time: 1.1, windowPID: targetPID,
                                    frontPID: userPID)) == .takeover)
        // Works with nil targetWindowID too (any window or sheet owned by targetPID).
        filter.scope = .background(targetPID: targetPID, targetWindowID: nil)
        #expect(filter.handle(.init(kind: .mouseDown, location: targetPoint, time: 1.2, windowPID: targetPID,
                                    frontPID: userPID)) == .takeover)
    }

    @Test func keysAndModifiersPauseOnlyWhenTargetIsFrontmost() {
        var filter = backgroundFilter()
        // Typing and holding modifiers in the user's own app never pauses.
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 1.0, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 36, isRepeat: false), time: 1.1, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.2, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 1.3, frontPID: nil)) == .ignore)
        // Keys and modifiers while the target app is frontmost pause immediately; modifier key-up does not.
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 2.0, frontPID: targetPID)) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.1, frontPID: targetPID, flags: [.maskCommand])) == .takeover)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 2.2, frontPID: targetPID, flags: [])) == .ignore)
    }

    @Test func activatingTargetAppPausesImmediately() {
        var filter = backgroundFilter()
        #expect(filter.handle(.init(kind: .appActivated(pid: userPID), time: 1.0, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .appActivated(pid: otherPID), time: 1.1, frontPID: otherPID)) == .ignore)
        #expect(filter.handle(.init(kind: .appActivated(pid: targetPID), time: 1.2, frontPID: targetPID)) == .takeover)

        // Foreground mode stays unchanged: activating an app (e.g. Pilot opening an app) never pauses.
        var foreground = TakeoverFilter()
        #expect(foreground.handle(.init(kind: .appActivated(pid: targetPID), time: 2.0, frontPID: targetPID)) == .ignore)
        #expect(foreground.lastUserInput == nil)
    }

    @Test func doubleEscapeStopsOnlyWhenTargetFrontmostOrHUDFocused() {
        var filter = backgroundFilter()
        // Pressing Escape repeatedly in the user's own Vim / IDE / browser never aborts the background task.
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 1.0,
                                    frontPID: userPID, hudFocused: false)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 1.2,
                                    frontPID: userPID, hudFocused: false)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 1.3,
                                    frontPID: userPID, hudFocused: false)) == .ignore)

        // When the target app is frontmost, Escape twice within 1 s stops (first alone only arms).
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 2.0,
                                    frontPID: targetPID, hudFocused: false)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 2.4,
                                    frontPID: targetPID, hudFocused: false)) == .doubleEscape)

        // When the Superdive HUD has focus (even while the user's app is frontmost), Escape twice stops.
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 3.0,
                                    frontPID: userPID, hudFocused: true)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: true), time: 3.1,
                                    frontPID: userPID, hudFocused: true)) == .ignore, "autorepeat doesn't stop")
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 3.2,
                                    isSynthetic: true, frontPID: userPID, hudFocused: true)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 3.5,
                                    frontPID: userPID, hudFocused: true)) == .doubleEscape)

        // Typing a letter in the focused HUD disarms a pending first Escape without taking over.
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 4.0,
                                    frontPID: userPID, hudFocused: true)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 4.1,
                                    frontPID: userPID, hudFocused: true)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 4.2,
                                    frontPID: userPID, hudFocused: true)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 4.4,
                                    frontPID: userPID, hudFocused: true)) == .doubleEscape)

        // An out-of-scope Escape in the user's app disarms any earlier HUD Escape so pairs never bridge across apps.
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 5.0,
                                    frontPID: userPID, hudFocused: true)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 5.2,
                                    frontPID: userPID, hudFocused: false)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 5.4,
                                    frontPID: userPID, hudFocused: true)) == .ignore)
    }

    /// A coding agent's task: the user didn't put it behind their windows, and stops it from wherever they are.
    @Test func escapeTwiceStopsAnAgentsTaskFromAnyApp() {
        func press(_ filter: inout TakeoverFilter, _ key: Int64, at time: Double, repeats: Bool = false) -> TakeoverFilter.Decision {
            filter.handle(.init(kind: .keyDown(keyCode: key, isRepeat: repeats), time: time, frontPID: userPID))
        }
        var filter = backgroundFilter()
        filter.stopsAnywhere = true
        #expect(press(&filter, escape, at: 1.0) == .ignore, "the first alone is the app's")
        #expect(press(&filter, escape, at: 1.1, repeats: true) == .ignore, "held down isn't twice")
        #expect(press(&filter, escape, at: 1.4) == .doubleEscape)
        // Too far apart, or something done in between: Vim's own.
        #expect(press(&filter, escape, at: 3.0) == .ignore)
        #expect(press(&filter, escape, at: 4.5) == .ignore)
        #expect(press(&filter, 0, at: 4.6) == .ignore)
        #expect(press(&filter, escape, at: 4.7) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: .zero, time: 4.8, windowPID: userPID, frontPID: userPID)) == .ignore)
        #expect(press(&filter, escape, at: 4.9) == .ignore)
        #expect(press(&filter, escape, at: 5.0) == .doubleEscape)
        // Working in the user's app is still no takeover.
        #expect(press(&filter, 0, at: 6.0) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 6.1, frontPID: userPID, flags: [.maskCommand])) == .ignore)
        let monitor = TakeoverMonitor()
        #expect(!monitor.stopsAnywhere, "a task of the user's own leaves Escape to the app they are in")
        monitor.stopsAnywhere = true
        #expect(monitor.stopsAnywhere)
    }

    @Test func syntheticEventsAndHUDClicksStayIgnoredEvenOverTarget() {
        let hud = CGRect(x: 500, y: 20, width: 300, height: 80)
        var filter = backgroundFilter(excludedRects: [hud])
        // Clicks on the HUD never pause even if the target window sits directly behind the HUD.
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 600, y: 50), time: 1.0,
                                    windowPID: targetPID, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 100, y: 100), time: 1.1,
                                    isExcluded: true, windowPID: targetPID, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 100, y: 100), time: 1.2,
                                    isExcluded: true, windowPID: targetPID, frontPID: userPID)) == .ignore)
        // Tagged agent events never pause or stop.
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 900, y: 400), time: 1.3,
                                    isSynthetic: true, windowPID: targetPID, frontPID: targetPID)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 1.4,
                                    isSynthetic: true, frontPID: targetPID)) == .ignore)
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.5, isSynthetic: true, frontPID: targetPID)) == .ignore)
        #expect(filter.handle(.init(kind: .appActivated(pid: targetPID), time: 1.6, isSynthetic: true)) == .ignore)
    }

    @Test func reviewingInBackgroundOnlyLeavesOnTargetInput() {
        var filter = backgroundFilter()
        filter.reviewing = true
        // Working in the user's app leaves the background review intact.
        #expect(filter.handle(.init(kind: .mouseMoved, location: CGPoint(x: 200, y: 200), time: 1.0)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 200, y: 200), time: 1.1,
                                    windowPID: userPID, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 200, y: 200), time: 1.2,
                                    windowPID: userPID, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 1.3, frontPID: userPID)) == .ignore)
        #expect(filter.handle(.init(kind: .appActivated(pid: userPID), time: 1.4, frontPID: userPID)) == .ignore)
        // Input on the target leaves the review; a modifier alone does not.
        #expect(filter.handle(.init(kind: .flagsChanged, time: 1.5, frontPID: targetPID)) == .ignore)
        #expect(filter.handle(.init(kind: .mouseDown, location: CGPoint(x: 900, y: 400), time: 1.6,
                                    windowPID: targetPID, frontPID: userPID)) == .leftReview)
        #expect(filter.handle(.init(kind: .scroll, location: CGPoint(x: 900, y: 400), time: 1.7,
                                    windowPID: targetPID, frontPID: userPID)) == .leftReview)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: 0, isRepeat: false), time: 1.8, frontPID: targetPID))
                == .leftReview)
        #expect(filter.handle(.init(kind: .appActivated(pid: targetPID), time: 1.9, frontPID: targetPID)) == .leftReview)
        // Double-Escape still follows the background focus rule during review.
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 2.0,
                                    frontPID: userPID, hudFocused: false)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 2.2,
                                    frontPID: userPID, hudFocused: false)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 3.0,
                                    frontPID: userPID, hudFocused: true)) == .ignore)
        #expect(filter.handle(.init(kind: .keyDown(keyCode: escape, isRepeat: false), time: 3.2,
                                    frontPID: userPID, hudFocused: true)) == .doubleEscape)
    }
}

/// Counts `onScreenWindows()` reads so the 100 ms scroll cache can be verified deterministically.
private final class CountingWindowServer: WindowServerReads, @unchecked Sendable {
    let inner = FakeWindowServer()
    private let count = Mutex(0)

    var onScreenReads: Int { count.withLock { $0 } }

    func window(_ id: UInt32) -> WindowRecord? { inner.window(id) }
    func windows(above id: UInt32) -> [WindowRecord] { inner.windows(above: id) }
    func onScreenWindows() -> [WindowRecord] {
        count.withLock { $0 += 1 }
        return inner.onScreenWindows()
    }
    func screens() -> [CGRect] { inner.screens() }
    func frontmostPID() -> Int32? { inner.frontmostPID() }
    func isRunning(_ pid: Int32) -> Bool { inner.isRunning(pid) }
}

@Suite struct BackgroundTakeoverMonitorTests {
    private let ownPID: Int32 = 10
    private let userPID: Int32 = 200
    private let targetPID: Int32 = 500
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    private func mouse(_ type: CGEventType, at point: CGPoint, time: Double = 1.0, synthetic: Bool = false) -> CGEvent {
        let button: CGMouseButton = type == .rightMouseDown ? .right : .left
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)!
        event.timestamp = UInt64(time * 1e9)
        if synthetic { event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag) }
        return event
    }

    private func scroll(at point: CGPoint, time: Double = 1.0, synthetic: Bool = false) -> CGEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0)!
        event.location = point
        event.timestamp = UInt64(time * 1e9)
        if synthetic { event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag) }
        return event
    }

    private func key(_ code: Int64, time: Double, isRepeat: Bool = false, synthetic: Bool = false) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
        event.timestamp = UInt64(time * 1e9)
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        if synthetic { event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag) }
        return event
    }

    private func flagsChanged(time: Double, synthetic: Bool = false) -> CGEvent {
        let event = CGEvent(source: nil)!
        event.type = .flagsChanged
        event.timestamp = UInt64(time * 1e9)
        if synthetic { event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag) }
        return event
    }

    @Test func windowOwnerPIDSkipsOwnWindowsDockAndTransparentSystemLayers() {
        let overlay = WindowRecord(id: 1, pid: ownPID, layer: Int(CGWindowLevelForKey(.screenSaverWindow)),
                                   bounds: screen, ownerName: "Superdive")
        let hud = WindowRecord(id: 2, pid: ownPID, layer: Int(CGWindowLevelForKey(.floatingWindow)),
                               bounds: CGRect(x: 600, y: 20, width: 320, height: 64), ownerName: "Superdive")
        let cursor = WindowRecord(id: 3, pid: 1, layer: VisibleArea.cursorLayer,
                                  bounds: CGRect(x: 880, y: 380, width: 32, height: 32), ownerName: "Window Server")
        let dock = WindowRecord(id: 4, pid: 70, layer: TakeoverMonitor.dockLayer, bounds: screen, ownerName: "Dock")
        let notifCenter = WindowRecord(id: 5, pid: 71, layer: 25, bounds: screen, ownerName: "Notification Center")
        let invisible = WindowRecord(id: 6, pid: 72, layer: 0, bounds: screen, alpha: 0, ownerName: "Hidden")
        let userWindow = WindowRecord(id: 7, pid: userPID, layer: 0, bounds: CGRect(x: 0, y: 30, width: 800, height: 900),
                                      ownerName: "Safari")
        let targetSheet = WindowRecord(id: 8, pid: targetPID, layer: 3, bounds: CGRect(x: 850, y: 120, width: 220, height: 140),
                                       ownerName: "Calculator")
        let targetWindow = WindowRecord(id: 9, pid: targetPID, layer: 0, bounds: CGRect(x: 400, y: 30, width: 700, height: 900),
                                        ownerName: "Calculator")
        let windows = [overlay, hud, cursor, dock, notifCenter, invisible, userWindow, targetSheet, targetWindow]

        // Overlap area: Safari is above Calculator -> userPID wins.
        #expect(TakeoverMonitor.windowOwnerPID(at: CGPoint(x: 500, y: 400), in: windows, ownPID: ownPID,
                                               screens: [screen]) == userPID)
        // Exposed strip of Calculator under overlay, cursor, Dock and Notification Center -> targetPID wins.
        #expect(TakeoverMonitor.windowOwnerPID(at: CGPoint(x: 900, y: 400), in: windows, ownPID: ownPID,
                                               screens: [screen]) == targetPID)
        // Target's own floating sheet -> targetPID wins.
        #expect(TakeoverMonitor.windowOwnerPID(at: CGPoint(x: 950, y: 180), in: windows, ownPID: ownPID,
                                               screens: [screen]) == targetPID)
        // Empty strip above windows -> nil.
        #expect(TakeoverMonitor.windowOwnerPID(at: CGPoint(x: 1500, y: 10), in: windows, ownPID: ownPID,
                                               screens: [screen]) == nil)
        // A normal layer-0 full-screen target window is NOT skipped as a system overlay.
        let fullScreenTarget = WindowRecord(id: 10, pid: targetPID, layer: 0, bounds: screen, ownerName: "Calculator")
        #expect(TakeoverMonitor.windowOwnerPID(at: CGPoint(x: 100, y: 100), in: [dock, fullScreenTarget], ownPID: ownPID,
                                               screens: [screen]) == targetPID)
    }

    @Test func monitorBackgroundMouseMovesClicksAndScrolls() {
        let server = FakeWindowServer()
        server.screenRects = [screen]
        server.frontmost = userPID
        server.windows = [
            WindowRecord(id: 1, pid: ownPID, layer: Int(CGWindowLevelForKey(.screenSaverWindow)),
                         bounds: screen, ownerName: "Superdive"),
            WindowRecord(id: 2, pid: 70, layer: TakeoverMonitor.dockLayer, bounds: screen, ownerName: "Dock"),
            WindowRecord(id: 3, pid: userPID, layer: 0, bounds: CGRect(x: 0, y: 30, width: 800, height: 900),
                         ownerName: "Safari"),
            WindowRecord(id: 4, pid: targetPID, layer: 0, bounds: CGRect(x: 400, y: 30, width: 700, height: 900),
                         ownerName: "Calculator"),
        ]
        let hudRect = CGRect(x: 820, y: 40, width: 200, height: 60) // sits over Calculator's exposed strip!

        let monitor = TakeoverMonitor(windowServer: server, ownPID: ownPID)
        monitor.scope = .background(targetPID: targetPID, targetWindowID: 4)
        monitor.isExcluded = { hudRect.contains($0) }
        let brake = ActionBrake()
        monitor.brake = brake
        let takeovers = Mutex<[Bool]>([])
        monitor.onTakeover = { takeovers.withLock { $0.append(brake.isEngaged) } }

        // Continuous mouse moves anywhere (including over Calculator) -> 0 pauses.
        for i in 0..<20 {
            monitor.handle(type: .mouseMoved, event: mouse(.mouseMoved, at: CGPoint(x: CGFloat(i * 60), y: 400),
                                                           time: Double(i) * 0.02))
        }
        // Clicks and scrolls on Safari (even where Calculator is covered beneath it) -> 0 pauses.
        monitor.handle(type: .leftMouseDown, event: mouse(.leftMouseDown, at: CGPoint(x: 500, y: 400), time: 1.0))
        monitor.handle(type: .scrollWheel, event: scroll(at: CGPoint(x: 500, y: 400), time: 1.1))
        // Click on Superdive's HUD (even though Calculator is directly behind the HUD) -> 0 pauses.
        monitor.handle(type: .leftMouseDown, event: mouse(.leftMouseDown, at: CGPoint(x: 900, y: 60), time: 1.2))
        // Tagged synthetic click on Calculator -> 0 pauses.
        monitor.handle(type: .leftMouseDown,
                       event: mouse(.leftMouseDown, at: CGPoint(x: 900, y: 400), time: 1.3, synthetic: true))
        #expect(!brake.isEngaged)
        #expect(takeovers.withLock { $0 }.isEmpty)

        // Single click on Calculator's visible strip pauses immediately and engages brake before callback!
        monitor.handle(type: .leftMouseDown, event: mouse(.leftMouseDown, at: CGPoint(x: 900, y: 400), time: 1.4))
        #expect(brake.isEngaged)
        #expect(takeovers.withLock { $0 } == [true])

        // Single scroll on Calculator's visible strip also pauses within 1 event.
        brake.release()
        monitor.handle(type: .scrollWheel, event: scroll(at: CGPoint(x: 900, y: 400), time: 1.5))
        #expect(brake.isEngaged)
        #expect(takeovers.withLock { $0 } == [true, true])

        // Right-click on Calculator also pauses within 1 event.
        brake.release()
        monitor.handle(type: .rightMouseDown, event: mouse(.rightMouseDown, at: CGPoint(x: 900, y: 400), time: 1.6))
        #expect(brake.isEngaged)
        #expect(takeovers.withLock { $0 } == [true, true, true])
    }

    @Test func monitorBackgroundScrollCachesWindowListAndClickRefreshes() {
        let server = CountingWindowServer()
        server.inner.screenRects = [screen]
        server.inner.windows = [
            WindowRecord(id: 1, pid: userPID, layer: 0, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)),
        ]
        let monitor = TakeoverMonitor(windowServer: server, ownPID: ownPID)
        monitor.scope = .background(targetPID: targetPID, targetWindowID: 2)
        let takeovers = Mutex(0)
        monitor.onTakeover = { takeovers.withLock { $0 += 1 } }

        let t0 = ContinuousClock.now
        // First scroll reads the window list once.
        monitor.handle(type: .scrollWheel, event: scroll(at: CGPoint(x: 500, y: 500), time: 1.0), now: t0)
        #expect(server.onScreenReads == 1)
        // Second scroll within 100 ms reuses the cached list.
        monitor.handle(type: .scrollWheel, event: scroll(at: CGPoint(x: 500, y: 500), time: 1.04),
                       now: t0 + .milliseconds(40))
        #expect(server.onScreenReads == 1)
        // Target moves on top; a mouse-down ALWAYS refreshes immediately instead of using the scroll cache.
        server.inner.windows = [
            WindowRecord(id: 2, pid: targetPID, layer: 0, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)),
        ]
        monitor.handle(type: .leftMouseDown, event: mouse(.leftMouseDown, at: CGPoint(x: 500, y: 500), time: 1.05),
                       now: t0 + .milliseconds(50))
        #expect(server.onScreenReads == 2)
        #expect(takeovers.withLock { $0 } == 1)
        // After 100 ms passes, scroll refreshes again.
        monitor.handle(type: .scrollWheel, event: scroll(at: CGPoint(x: 500, y: 500), time: 1.2),
                       now: t0 + .milliseconds(200))
        #expect(server.onScreenReads == 3)
        #expect(takeovers.withLock { $0 } == 2)
        // App activation invalidates the scroll cache immediately.
        monitor.handleActivation(pid: userPID, at: 1.21, now: t0 + .milliseconds(210))
        monitor.handle(type: .scrollWheel, event: scroll(at: CGPoint(x: 500, y: 500), time: 1.22),
                       now: t0 + .milliseconds(220))
        #expect(server.onScreenReads == 4)
    }

    @Test func monitorBackgroundKeysAndDoubleEscape() {
        let monitor = TakeoverMonitor()
        monitor.scope = .background(targetPID: targetPID, targetWindowID: 1001)
        let front = Mutex<Int32?>(userPID)
        let hudFocus = Mutex(false)
        monitor.frontmostPID = { front.withLock { $0 } }
        monitor.isHUDFocused = { hudFocus.withLock { $0 } }
        let brake = ActionBrake()
        monitor.brake = brake
        let takeovers = Mutex(0)
        let stops = Mutex(0)
        monitor.onTakeover = { takeovers.withLock { $0 += 1 } }
        monitor.onDoubleEscape = { stops.withLock { $0 += 1 } }

        let escape = Int64(KeyCodes.escape)
        // Typing, modifiers, and double-Escape while the user's app is frontmost and HUD is unfocused -> 0 pauses, 0 stops.
        monitor.handle(type: .keyDown, event: key(0, time: 1.0))
        monitor.handle(type: .flagsChanged, event: flagsChanged(time: 1.1))
        monitor.handle(type: .keyDown, event: key(escape, time: 1.2))
        monitor.handle(type: .keyDown, event: key(escape, time: 1.4))
        #expect(!brake.isEngaged)
        #expect(takeovers.withLock { $0 } == 0)
        #expect(stops.withLock { $0 } == 0)

        // Focusing the HUD makes double-Escape stop even while the user's app is frontmost.
        hudFocus.withLock { $0 = true }
        monitor.handle(type: .keyDown, event: key(escape, time: 2.0))
        monitor.handle(type: .keyDown, event: key(escape, time: 2.3))
        #expect(stops.withLock { $0 } == 1)
        #expect(takeovers.withLock { $0 } == 0)

        // Making the target app frontmost: regular keys pause (engaging brake), and double-Escape stops.
        hudFocus.withLock { $0 = false }
        front.withLock { $0 = targetPID }
        monitor.handle(type: .keyDown, event: key(0, time: 3.0))
        #expect(brake.isEngaged)
        #expect(takeovers.withLock { $0 } == 1)
        monitor.handle(type: .keyDown, event: key(escape, time: 4.0))
        monitor.handle(type: .keyDown, event: key(escape, time: 4.3))
        #expect(stops.withLock { $0 } == 2)
    }

    @Test func monitorBackgroundTargetActivationPausesImmediately() {
        let monitor = TakeoverMonitor()
        monitor.scope = .background(targetPID: targetPID, targetWindowID: 1001)
        let brake = ActionBrake()
        monitor.brake = brake
        let engagedAtTakeover = Mutex<[Bool]>([])
        let leftReviews = Mutex(0)
        monitor.onTakeover = { engagedAtTakeover.withLock { $0.append(brake.isEngaged) } }
        monitor.onLeftReview = { leftReviews.withLock { $0 += 1 } }

        // Switching between the user's own apps never pauses.
        monitor.handleActivation(pid: userPID, at: 1.0)
        #expect(!brake.isEngaged)
        #expect(engagedAtTakeover.withLock { $0 }.isEmpty)

        // Activating the background target app engages the brake and pauses immediately!
        monitor.handleActivation(pid: targetPID, at: 1.1)
        #expect(brake.isEngaged)
        #expect(engagedAtTakeover.withLock { $0 } == [true])

        // During a review, activating the target fires onLeftReview (and activating another app does nothing).
        brake.release()
        monitor.reviewing = true
        monitor.handleActivation(pid: userPID, at: 1.2)
        #expect(leftReviews.withLock { $0 } == 0)
        monitor.handleActivation(pid: targetPID, at: 1.3)
        #expect(leftReviews.withLock { $0 } == 1)

        // Foreground mode stays unchanged: activation never pauses.
        monitor.reviewing = false
        monitor.scope = .foreground
        monitor.handleActivation(pid: targetPID, at: 1.4)
        #expect(!brake.isEngaged)
        #expect(engagedAtTakeover.withLock { $0 } == [true])
    }

    @Test func monitorSwitchesCleanlyBetweenBackgroundAndForegroundScope() {
        let monitor = TakeoverMonitor()
        let owner = Mutex<Int32?>(userPID)
        monitor.windowOwner = { _ in owner.withLock { $0 } }
        let brake = ActionBrake()
        monitor.brake = brake
        let takeovers = Mutex(0)
        monitor.onTakeover = { takeovers.withLock { $0 += 1 } }

        monitor.scope = .background(targetPID: targetPID, targetWindowID: 1001)
        monitor.handle(type: .mouseMoved, event: mouse(.mouseMoved, at: CGPoint(x: 100, y: 100), time: 1.0))
        monitor.handle(type: .mouseMoved, event: mouse(.mouseMoved, at: CGPoint(x: 500, y: 500), time: 1.1))
        monitor.handle(type: .leftMouseDown, event: mouse(.leftMouseDown, at: CGPoint(x: 500, y: 500), time: 1.2))
        #expect(takeovers.withLock { $0 } == 0)

        // Switching back to foreground restores full-screen mouse-move takeover, anchored at (500, 500).
        monitor.scope = .foreground
        monitor.handle(type: .mouseMoved, event: mouse(.mouseMoved, at: CGPoint(x: 501, y: 501), time: 1.3))
        #expect(takeovers.withLock { $0 } == 0, "within jitter of where background left the pointer")
        monitor.handle(type: .mouseMoved, event: mouse(.mouseMoved, at: CGPoint(x: 700, y: 500), time: 1.4))
        #expect(brake.isEngaged)
        #expect(takeovers.withLock { $0 } == 1)
    }
}
