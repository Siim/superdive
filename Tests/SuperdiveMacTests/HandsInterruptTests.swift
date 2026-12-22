import CoreGraphics
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

/// Records every event `CGEventHands` posts instead of posting it, and runs `onPost` with the count so far, where a test
/// takes over (engages the brake) or stops the task part-way through an action.
private final class RecordingPoster: EventPoster {
    struct Posted: Sendable, Equatable {
        var type: UInt32
        var location: CGPoint
        var keyCode: Int64
        var flags: UInt64
        var text: String
        var scrollDelta: Int64
        var scrollPhase: Int64
        var tag: Int64 = 0
        var clickState: Int64 = 0
        var delta = CGPoint.zero
    }

    let posted = Mutex<[Posted]>([])
    let onPost = Mutex<(@Sendable (Int) -> Void)?>(nil)
    /// Where the user's hand moved the pointer since the last event, if it did.
    let handAt = Mutex<CGPoint?>(nil)
    /// Whether events move the pointer. False for an app that holds it (a game).
    let pointerFollows = Mutex(true)
    private let start: CGPoint

    init(pointer start: CGPoint) {
        self.start = start
    }

    func post(_ event: CGEvent) {
        var length = 0
        var units = [UniChar](repeating: 0, count: 24)
        event.keyboardGetUnicodeString(maxStringLength: 24, actualStringLength: &length, unicodeString: &units)
        let record = Posted(type: event.type.rawValue, location: event.location,
                            keyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags.rawValue,
                            text: String(utf16CodeUnits: units, count: length),
                            scrollDelta: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                            scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
                            tag: event.getIntegerValueField(.eventSourceUserData),
                            clickState: event.getIntegerValueField(.mouseEventClickState),
                            delta: CGPoint(x: Double(event.getIntegerValueField(.mouseEventDeltaX)),
                                           y: Double(event.getIntegerValueField(.mouseEventDeltaY))))
        let moves: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged]
        if moves.contains(event.type) { handAt.withLock { $0 = nil } }
        let count = posted.withLock { list -> Int in
            list.append(record)
            return list.count
        }
        onPost.withLock { $0 }?(count)
    }

    var events: [Posted] { posted.withLock { $0 } }

    /// Where the pointer is: where the last mouse event put it.
    var pointer: CGPoint {
        if let hand = handAt.withLock({ $0 }) { return hand }
        guard pointerFollows.withLock({ $0 }) else { return start }
        let mouse: Set<UInt32> = [CGEventType.mouseMoved.rawValue, CGEventType.leftMouseDown.rawValue,
                                  CGEventType.leftMouseUp.rawValue]
        return events.last { mouse.contains($0.type) }?.location ?? start
    }

    func count(of type: CGEventType) -> Int { events.filter { $0.type == type.rawValue }.count }
}

/// The task an `onPost` stops (Stop part-way through an action).
private final class TaskSlot: Sendable {
    private let held = Mutex<Task<Void, any Error>?>(nil)

    func cancel() { held.withLock { $0 }?.cancel() }

    /// Runs `body` in a task this slot holds before the body starts, so an `onPost` can always stop it.
    func start(_ body: @escaping @Sendable () async throws -> Void) -> Task<Void, any Error> {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate {}
            try await body()
        }
        held.withLock { $0 = task }
        open.finish()
        return task
    }
}

@Suite struct HandsInterruptTests {
    private let modifierCodes = Set(KeyCodes.modifierKeys.values.map(Int64.init))

    /// Hands over `poster`. A scroll with no point goes under the pointer (over the app in front) unless `unaimed` says
    /// otherwise, and `pane` answers what scroll area is at a point (none by default).
    private func hands(_ poster: RecordingPoster, brake: ActionBrake, speed: CursorSpeed = .slow,
                       unaimed: (@Sendable () async -> CGPoint?)? = nil,
                       pane: @escaping @Sendable (CGPoint) async -> ScrollPane? = { _ in nil }) -> CGEventHands {
        CGEventHands(accessibility: .shared, apps: InstalledApps.shared, speed: speed, brake: brake, poster: poster,
                     pointer: { poster.pointer }, secureFocus: { false }, unaimedScroll: unaimed ?? { poster.pointer },
                     scrollPane: pane)
    }

    @Test func aGlideCutOffPartWayNeverClicks() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        // The user grabs the mouse as the fifth glide sample is posted.
        poster.onPost.withLock { $0 = { count in if count == 5 { brake.engage() } } }
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await hands.perform(.click(at: CGPoint(x: 900, y: 700), button: .left, count: 1))
        }
        #expect(poster.events.count == 5, "nothing after the next event boundary")
        #expect(poster.count(of: .mouseMoved) == 5)
        #expect(poster.count(of: .leftMouseDown) == 0 && poster.count(of: .leftMouseUp) == 0, "the click never lands")
    }

    @Test func typingCutOffPartWayStopsAtTheNextCharacter() async {
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        // A key the user presses lands while the third character goes out (its down and up are events 5 and 6).
        // Short text (<= 12 chars) is posted one grapheme per key event.
        poster.onPost.withLock { $0 = { count in if count == 6 { brake.engage() } } }
        await #expect(throws: ActionInterrupted(partial: true)) {
            try await hands.perform(.type("hello there!", into: nil))
        }
        #expect(poster.events.map(\.text) == ["h", "h", "e", "e", "l", "l"], "three characters, then nothing")
    }

    @Test func aTakeoverDuringLongTextStopsBeforeTheNextChunk() async {
        // Long text goes 20 UTF-16 units per event for speed; the brake is checked before every posted event, so a
        // takeover lets through at most the chunk in flight.
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        let text = "Hi Anna, thanks for the notes from Tuesday. I'll send the revised budget tomorrow morning."
        poster.onPost.withLock { $0 = { count in if count == 1 { brake.engage() } } }
        await #expect(throws: ActionInterrupted(partial: true)) { try await hands.perform(.type(text, into: nil)) }
        let first = String(text.prefix(TextChunker.maxUnits))
        #expect(poster.events.map(\.text) == [first, first], "the first chunk's down and up, then nothing")
    }

    @Test func aStopAfterPartOfTheTextLandedSaysSo() async {
        // Stop once the Return of "Hi\nSee you at 5" is in: the first line may have been sent, so the Pilot must hear
        // that part of the action happened (not a bare cancellation, which reads as nothing sent).
        let poster = RecordingPoster(pointer: .zero)
        let hands = hands(poster, brake: ActionBrake())
        let task = TaskSlot()
        let returnCode = Int64(KeyCodes.returnKey)
        poster.onPost.withLock { [poster] in
            $0 = { _ in
                if let last = poster.events.last, last.keyCode == returnCode, last.type == CGEventType.keyUp.rawValue {
                    task.cancel()
                }
            }
        }
        let typing = task.start { try await hands.perform(.type("Hi\nSee you at 5", into: nil)) }
        await #expect(throws: ActionInterrupted(partial: true)) { try await typing.value }
        #expect(!poster.events.map(\.text).joined().contains("S"), "nothing after Stop")
    }

    @Test func aChordCutOffPartWayLetsGoOfTheModifiersItHeld() async {
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        let chord = KeyChord(modifiers: [.command, .shift, .option], key: "delete")
        // Taken over once two of the three modifiers are down.
        poster.onPost.withLock { $0 = { count in if count == 2 { brake.engage() } } }
        await #expect(throws: ActionInterrupted(partial: false)) { try await hands.perform(.keys(chord)) }
        let codes = poster.events.map(\.keyCode)
        let option = Int64(KeyCodes.modifierKeys[.option]!), shift = Int64(KeyCodes.modifierKeys[.shift]!)
        #expect(codes == [option, shift, shift, option], "down in order, then up in reverse: nothing left held")
        #expect(!codes.contains(Int64(KeyCodes.code(for: "delete")!)), "Empty Trash never fires")
        let modifiers: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate]
        #expect(CGEventFlags(rawValue: poster.events.last!.flags).intersection(modifiers).isEmpty)
    }

    @Test func aScrollCutOffPartWayEndsItsGesture() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 300, y: 300))
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        poster.onPost.withLock { $0 = { count in if count == 3 { brake.engage() } } }
        await #expect(throws: ActionInterrupted(partial: true)) { try await hands.perform(.scroll(.down, at: nil)) }
        let phases = poster.events.map(\.scrollPhase)
        #expect(phases == [1, 2, 2, 4], "three ticks of eight, then the gesture ends")
        #expect(poster.events.last?.scrollDelta == 0)
    }

    @Test func anEngagedBrakeStopsEveryActionBeforeItsFirstEventUntilReleased() async throws {
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake, speed: .instant)
        brake.engage()
        #expect(brake.engagedAt != nil)
        await #expect(throws: ActionInterrupted(partial: false)) { try await hands.perform(.keys(KeyChord(key: "return"))) }
        await #expect(throws: ActionInterrupted(partial: false)) { try await hands.perform(.type("hi", into: nil)) }
        await #expect(throws: ActionInterrupted(partial: false)) { try await hands.perform(.openApp("Notes")) }
        #expect(poster.events.isEmpty)
        brake.release()
        try await hands.perform(.keys(KeyChord(key: "return")))
        #expect(poster.events.count == 2)
        #expect(hands.lastPosted != nil)
    }

    @Test func aStopMidChordStillLetsGoOfEveryKey() async {
        let poster = RecordingPoster(pointer: .zero)
        let hands = hands(poster, brake: ActionBrake())
        let chord = KeyChord(modifiers: [.command, .shift], key: "d")
        let task = TaskSlot()
        let dCode = Int64(KeyCodes.code(for: "d")!)
        // Stopped while D is held down for Mail's Send.
        poster.onPost.withLock { [poster] in
            $0 = { _ in if poster.events.last?.keyCode == dCode { task.cancel() } }
        }
        let running = task.start { try await hands.perform(.keys(chord)) }
        _ = try? await running.value
        #expect(running.isCancelled)
        let codes = poster.events.map(\.keyCode)
        #expect(codes.count == 6, "every key that went down came up: \(codes)")
        #expect(Set(codes.prefix(3)) == Set(codes.suffix(3)))
    }

    @Test func aStopMidGlideNeverClicksAndAStopMidClickLetsTheButtonUp() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        let hands = hands(poster, brake: ActionBrake())
        let task = TaskSlot()
        poster.onPost.withLock { $0 = { count in if count == 3 { task.cancel() } } }
        let glide = task.start { try await hands.perform(.click(at: CGPoint(x: 800, y: 600), button: .left, count: 1)) }
        await #expect(throws: CancellationError.self) { try await glide.value }
        #expect(poster.count(of: .leftMouseDown) == 0)

        // Already over the point: no glide. Stopped as the button goes down, it still comes up.
        let here = RecordingPoster(pointer: CGPoint(x: 50, y: 50))
        let still = self.hands(here, brake: ActionBrake())
        let clicking = TaskSlot()
        here.onPost.withLock { $0 = { count in if count == 1 { clicking.cancel() } } }
        let click = clicking.start { try await still.perform(.click(at: CGPoint(x: 50, y: 50), button: .left, count: 1)) }
        _ = try? await click.value
        #expect(click.isCancelled)
        #expect(here.events.map(\.type) == [CGEventType.leftMouseDown.rawValue, CGEventType.leftMouseUp.rawValue])
    }

    @Test func aBrakeAfterTheLastGlideSampleStillKeepsTheClickFromLanding() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        let target = CGPoint(x: 600, y: 400)
        // The user grabs the mouse as the glide's last sample (the target itself) goes out.
        poster.onPost.withLock { [poster] in
            $0 = { _ in if poster.events.last?.location == target { brake.engage() } }
        }
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await hands.perform(.click(at: target, button: .left, count: 1))
        }
        #expect(poster.count(of: .mouseMoved) > 1)
        #expect(poster.count(of: .leftMouseDown) == 0, "the click never lands")
    }

    @Test func anEngagedBrakeKeepsAClickWithNoGlideAndAnAXPressFromLanding() async {
        // Already over the point: nothing to glide, so the click's own check is the only one.
        let poster = RecordingPoster(pointer: CGPoint(x: 50, y: 50))
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        brake.engage()
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await hands.perform(.click(at: CGPoint(x: 50, y: 50), button: .left, count: 1))
        }
        #expect(poster.events.isEmpty)
        // A press never reaches Accessibility: this control is gone, which a press would have found out and refused.
        let gone = UIElement(id: 4242, role: "AXButton", label: "Send", frame: .zero)
        await #expect(throws: ActionInterrupted(partial: false)) { try await hands.perform(.press(gone)) }
        #expect(poster.events.isEmpty)
    }

    @Test func stopWinsOverAnEngagedBrake() async {
        // Stop while the brake is on: the task ends (CancellationError), where a brake alone would pause it.
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake, speed: .instant)
        brake.engage()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate {}
            try await hands.perform(.keys(KeyChord(key: "return")))
        }
        task.cancel()
        open.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(poster.events.isEmpty)
    }

    @Test func anAppOpeningWhenTheUserTakesOverIsNeverBroughtForward() async {
        // The user took over while the app launched: waiting for it stops, before the nudge that would raise it over
        // the user's work.
        let brake = ActionBrake()
        let hands = hands(RecordingPoster(pointer: .zero), brake: brake, speed: .instant)
        brake.engage()
        let started = ContinuousClock.now
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await hands.waitUntilFrontmost(pid: 999_999, timeout: Starved.patience)
        }
        #expect(started.duration(to: .now) < Starved.hang,
                "stopped waiting rather than running out the timeout")
    }

    @Test func eachTakeoverMeasuresHowLongInputWentOnAfterIt() async throws {
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        #expect(brake.overruns.isEmpty)
        poster.onPost.withLock { $0 = { count in if count == 5 { brake.engage() } } }
        await #expect(throws: ActionInterrupted.self) {
            try await hands.perform(.click(at: CGPoint(x: 900, y: 700), button: .left, count: 1))
        }
        #expect(brake.overruns.count == 1, "measured while still engaged")
        #expect(poster.events.count == 5, "and nothing went on after the event it was at")
        brake.release()
        poster.onPost.withLock { $0 = nil }
        // The task goes on after Resume: its later events are no input after that takeover.
        try await Task.sleep(for: Starved.lag)
        try await hands.perform(.keys(KeyChord(key: "return")))
        let overruns = brake.overruns
        #expect(overruns.count == 1)
        #expect((overruns.first ?? Starved.never) < Starved.lag, "\(overruns)")
        // A second takeover is measured on its own.
        brake.engage()
        brake.release()
        #expect(brake.overruns.count == 2 && brake.overruns.last == .zero, "nothing posted after it")
    }

    @Test func stopMeasuresHowLongInputWentOnAfterIt() async {
        // For the live check that Stop ends input at once (G3): Stop mid-glide, as Escape twice or Ctrl-C does. The least of a
        // few rounds: on a busy Mac any one can lose the processor between the event and the note of its time.
        var overruns: [Duration] = []
        for _ in 0..<5 {
            let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
            let brake = ActionBrake()
            let hands = hands(poster, brake: brake)
            #expect(brake.stopOverrun == nil, "not stopped")
            let task = TaskSlot()
            poster.onPost.withLock { $0 = { count in
                if count == 3 {
                    brake.stopped()
                    task.cancel()
                }
            } }
            let glide = task.start { try await hands.perform(.click(at: CGPoint(x: 800, y: 600), button: .left, count: 1)) }
            _ = try? await glide.value
            #expect(poster.events.count == 3, "nothing after the event it was at")
            overruns.append(brake.stopOverrun ?? Starved.never)
            #expect(!brake.isEngaged, "Stop doesn't engage the brake")
        }
        #expect((overruns.min() ?? Starved.never) < .milliseconds(30), "\(overruns)")
    }

    @Test func eachRunIsMeasuredOnItsOwn() async throws {
        // The app and `superdive listen` run many tasks with one brake: a run's Stop and takeovers are its own.
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        brake.stopped()
        brake.engage()
        brake.release()
        #expect(brake.stopOverrun != nil && brake.overruns.count == 1)
        #expect(brake.measurements.count == 2)
        #expect(brake.measurements.first?.hasPrefix("takeover → last synthetic event: ") == true)
        #expect(brake.measurements.last?.hasPrefix("stop → last synthetic event: ") == true)
        brake.engage()
        brake.runStarted()
        #expect(!brake.isEngaged, "the run starts free")
        #expect(brake.stopOverrun == nil && brake.overruns.isEmpty && brake.measurements.isEmpty)
        // Stop in this run is measured from now, not from the first Stop of the session.
        try await hands.perform(.keys(KeyChord(key: "a")))
        brake.stopped()
        #expect(brake.stopOverrun == .zero, "nothing posted after this Stop")
    }

    // MARK: Drag

    private let down = CGEventType.leftMouseDown.rawValue, dragged = CGEventType.leftMouseDragged.rawValue,
                up = CGEventType.leftMouseUp.rawValue

    @Test func aDragPostsDownDraggedUpInOrder() async throws {
        let start = CGPoint(x: 100, y: 100), corner = CGPoint(x: 160, y: 100), end = CGPoint(x: 160, y: 160)
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        try await hands(poster, brake: ActionBrake(), speed: .instant).perform(.drag([start, corner, end]))
        // The instant glide to the start is one move; the stroke is paced on its own.
        #expect(poster.events.first?.type == CGEventType.mouseMoved.rawValue && poster.events.first?.location == start)
        let pressed = Array(poster.events.drop { $0.type == CGEventType.mouseMoved.rawValue })
        #expect(pressed.first?.type == down && pressed.first?.location == start)
        let strokes = pressed.dropFirst().dropLast()
        #expect(strokes.count >= 6 && strokes.allSatisfy { $0.type == dragged && $0.clickState == 1 })
        #expect(strokes.contains { $0.location == corner }, "through every vertex")
        #expect(strokes.last?.location == end)
        #expect(strokes.first?.delta == CGPoint(x: 20, y: 0), "each says how far it moved")
        #expect(pressed.last?.type == up && pressed.last?.location == end)
        #expect(poster.events.allSatisfy { $0.tag == SuperdiveEventTag }, "every event is ours to the takeover monitor")
    }

    @Test func aDragCutPartWayStillLetsTheButtonUp() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 100, y: 100))
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        // The user grabs the mouse as the third dragged event goes out.
        poster.onPost.withLock { [poster] in
            $0 = { _ in if poster.events.last?.type == CGEventType.leftMouseDragged.rawValue,
                           poster.count(of: .leftMouseDragged) == 3 { brake.engage() } }
        }
        await #expect(throws: ActionInterrupted(partial: true)) {
            try await hands.perform(.drag([CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 100)]))
        }
        #expect(poster.count(of: .leftMouseDragged) == 3, "nothing after the next event boundary")
        let lastDragged = poster.events.last { $0.type == dragged }?.location
        #expect(poster.events.last?.type == up && poster.events.last?.location == lastDragged, "the button comes up there")
    }

    @Test func aStopMidDragLetsTheButtonUp() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 100, y: 100))
        let hands = hands(poster, brake: ActionBrake())
        let task = TaskSlot()
        poster.onPost.withLock { [poster] in
            $0 = { _ in if poster.count(of: .leftMouseDragged) == 2 { task.cancel() } }
        }
        let drag = task.start { try await hands.perform(.drag([CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 100)])) }
        // The button went down and part of the stroke landed: Stop says so, as for a takeover.
        await #expect(throws: ActionInterrupted(partial: true)) { try await drag.value }
        #expect(poster.count(of: .leftMouseDragged) == 2)
        #expect(poster.events.last?.type == up)
    }

    @Test func aStopWhileADragHoldsStillAtItsEndSaysItWasCutOff() async {
        let start = CGPoint(x: 100, y: 100), end = CGPoint(x: 400, y: 100)
        let poster = RecordingPoster(pointer: start)
        let hands = hands(poster, brake: ActionBrake())
        let task = TaskSlot()
        // Stop as the last dragged event goes out: the dwell before letting go is cut short.
        poster.onPost.withLock { [poster] in
            $0 = { _ in if let last = poster.events.last, last.type == CGEventType.leftMouseDragged.rawValue,
                           last.location == end { task.cancel() } }
        }
        let drag = task.start { try await hands.perform(.drag([start, end])) }
        await #expect(throws: ActionInterrupted(partial: true)) { try await drag.value }
        #expect(poster.events.last?.type == up && poster.events.last?.location == end)
    }

    @Test func aTakeoverWhileADragHoldsStillLetsGoAtOnce() async {
        let start = CGPoint(x: 100, y: 100), end = CGPoint(x: 400, y: 100)
        // The user grabs the mouse right as the button goes down (before the stroke moves), then right as the stroke
        // reaches its end (as it holds still before letting go). The least of a few rounds, as above.
        for (type, at) in [(CGEventType.leftMouseDown, start), (.leftMouseDragged, end)] {
            var overruns: [Duration] = []
            for _ in 0..<5 {
                let poster = RecordingPoster(pointer: start)
                let brake = ActionBrake()
                let grabbedAt = Mutex<Int?>(nil)
                poster.onPost.withLock { [poster] in
                    $0 = { count in
                        guard let last = poster.events.last, last.type == type.rawValue, last.location == at else { return }
                        grabbedAt.withLock { $0 = $0 ?? count }
                        brake.engage()
                    }
                }
                await #expect(throws: ActionInterrupted(partial: true)) {
                    try await hands(poster, brake: brake).perform(.drag([start, end]))
                }
                #expect(poster.events.last?.type == up)
                #expect(poster.events.count == grabbedAt.withLock { $0 }.map { $0 + 1 }, "only the button's release comes after")
                #expect(brake.overruns.count == 1)
                overruns += brake.overruns
            }
            #expect((overruns.min() ?? Starved.never) < .milliseconds(50), "\(type.rawValue): \(overruns)")
        }
    }

    @Test func aDragBrakedDuringTheGlidePressesNothing() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake)
        poster.onPost.withLock { $0 = { count in if count == 3 { brake.engage() } } }
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await hands.perform(.drag([CGPoint(x: 800, y: 600), CGPoint(x: 900, y: 600)]))
        }
        #expect(poster.events.allSatisfy { $0.type == CGEventType.mouseMoved.rawValue }, "the button never goes down")
    }

    @Test func modifierKeysAreKnown() {
        #expect(modifierCodes.count == KeyModifier.allCases.count)
    }
}

/// Scrolling where the step says (G5): a pane the keyboard focus isn't in, and a scroll with no point.
@Suite struct HandsScrollPlaceTests {
    private let keyTypes: Set<UInt32> = [CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue,
                                         CGEventType.flagsChanged.rawValue]

    private func hands(_ poster: RecordingPoster, unaimed: @escaping @Sendable () async -> CGPoint? = { nil },
                       pane: @escaping @Sendable (CGPoint) async -> ScrollPane?) -> CGEventHands {
        CGEventHands(accessibility: .shared, apps: InstalledApps.shared, speed: .instant, brake: ActionBrake(),
                     poster: poster, pointer: { poster.pointer }, secureFocus: { false }, unaimedScroll: unaimed,
                     scrollPane: pane)
    }

    /// A page is 85% of what shows, so its last lines stay as context; the same events as any scroll carry it.
    @Test(arguments: [(0.5, ScrollDirection.down, -425), (1, .up, 850), (2, .down, -1700)])
    func aScrollByPagesGoesByThePanesHeight(pages: Double, direction: ScrollDirection, total: Int64) async throws {
        let list = CGPoint(x: 500, y: 400)
        let poster = RecordingPoster(pointer: list)
        try await hands(poster) { _ in ScrollPane(position: 0.5, holdsFocus: false, height: 1000) }
            .perform(.scroll(direction, at: list, pages: pages))
        let wheel = poster.events.filter { $0.type == CGEventType.scrollWheel.rawValue }
        #expect(wheel.map(\.scrollDelta).reduce(0, +) == total)
        #expect(wheel.allSatisfy { abs($0.scrollDelta) <= 120 && $0.tag == SuperdiveEventTag && $0.location == list })
        #expect(wheel.last?.scrollPhase == 4, "the gesture ends")
    }

    @Test func toTheBottomOfAPaneTheFocusIsntInScrollsThatPaneByTheWheel() async throws {
        // Finder: the file list has the focus, the step named the sidebar. End and cmd+down would go to the file list,
        // and cmd+down there opens the selected file.
        let sidebar = CGPoint(x: 200, y: 300)
        let poster = RecordingPoster(pointer: sidebar)
        let positions = Mutex<[Double]>([0.2, 0.6, 1.0])
        let hands = hands(poster) { _ in
            ScrollPane(position: positions.withLock { $0.isEmpty ? 1 : $0.removeFirst() }, holdsFocus: false)
        }
        try await hands.perform(.scroll(.bottom, at: sidebar))
        #expect(poster.events.filter { keyTypes.contains($0.type) }.isEmpty, "no key reaches the focus")
        let wheel = poster.events.filter { $0.type == CGEventType.scrollWheel.rawValue }
        #expect(wheel.count == 2 * (CGEventHands.wheelToEndSteps + 1), "two gestures, until it got to the bottom")
        #expect(wheel.allSatisfy { $0.location == sidebar })
        #expect(wheel.filter { $0.scrollPhase != 4 }.allSatisfy { $0.scrollDelta < 0 }, "down")

        // Already at the top: nothing to do.
        let top = RecordingPoster(pointer: sidebar)
        try await self.hands(top) { _ in ScrollPane(position: 0, holdsFocus: false) }.perform(.scroll(.top, at: sidebar))
        #expect(top.events.isEmpty)
    }

    @Test func toTheBottomOfThePaneTheFocusIsInPressesEnd() async throws {
        let list = CGPoint(x: 600, y: 400)
        let end = Int64(KeyCodes.code(for: "end")!), down = Int64(KeyCodes.code(for: "down")!)
        // End didn't get there (a web text field): cmd+down, into the same pane.
        let poster = RecordingPoster(pointer: list)
        try await hands(poster) { _ in ScrollPane(position: 0.5, holdsFocus: true) }.perform(.scroll(.bottom, at: list))
        let pressed = poster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.keyCode)
        #expect(pressed.contains(end) && pressed.contains(down))
        #expect(poster.count(of: .scrollWheel) == 0)
        // No scroll area there to read: End alone, never cmd+down (enclosing folder in Finder, for cmd+up).
        let unknown = RecordingPoster(pointer: list)
        try await hands(unknown) { _ in nil }.perform(.scroll(.bottom, at: list))
        let keys = unknown.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.keyCode)
        #expect(keys == [end])
    }

    @Test func aScrollWithNoPointNeverLandsOverAnotherApp() async throws {
        // The pointer was left over another app: the scroll goes into the front app's window, the pointer first.
        let window = CGPoint(x: 500, y: 400)
        let poster = RecordingPoster(pointer: CGPoint(x: 1500, y: 900))
        try await hands(poster, unaimed: { window }, pane: { _ in nil }).perform(.scroll(.down, at: nil))
        let wheel = poster.events.filter { $0.type == CGEventType.scrollWheel.rawValue }
        #expect(!wheel.isEmpty && wheel.allSatisfy { $0.location == window })
        #expect(poster.pointer == window, "the window under the pointer is what scrolls")
        // The app in front has no window on screen: nothing scrolls.
        let none = RecordingPoster(pointer: CGPoint(x: 1500, y: 900))
        await #expect(throws: SuperdiveError.self) {
            try await hands(none, unaimed: { nil }, pane: { _ in nil }).perform(.scroll(.down, at: nil))
        }
        #expect(none.events.isEmpty)
    }

    @Test func anUnaimedScrollGoesIntoTheFrontAppsWindow() {
        func window(_ pid: pid_t, _ frame: CGRect, layer: Int = 0) -> [String: Any] {
            [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
             kCGWindowBounds as String: frame.dictionaryRepresentation as NSDictionary]
        }
        let screens = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let windows = [window(30, CGRect(x: 1700, y: 0, width: 30, height: 24), layer: 25),  // a menu-bar item
                       window(50, CGRect(x: 1000, y: 500, width: 900, height: 500)),           // another app, on top
                       window(40, CGRect(x: 100, y: 100, width: 800, height: 600))]            // the app in front
        func point(_ pointer: CGPoint, front: pid_t, in list: [[String: Any]] = windows) -> CGPoint? {
            AXAccessibility.unaimedScrollPoint(pointer: pointer, front: front, windows: list, screens: screens, excluding: 1)
        }
        #expect(point(CGPoint(x: 300, y: 300), front: 40) == CGPoint(x: 300, y: 300), "over its window: the pane pointed at")
        #expect(point(CGPoint(x: 1500, y: 900), front: 40) == CGPoint(x: 500, y: 400), "over another app's: its middle")
        let halfOff = [window(40, CGRect(x: -400, y: 100, width: 800, height: 600))]
        #expect(point(CGPoint(x: 1500, y: 900), front: 40, in: halfOff) == CGPoint(x: 200, y: 400), "its part on screen")
        #expect(point(CGPoint(x: 1500, y: 900), front: 30) == nil, "no window of its own: nowhere")
    }

    @Test func scrollTopAndBottomUseWheelInsteadOfKeysWhileHUDHasFocus() async throws {
        let list = CGPoint(x: 600, y: 400)
        let poster = RecordingPoster(pointer: list)
        let positions = Mutex<[Double]>([0.3, 1.0])
        let instance = hands(poster) { _ in
            ScrollPane(position: positions.withLock { $0.isEmpty ? 1 : $0.removeFirst() }, holdsFocus: true)
        }
        instance.isHUDFocused = { true }
        try await instance.perform(.scroll(.bottom, at: list))
        #expect(poster.events.filter { keyTypes.contains($0.type) }.isEmpty,
                "Home/End/cmd+arrow must never be posted into the HUD while it holds focus")
        #expect(poster.count(of: .scrollWheel) > 0, "scrolls the pane by wheel instead")
    }
}

/// Deterministic virtual clock for post-click focus polling tests: advances only on `sleep` (or simulated AX read time),
/// so tests run instantaneously and never depend on wall-clock scheduling (`Starved`).
private final class VirtualClock: Sendable {
    private struct State {
        var current: ContinuousClock.Instant
        var slept: [Duration] = []
    }

    private let state: Mutex<State>

    init(start: ContinuousClock.Instant = .now) {
        state = Mutex(State(current: start))
    }

    var now: ContinuousClock.Instant { state.withLock { $0.current } }
    var slept: [Duration] { state.withLock { $0.slept } }
    var totalSlept: Duration { slept.reduce(.zero, +) }

    func advance(by duration: Duration) {
        state.withLock { $0.current += duration }
    }

    func sleep(_ duration: Duration) {
        state.withLock {
            $0.slept.append(duration)
            $0.current += duration
        }
    }
}

/// Post-click focus polling before typing (#44): fast polling up to 40 ms instead of a fixed sleep.
@Suite struct HandsFocusPollingTests {
    private let target = CGPoint(x: 300, y: 350)
    private let subject = UIElement(id: 0, snapshot: 1, role: "AXTextField", label: "Subject",
                                    frame: CGRect(x: 100, y: 180, width: 500, height: 22),
                                    ownerBundleID: "com.apple.mail")
    private let body = UIElement(id: 0, snapshot: 2, role: "AXWebArea", label: "Message body",
                                 frame: CGRect(x: 100, y: 260, width: 620, height: 420),
                                 inWebArea: true, ownerBundleID: "com.apple.mail")

    private func hands(_ poster: RecordingPoster, brake: ActionBrake = ActionBrake(), clock: VirtualClock,
                       secure: @escaping @Sendable () async -> Bool = { false },
                       focused: @escaping @Sendable () async -> UIElement?,
                       onSleep: (@Sendable (Duration) -> Void)? = nil) -> CGEventHands {
        CGEventHands(accessibility: .shared, apps: InstalledApps.shared, speed: .instant, brake: brake, poster: poster,
                     pointer: { poster.pointer }, secureFocus: secure, focusedElement: focused,
                     now: { clock.now }, sleep: { duration in
                         clock.sleep(duration)
                         onSleep?(duration)
                     })
    }

    @Test func returnsImmediatelyWhenFocusAlreadyChangedDuringTheClick() async throws {
        let poster = RecordingPoster(pointer: target)
        let clock = VirtualClock()
        let reads = Mutex(0)
        let h = hands(poster, clock: clock) { [subject, body] in
            let call = reads.withLock { value -> Int in value += 1; return value }
            // Read 1 is before the click; read 2 is poll 1 right after mouseUp, where focus is already on the body.
            return call == 1 ? subject : body
        }
        try await h.perform(.type("hi", into: target))
        #expect(reads.withLock { $0 } == 2)
        #expect(clock.slept.isEmpty, "zero extra wait when focus already landed during click")
        #expect(poster.count(of: .leftMouseDown) == 1 && poster.count(of: .leftMouseUp) == 1)
        #expect(poster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.text) == ["h", "i"])
    }

    @Test(arguments: [1, 2])
    func returnsAsSoonAsFocusChangesInOneOrTwoPollsWellUnder60ms(pollsBeforeChange: Int) async throws {
        let poster = RecordingPoster(pointer: target)
        let clock = VirtualClock()
        let reads = Mutex(0)
        let h = hands(poster, clock: clock) { [subject, body] in
            let call = reads.withLock { value -> Int in value += 1; return value }
            // Call 1: before click. Calls 2...(1 + pollsBeforeChange): still Subject. Next call: Body.
            return call <= 1 + pollsBeforeChange ? subject : body
        }
        try await h.perform(.type("hi", into: target))
        #expect(reads.withLock { $0 } == 2 + pollsBeforeChange)
        #expect(clock.slept == Array(repeating: CGEventHands.focusPollInterval, count: pollsBeforeChange))
        #expect(clock.totalSlept == CGEventHands.focusPollInterval * pollsBeforeChange)
        #expect(clock.totalSlept < CGEventHands.focusPollTimeout)
        #expect(poster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.text) == ["h", "i"])
    }

    @Test func ignoresSnapshotIncrementsWhenTheSameElementStaysFocused() async throws {
        // AXAccessibility.focusedElement() bumps UIElement.snapshot on every read: unchanged focus must keep polling
        // until the element actually changes (here on poll 3).
        let poster = RecordingPoster(pointer: target)
        let clock = VirtualClock()
        let reads = Mutex(0)
        let h = hands(poster, clock: clock) { [subject, body] in
            let call = reads.withLock { value -> Int in value += 1; return value }
            if call <= 3 {
                var same = subject
                same.snapshot = UInt64(call * 10)
                return same
            }
            return body
        }
        try await h.perform(.type("a", into: target))
        #expect(reads.withLock { $0 } == 4)
        #expect(clock.slept.count == 2, "kept polling across snapshot bumps until focus changed")
    }

    @Test func keepsPollingPastTransientNilFocusUntilTheNewFieldSettles() async throws {
        // Moving focus between fields can briefly report nil before the new field takes firstResponder.
        let poster = RecordingPoster(pointer: target)
        let clock = VirtualClock()
        let reads = Mutex(0)
        let h = hands(poster, clock: clock) { [subject, body] in
            let call = reads.withLock { value -> Int in value += 1; return value }
            switch call {
            case 1: return subject
            case 2: return nil
            default: return body
            }
        }
        try await h.perform(.type("a", into: target))
        #expect(reads.withLock { $0 } == 3)
        #expect(clock.slept == [CGEventHands.focusPollInterval])
        #expect(poster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.text) == ["a"])
    }

    @Test func capsCleanlyAt40msWhenFocusNeverChanges() async throws {
        let poster = RecordingPoster(pointer: target)
        let clock = VirtualClock()
        let reads = Mutex(0)
        let h = hands(poster, clock: clock) { [subject] in
            let call = reads.withLock { value -> Int in value += 1; return value }
            var same = subject
            same.snapshot = UInt64(call)
            return same
        }
        try await h.perform(.type("ok", into: target))
        #expect(clock.totalSlept == CGEventHands.focusPollTimeout)
        #expect(clock.slept.count == 14, "13 × 3 ms + 1 ms = 40 ms cap")
        #expect(reads.withLock { $0 } == 16, "1 before click + 15 polls covering 0...40 ms")
        #expect(poster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.text) == ["o", "k"])
    }

    @Test func capsCleanlyWhenSlowFocusReadsConsumeTheBudget() async throws {
        // If each AX focus read takes 25 ms, polling must still stop at the 40 ms deadline instead of sleeping 14 times.
        let poster = RecordingPoster(pointer: target)
        let clock = VirtualClock()
        let reads = Mutex(0)
        let h = hands(poster, clock: clock) { [subject] in
            let call = reads.withLock { value -> Int in value += 1; return value }
            if call > 1 { clock.advance(by: .milliseconds(25)) }
            return subject
        }
        try await h.perform(.type("ok", into: target))
        #expect(clock.slept == [.milliseconds(3)])
        #expect(reads.withLock { $0 } == 3, "before click + 2 slow polls hit the 40 ms deadline")
    }

    @Test func stopsPollingImmediatelyWhenFocusLandsOnAPasswordField() async {
        // Clicking a password field makes focusedElement() return nil while focusIsSecure() returns true: polling
        // stops at once and typing is refused.
        let poster = RecordingPoster(pointer: target)
        let clock = VirtualClock()
        let reads = Mutex(0)
        let h = hands(poster, clock: clock, secure: { reads.withLock { $0 } >= 2 }) { [subject] in
            let call = reads.withLock { value -> Int in value += 1; return value }
            return call == 1 ? subject : nil
        }
        await #expect(throws: SuperdiveError.refused("Superdive doesn't type into password fields.")) {
            try await h.perform(.type("secret", into: target))
        }
        #expect(clock.slept.isEmpty, "stopped immediately when secure focus appeared")
        #expect(poster.events.filter { $0.type == CGEventType.keyDown.rawValue }.isEmpty, "nothing typed")
    }

    @Test func stopsPollingImmediatelyWhenTheUserTakesOverMidWait() async {
        let poster = RecordingPoster(pointer: target)
        let brake = ActionBrake()
        let clock = VirtualClock()
        let h = hands(poster, brake: brake, clock: clock, focused: { [subject] in subject }, onSleep: { _ in
            if clock.slept.count == 2 { brake.engage() }
        })
        await #expect(throws: ActionInterrupted(partial: true)) {
            try await h.perform(.type("hi", into: target))
        }
        #expect(clock.slept.count == 2, "stopped at the first poll after takeover")
        #expect(poster.events.filter { $0.type == CGEventType.keyDown.rawValue }.isEmpty, "nothing typed after takeover")
    }
}

/// A nudge of the mouse in the middle of an action (`ActionBrake.handMoved`): Superdive lets go at once, waits for the
/// hand to rest, and never presses anything where the hand left the pointer.
@Suite struct HandsNudgeTests {
    private let target = CGPoint(x: 900, y: 700)

    private func hands(_ poster: RecordingPoster, brake: ActionBrake?, speed: CursorSpeed = .slow) -> CGEventHands {
        CGEventHands(accessibility: .shared, apps: InstalledApps.shared, speed: speed, brake: brake, poster: poster,
                     pointer: { poster.pointer }, secureFocus: { false }, unaimedScroll: { poster.pointer },
                     scrollPane: { _ in nil })
    }

    private func presses(_ poster: RecordingPoster) -> [RecordingPoster.Posted] {
        poster.events.filter { $0.type == CGEventType.leftMouseDown.rawValue }
    }

    @Test func aNudgeOnTheWayDropsTheClickAndLooksAgain() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        let brake = ActionBrake()
        poster.onPost.withLock { $0 = { [poster] count in
            if count == 5 {
                poster.handAt.withLock { $0 = CGPoint(x: 200, y: 90) }
                brake.handMoved()
            }
        } }
        let began = ContinuousClock.now
        await #expect(throws: ActionHeld(handMoved: true)) {
            try await hands(poster, brake: brake).perform(.click(at: target, button: .left, count: 1))
        }
        #expect(poster.events.count == 5, "it lets go at the very next event, as for a takeover")
        #expect(presses(poster).isEmpty)
        #expect(ContinuousClock.now - began >= ActionBrake.handRest, "and doesn't look again until the hand rests")
        #expect(!brake.isEngaged)
    }

    @Test func aNudgeThatBecomesATakeoverPausesAtOnce() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 10, y: 10))
        let brake = ActionBrake()
        poster.onPost.withLock { $0 = { count in if count == 5 { brake.handMoved() } } }
        let acting = Task { [target] in
            try await hands(poster, brake: brake).perform(.click(at: target, button: .left, count: 1))
        }
        while brake.nudges == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        brake.engage()
        await #expect(throws: ActionInterrupted(partial: false)) { try await acting.value }
        #expect(poster.events.count == 5)
    }

    @Test func nothingStartsWhileTheHandMoves() async throws {
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake, speed: .instant)
        brake.handMoved()
        await #expect(throws: ActionHeld(handMoved: true)) {
            try await hands.perform(.click(at: target, button: .left, count: 1))
        }
        brake.handMoved()
        await #expect(throws: ActionHeld(handMoved: true)) { try await hands.perform(.scroll(.down, at: nil)) }
        #expect(poster.events.isEmpty)
        // Keys don't use the pointer: they wait for the hand, then go.
        brake.handMoved()
        let began = ContinuousClock.now
        try await hands.perform(.keys(KeyChord(key: "return")))
        #expect(ContinuousClock.now - began >= ActionBrake.handRest)
        #expect(poster.events.count == 2)
        // And with the hand at rest, a click goes through as ever.
        try await hands.perform(.click(at: target, button: .left, count: 1))
        #expect(presses(poster).map(\.location) == [target])
    }

    @Test func typingWaitsForTheHandAndGoesOnWhereItWas() async throws {
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        poster.onPost.withLock { $0 = { count in if count == 6 { brake.handMoved() } } }
        let began = ContinuousClock.now
        try await hands(poster, brake: brake).perform(.type("hello there!", into: nil))
        #expect(ContinuousClock.now - began >= ActionBrake.handRest)
        let typed = poster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.text).joined()
        #expect(typed == "hello there!", "every character once")
    }

    @Test func thePointerIsCheckedRightBeforeTheButtonGoesDown() async {
        // The hand moved it just after the last glide step, and the event tap hasn't said so yet.
        let poster = RecordingPoster(pointer: CGPoint(x: 880, y: 700))
        poster.onPost.withLock { $0 = { [poster] _ in
            if poster.events.last?.location == CGPoint(x: 900, y: 700) {
                poster.handAt.withLock { $0 = CGPoint(x: 960, y: 640) }
            }
        } }
        for brake in [ActionBrake(), nil] {
            await #expect(throws: ActionHeld(handMoved: true)) {
                try await hands(poster, brake: brake).perform(.click(at: target, button: .left, count: 1))
            }
            await #expect(throws: ActionHeld(handMoved: true)) {
                try await hands(poster, brake: brake).perform(.drag([CGPoint(x: 900, y: 700), CGPoint(x: 100, y: 100)]))
            }
        }
        #expect(presses(poster).isEmpty, "no click where a hand has the pointer")
    }

    @Test func aRestingHandsTremorIsPutRight() async throws {
        let poster = RecordingPoster(pointer: CGPoint(x: 880, y: 700))
        poster.onPost.withLock { $0 = { [poster] count in
            if poster.events.last?.location == CGPoint(x: 900, y: 700), poster.count(of: .leftMouseDown) == 0, count < 100 {
                poster.handAt.withLock { $0 = CGPoint(x: 904, y: 703) }
            }
        } }
        try await hands(poster, brake: ActionBrake()).perform(.click(at: target, button: .left, count: 1))
        #expect(presses(poster).map(\.location) == [target])
        let before = poster.events.prefix { $0.type != CGEventType.leftMouseDown.rawValue }
        #expect(before.last?.type == CGEventType.mouseMoved.rawValue && before.last?.location == target, "aimed again first")
    }

    @Test func aPointerThatNeverComesIsPressedOnTheSecondTry() async throws {
        // A game holds the pointer in the middle of its window: looking again once is right, for ever is not.
        let poster = RecordingPoster(pointer: CGPoint(x: 400, y: 300))
        poster.pointerFollows.withLock { $0 = false }
        let hands = hands(poster, brake: ActionBrake(), speed: .instant)
        await #expect(throws: ActionHeld(handMoved: true)) {
            try await hands.perform(.click(at: target, button: .left, count: 1))
        }
        #expect(presses(poster).isEmpty)
        try await hands.perform(.click(at: target, button: .left, count: 1))
        #expect(presses(poster).map(\.location) == [target])
    }

    @Test func aDoubleClicksSecondHalfIsAimedAgain() async throws {
        let poster = RecordingPoster(pointer: CGPoint(x: 880, y: 700))
        let brake = ActionBrake()
        poster.onPost.withLock { $0 = { [poster] _ in
            if poster.count(of: .leftMouseUp) == 1, poster.events.last?.type == CGEventType.leftMouseUp.rawValue {
                poster.handAt.withLock { $0 = CGPoint(x: 915, y: 690) }
                brake.handMoved()
            }
        } }
        try await hands(poster, brake: brake).perform(.click(at: target, button: .left, count: 2))
        #expect(presses(poster).map(\.location) == [target, target])
        #expect(presses(poster).map(\.clickState) == [1, 2])
        let second = poster.events.lastIndex { $0.type == CGEventType.leftMouseDown.rawValue }!
        #expect(poster.events[second - 1].type == CGEventType.mouseMoved.rawValue)
        #expect(poster.events[second - 1].location == target)
    }

    @Test func aNudgeDuringADragLetsGoAndPauses() async {
        let poster = RecordingPoster(pointer: CGPoint(x: 100, y: 100))
        let brake = ActionBrake()
        poster.onPost.withLock { $0 = { [poster] _ in
            if poster.count(of: .leftMouseDragged) == 3 { brake.handMoved() }
        } }
        await #expect(throws: ActionInterrupted(partial: true, handMoved: true)) {
            try await hands(poster, brake: brake).perform(.drag([CGPoint(x: 100, y: 100), CGPoint(x: 700, y: 500)]))
        }
        #expect(poster.count(of: .leftMouseDragged) == 3)
        #expect(poster.events.last?.type == CGEventType.leftMouseUp.rawValue, "the button never stays down")
        #expect(poster.events.last?.location == poster.events.dropLast().last?.location, "where the drag got to")
    }

    @Test func aScrollEndsItsGestureAndGoesOnOnceTheHandRests() async throws {
        let undisturbed = RecordingPoster(pointer: CGPoint(x: 300, y: 300))
        try await hands(undisturbed, brake: ActionBrake()).perform(.scroll(.down, at: nil))
        let ticks = undisturbed.events.filter { $0.scrollDelta != 0 }.count
        let poster = RecordingPoster(pointer: CGPoint(x: 300, y: 300))
        let brake = ActionBrake()
        poster.onPost.withLock { $0 = { [poster] count in
            if count == 3 {
                poster.handAt.withLock { $0 = CGPoint(x: 340, y: 300) }
                brake.handMoved()
            }
        } }
        try await hands(poster, brake: brake).perform(.scroll(.down, at: nil))
        let wheel = poster.events.filter { $0.type == CGEventType.scrollWheel.rawValue }
        #expect(wheel.prefix(5).map(\.scrollPhase) == [1, 2, 2, 4, 1], "the gesture ends, and another begins")
        #expect(wheel.last?.scrollPhase == 4)
        #expect(wheel.filter { $0.scrollDelta != 0 }.count == ticks, "as far in all as with no nudge")
        #expect(wheel.allSatisfy { $0.location == CGPoint(x: 300, y: 300) }, "all of it where it was aimed")
        let move = poster.events.first { $0.type == CGEventType.mouseMoved.rawValue }
        #expect(move?.location == CGPoint(x: 300, y: 300), "the pointer is back before it goes on")
    }

    @Test func stopDuringTheWaitEndsItAtOnce() async {
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        brake.handMoved(at: .now + .seconds(60))
        let acting = Task { try await hands(poster, brake: brake).perform(.keys(KeyChord(key: "return"))) }
        try? await Task.sleep(for: .milliseconds(30))
        acting.cancel()
        await #expect(throws: CancellationError.self) { try await acting.value }
        #expect(poster.events.isEmpty)
    }

    @Test func tenClicksWithANudgeInEachAllLandOnTheirTargets() async throws {
        // The live check, without the screen: whoever drives Hands aims again after each hold, as the Pilot does.
        let poster = RecordingPoster(pointer: .zero)
        let brake = ActionBrake()
        let hands = hands(poster, brake: brake, speed: .fast)
        let nudged = Mutex(Set<Int>())
        let current = Mutex(0)
        poster.onPost.withLock { $0 = { [poster] _ in
            let index = current.withLock { $0 }
            guard poster.events.last?.type == CGEventType.mouseMoved.rawValue, nudged.withLock({ $0.insert(index).inserted })
            else { return }
            poster.handAt.withLock { $0 = CGPoint(x: 5 + index * 3, y: 700) }
            brake.handMoved()
        } }
        let targets: [CGPoint] = (0..<10).map { index in
            let row = index % 3
            return CGPoint(x: 100 + index * 90, y: 120 + row * 200)
        }
        var holds = 0
        for (index, point) in targets.enumerated() {
            current.withLock { $0 = index }
            while true {
                do {
                    try await hands.perform(.click(at: point, button: .left, count: 1))
                    break
                } catch is ActionHeld {
                    holds += 1
                }
            }
        }
        #expect(holds == 10)
        #expect(presses(poster).map(\.location) == targets)
        #expect(!brake.isEngaged, "never paused")
    }
}
