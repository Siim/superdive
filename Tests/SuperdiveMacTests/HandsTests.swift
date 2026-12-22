import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

@Suite struct KeyCodeTests {
    @Test func everyKnownKeyHasACode() {
        for key in KeyChord.knownKeys {
            #expect(KeyCodes.code(for: key) != nil, "no key code for \(key)")
        }
    }

    @Test func codesAreUnique() {
        let codes = Array(KeyCodes.table.values)
        #expect(Set(codes).count == codes.count)
    }

    @Test(arguments: [
        ("a", 0x00), ("z", 0x06), ("q", 0x0C), ("m", 0x2E), ("0", 0x1D), ("1", 0x12), ("9", 0x19),
        ("return", 0x24), ("tab", 0x30), ("space", 0x31), ("delete", 0x33), ("escape", 0x35),
        ("forwarddelete", 0x75), ("left", 0x7B), ("right", 0x7C), ("down", 0x7D), ("up", 0x7E),
        ("home", 0x73), ("end", 0x77), ("pageup", 0x74), ("pagedown", 0x79),
        ("f1", 0x7A), ("f5", 0x60), ("f12", 0x6F), ("-", 0x1B), ("/", 0x2C), ("`", 0x32), ("\\", 0x2A),
    ] as [(String, Int)])
    func ansiCodes(key: String, code: Int) {
        #expect(KeyCodes.code(for: key) == CGKeyCode(code))
    }

    @Test func chordFlags() throws {
        let chord = try #require(KeyChord(parsing: "cmd+shift+n"))
        let (code, flags) = try #require(KeyCodes.resolve(chord))
        #expect(code == 0x2D)
        #expect(flags == [.maskCommand, .maskShift])
        #expect(KeyCodes.flags(for: [.control, .option, .function]) == [.maskControl, .maskAlternate, .maskSecondaryFn])
    }

    @Test func arrowsCarryKeypadAndFn() throws {
        let (_, flags) = try #require(KeyCodes.resolve(KeyChord(modifiers: [.command], key: "up")))
        #expect(flags == [.maskCommand, .maskNumericPad, .maskSecondaryFn])
        #expect(KeyCodes.intrinsicFlags(for: "f3") == .maskSecondaryFn)
        #expect(KeyCodes.intrinsicFlags(for: "f") == [])
        #expect(KeyCodes.intrinsicFlags(for: "return") == [])
    }

    @Test func unknownKeyIsNil() {
        #expect(KeyCodes.resolve(KeyChord(key: "f13")) == nil)
    }

    @Test func everyModifierHasAKey() {
        for modifier in KeyModifier.allCases { #expect(KeyCodes.modifierKeys[modifier] != nil) }
    }
}

@Suite struct TextChunkTests {
    private func strings(_ pieces: [TypingPiece]) -> [String] {
        pieces.map { $0.string ?? "⏎" }
    }

    @Test func shortTextIsOneChunk() {
        #expect(TextChunker.pieces("hello") == [.text(Array("hello".utf16))])
        #expect(TextChunker.pieces("").isEmpty)
    }

    @Test func longTextSplitsAt20Units() {
        let text = String(repeating: "abcdefghij", count: 5)
        let pieces = TextChunker.pieces(text)
        #expect(strings(pieces) == ["abcdefghijabcdefghij", "abcdefghijabcdefghij", "abcdefghij"])
    }

    @Test func newlinesBecomeReturnPresses() {
        #expect(strings(TextChunker.pieces("one\ntwo\r\nthree\r")) == ["one", "⏎", "two", "⏎", "three", "⏎"])
        #expect(TextChunker.pieces("\n\n") == [.returnKey, .returnKey])
    }

    @Test func emojiAreNeverSplit() {
        // 19 ASCII units, then a 2-unit emoji: the emoji must move whole to the next chunk.
        let text = String(repeating: "x", count: 19) + "😀" + "y"
        let pieces = TextChunker.pieces(text)
        #expect(strings(pieces) == [String(repeating: "x", count: 19), "😀y"])
        for piece in pieces {
            guard case .text(let units) = piece else { continue }
            #expect(units.count <= 20)
            #expect(!UTF16.isLeadSurrogate(units.last!), "chunk ends inside a surrogate pair")
            #expect(String(validating: units, as: UTF16.self) != nil)
        }
    }

    @Test func manyEmojiRoundTrip() {
        let text = String(repeating: "👍🏽🇪🇪é", count: 12)
        let pieces = TextChunker.pieces(text)
        #expect(pieces.compactMap(\.string).joined() == text)
        for piece in pieces {
            guard case .text(let units) = piece else { continue }
            #expect(units.count <= 20)
            #expect(String(validating: units, as: UTF16.self) != nil)
        }
    }

    @Test func graphemeLongerThanAChunkSplitsOnScalars() {
        // A five-person ZWJ sequence with skin tones is one grapheme of 24 UTF-16 units: split on scalars,
        // never inside a surrogate pair.
        let family = "👩🏽\u{200D}👩🏽\u{200D}👧🏽\u{200D}👦🏽\u{200D}👦🏽"
        #expect(family.count == 1)
        #expect(family.utf16.count == 24)
        let pieces = TextChunker.pieces(family)
        #expect(pieces.count == 2)
        #expect(pieces.compactMap(\.string).joined() == family)
        for piece in pieces {
            guard case .text(let units) = piece else { continue }
            #expect(units.count <= 20)
            #expect(String(validating: units, as: UTF16.self) != nil)
        }
    }
}

@Suite struct CursorPathTests {
    @Test func easeOutShape() {
        #expect(CursorPath.easeOut(0) == 0)
        #expect(CursorPath.easeOut(1) == 1)
        #expect(CursorPath.easeOut(-1) == 0)
        #expect(CursorPath.easeOut(2) == 1)
        #expect(CursorPath.easeOut(0.5) > 0.5, "ease-out covers more than half the way by half time")
        var last = 0.0
        for step in 1...100 {
            let value = CursorPath.easeOut(Double(step) / 100)
            #expect(value >= last)
            last = value
        }
    }

    @Test func instantIsOnePoint() {
        let end = CGPoint(x: 400, y: 300)
        #expect(CursorPath.points(from: .zero, to: end, duration: .zero) == [end])
        #expect(CursorSpeed.instant.duration(forDistance: 2000) == .zero)
    }

    @Test func animatedPathAt120Hz() throws {
        let start = CGPoint(x: 100, y: 100)
        let end = CGPoint(x: 1100, y: 600)
        let path = CursorPath.points(from: start, to: end, duration: .milliseconds(100))
        #expect(path.count == 12)
        #expect(path.last == end)
        // Steps shrink: ease-out decelerates.
        let first = hypot(path[0].x - start.x, path[0].y - start.y)
        let lastStep = hypot(path[11].x - path[10].x, path[11].y - path[10].y)
        #expect(first > lastStep * 5)
        // On the straight line between the ends.
        for point in path {
            #expect(abs((point.y - start.y) * 1000 - (point.x - start.x) * 500) < 0.01)
        }
    }

    @Test func speedDurations() {
        #expect(CursorSpeed.fast.duration(forDistance: 0.5) == .zero)
        #expect(CursorSpeed.fast.duration(forDistance: 100) <= .milliseconds(100))
        #expect(CursorSpeed.fast.duration(forDistance: 5000) == .milliseconds(100))
        #expect(CursorSpeed.slow.duration(forDistance: 1500) == .milliseconds(600))
        #expect(CursorSpeed.slow.duration(forDistance: 200) >= .milliseconds(450))
    }

    @Test func strokeSamplesAreEvenAndEndExactly() {
        let corner = CGPoint(x: 60, y: 0), end = CGPoint(x: 60, y: 60)
        let stroke = CursorPath.stroke(through: [.zero, corner, end], spacing: 6)
        #expect(stroke.count == 20)
        #expect(stroke.contains(corner))
        #expect(stroke.last == end)
        let gaps = zip([CGPoint.zero] + stroke, stroke).map { hypot($1.x - $0.x, $1.y - $0.y) }
        #expect(gaps.allSatisfy { $0 <= 6 + 1e-9 })
        // Short strokes still get several events; long ones stay under about 1.5 s at 120 Hz.
        #expect(CursorPath.stroke(through: [.zero, CGPoint(x: 4, y: 0)]).count >= 6)
        #expect(CursorPath.stroke(through: [.zero, CGPoint(x: 3000, y: 0)]).count <= 180)
        let zigzag = (0...31).map { CGPoint(x: Double($0) * 100, y: $0.isMultiple(of: 2) ? 0 : 100) }
        #expect(CursorPath.stroke(through: zigzag).count <= 180)
    }

    @Test func eventTagIsStable() {
        #expect(SuperdiveEventTag == 0x5C1D_C10E)
    }
}

@Suite struct PressTests {
    private struct NoApps: AppCatalog { func appNames() async -> [String] { [] } }

    @Test func aPressThatMayNotClickDoesNothingWhereAccessibilityCannotPress() async throws {
        // An element Accessibility no longer knows (evicted from the registry). Its frame is empty, so the click an
        // ordinary press falls back to refuses instead of posting anything: that shows the fallback is reached. A
        // re-fire's press (`clickIfFails: false`) never gets there.
        let gone = UIElement(id: 1, snapshot: .max, role: "AXButton", label: "Next", frame: .zero, actions: ["AXPress"])
        let hands = CGEventHands(accessibility: AXAccessibility(), apps: NoApps())
        await #expect(throws: SuperdiveError.refused("That control is gone from the screen.")) {
            try await hands.perform(.press(gone))
        }
        try await hands.perform(.press(gone, clickIfFails: false))
    }
}

@Suite struct HandsActionPacingTests {
    private struct NoApps: AppCatalog { func appNames() async -> [String] { [] } }

    private final class CapturingPoster: EventPoster {
        struct Entry: Sendable {
            var type: UInt32
            var location: CGPoint
            var keyCode: Int64
            var flags: UInt64
            var text: String
            var delta: CGPoint
            var scrollDelta: Int64
            var scrollPhase: Int64
        }

        let entries = Mutex<[Entry]>([])
        private let start: CGPoint

        init(start: CGPoint = .zero) { self.start = start }

        func post(_ event: CGEvent) {
            var length = 0
            var units = [UniChar](repeating: 0, count: 24)
            event.keyboardGetUnicodeString(maxStringLength: 24, actualStringLength: &length, unicodeString: &units)
            entries.withLock {
                $0.append(Entry(
                    type: event.type.rawValue,
                    location: event.location,
                    keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                    flags: event.flags.rawValue,
                    text: String(utf16CodeUnits: units, count: length),
                    delta: CGPoint(x: Double(event.getIntegerValueField(.mouseEventDeltaX)),
                                   y: Double(event.getIntegerValueField(.mouseEventDeltaY))),
                    scrollDelta: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                    scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase)
                ))
            }
        }

        var events: [Entry] { entries.withLock { $0 } }

        var pointer: CGPoint {
            let mouse: Set<UInt32> = [CGEventType.mouseMoved.rawValue, CGEventType.leftMouseDown.rawValue,
                                      CGEventType.leftMouseUp.rawValue]
            return events.last { mouse.contains($0.type) }?.location ?? start
        }

        func count(of type: CGEventType) -> Int { events.filter { $0.type == type.rawValue }.count }
    }

    private final class SleepRecorder: Sendable {
        private let stored = Mutex<[Duration]>([])
        func record(_ duration: Duration) { stored.withLock { $0.append(duration) } }
        var durations: [Duration] { stored.withLock { $0 } }
    }

    private func makeHands(
        actionSpeed: ActionSpeed,
        start: CGPoint = .zero,
        reduceMotion: Bool = false
    ) -> (hands: CGEventHands, poster: CapturingPoster, sleeps: SleepRecorder) {
        let poster = CapturingPoster(start: start)
        let sleeps = SleepRecorder()
        let hands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: actionSpeed,
            brake: nil,
            poster: poster,
            pointer: { poster.pointer },
            reduceMotion: { reduceMotion },
            pause: { duration in sleeps.record(duration) },
            secureFocus: { false }
        )
        return (hands, poster, sleeps)
    }

    @Test func defaultActionSpeedIsBalancedAndLegacyCursorSpeedRoundTrips() {
        let hands = CGEventHands(accessibility: AXAccessibility(), apps: NoApps())
        #expect(hands.actionSpeed == .balanced)
        #expect(hands.speed == .fast)
        #expect(hands.clickHold == ActionPacing.balanced.clickHold)

        for speed in ActionSpeed.allCases {
            #expect(ActionSpeed(cursorSpeed: CursorSpeed(actionSpeed: speed)) == speed)
        }
        #expect(ActionSpeed(cursorSpeed: .slow) == .deliberate)
        #expect(ActionSpeed(cursorSpeed: .fast) == .balanced)
        #expect(ActionSpeed(cursorSpeed: .instant) == .fast)
    }

    @Test func glideStepsAndClickHoldFollowActionSpeedAndHonorReduceMotion() async throws {
        let start = CGPoint(x: 10, y: 10)
        let target = CGPoint(x: 1010, y: 10) // 1000 pt

        var moveCounts: [ActionSpeed: Int] = [:]
        var clickSleeps: [ActionSpeed: [Duration]] = [:]

        for speed in ActionSpeed.allCases {
            let (hands, poster, sleeps) = makeHands(actionSpeed: speed, start: start, reduceMotion: false)
            try await hands.perform(.click(at: target, button: .left, count: 2))
            moveCounts[speed] = poster.count(of: .mouseMoved)
            // After the glide steps (interval 1/120 s), the click sleeps are postMoveDwell, clickHold, multiClickGap, clickHold.
            let nonGlide = sleeps.durations.dropFirst(max(0, poster.count(of: .mouseMoved) - 1))
            clickSleeps[speed] = Array(nonGlide)
        }

        #expect(moveCounts[.deliberate]! > moveCounts[.balanced]!)
        #expect(moveCounts[.balanced]! > moveCounts[.fast]!)
        #expect(moveCounts[.fast] == 1, "fast jumps straight to the target")

        #expect(ActionPacing.deliberate.postMoveDwell == .milliseconds(12))
        #expect(ActionPacing.balanced.postMoveDwell == .milliseconds(6))
        #expect(ActionPacing.fast.postMoveDwell == .milliseconds(5))
        #expect(ActionPacing.fast.clickHold == .milliseconds(12))
        #expect(ActionPacing.balanced.glideBase == .milliseconds(20))
        #expect(ActionPacing.balanced.glideMax == .milliseconds(45))
        #expect(ActionPacing.balanced.typingInterval == .milliseconds(2))
        #expect(ActionPacing.balanced.interKeyDelay == .milliseconds(2))
        #expect(ActionPacing.balanced.keyTapDuration == .milliseconds(6))

        for speed in ActionSpeed.allCases {
            let expected = speed.pacing(reduceMotion: false)
            #expect(clickSleeps[speed] == [expected.postMoveDwell, expected.clickHold, expected.multiClickGap, expected.clickHold],
                    "\(speed)")
        }

        // Reduce Motion disables pointer glide animation while keeping deliberate post-move dwell & click pacing.
        let (reducedHands, reducedPoster, reducedSleeps) = makeHands(actionSpeed: .deliberate, start: start, reduceMotion: true)
        try await reducedHands.perform(.click(at: target, button: .left, count: 2))
        #expect(reducedPoster.count(of: .mouseMoved) == 1, "Reduce Motion skips pointer glide")
        #expect(reducedSleeps.durations == [ActionPacing.deliberate.postMoveDwell,
                                            ActionPacing.deliberate.clickHold,
                                            ActionPacing.deliberate.multiClickGap,
                                            ActionPacing.deliberate.clickHold])
    }

    @Test func clickPostMoveDwellOnlyRunsWhenPointerMovedAndRespectsBrake() async throws {
        let target = CGPoint(x: 400, y: 300)

        // Already over target (distance <= 0.5): no move and no postMoveDwell.
        let (stillHands, stillPoster, stillSleeps) = makeHands(actionSpeed: .balanced, start: target)
        try await stillHands.perform(.click(at: target, button: .left, count: 1))
        #expect(stillPoster.count(of: .mouseMoved) == 0)
        #expect(stillSleeps.durations == [ActionPacing.balanced.clickHold])

        // Moved to target: sleeps postMoveDwell after mouseMoved and before leftMouseDown; engaging brake during the
        // dwell prevents mouseDown from landing.
        let poster = CapturingPoster(start: CGPoint(x: 100, y: 100))
        let brake = ActionBrake()
        let dwellRecorded = Mutex<Bool>(false)
        let hands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: brake,
            poster: poster,
            pointer: { poster.pointer },
            pause: { duration in
                if duration == ActionPacing.fast.postMoveDwell {
                    dwellRecorded.withLock { $0 = true }
                    #expect(poster.count(of: .mouseMoved) == 1)
                    #expect(poster.count(of: .leftMouseDown) == 0)
                    brake.engage()
                }
            },
            secureFocus: { false }
        )
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await hands.perform(.click(at: target, button: .left, count: 1))
        }
        #expect(dwellRecorded.withLock { $0 })
        #expect(poster.count(of: .leftMouseDown) == 0, "brake during postMoveDwell keeps the click from landing")
    }

    @Test func mouseEventsHaveCleanFlagsAccurateDeltasAndNotifySyntheticPointer() async throws {
        let start = CGPoint(x: 20, y: 30)
        let target = CGPoint(x: 120, y: 80)
        let poster = CapturingPoster(start: start)
        let notified = Mutex<[CGPoint]>([])
        let hands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: nil,
            poster: poster,
            pointer: { poster.pointer },
            pause: { _ in },
            secureFocus: { false },
            onSyntheticPointer: { point in notified.withLock { $0.append(point) } }
        )
        try await hands.perform(.click(at: target, button: .left, count: 1))

        let events = poster.events
        #expect(events.count == 3, "mouseMoved, leftMouseDown, leftMouseUp")
        #expect(events.allSatisfy { $0.flags == 0 }, "synthetic mouse events never inherit stale modifier flags")
        #expect(events[0].type == CGEventType.mouseMoved.rawValue)
        #expect(events[0].delta == CGPoint(x: 100, y: 50), "mouseMoved carries accurate delta from previous position")
        #expect(notified.withLock { $0 } == [target, target, target])

        // Animated balanced glide reports non-zero incremental deltas on mouseMoved steps.
        let glidePoster = CapturingPoster(start: start)
        let glideNotified = Mutex<[CGPoint]>([])
        let glideHands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .balanced,
            brake: nil,
            poster: glidePoster,
            pointer: { glidePoster.pointer },
            pause: { _ in },
            secureFocus: { false }
        )
        glideHands.onSyntheticPointer = { point in glideNotified.withLock { $0.append(point) } }
        try await glideHands.move(to: target)
        let moves = glidePoster.events.filter { $0.type == CGEventType.mouseMoved.rawValue }
        #expect(moves.count > 1)
        #expect(moves.allSatisfy { $0.flags == 0 })
        #expect(moves.first!.delta.x > 0 && moves.first!.delta.y > 0)
        #expect(glideNotified.withLock { $0 } == moves.map(\.location))
    }

    @Test func clickActivationTargetPIDOnlyActivatesNonFrontmostNormalLayerWindows() async throws {
        let ownPID: Int32 = 10
        let frontPID: Int32 = 100
        let bgPID: Int32 = 200
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

        let ownOverlay = WindowRecord(id: 1, pid: ownPID, layer: Int(CGWindowLevelForKey(.screenSaverWindow)),
                                      bounds: screen, ownerName: "Superdive")
        let cursor = WindowRecord(id: 2, pid: 1, layer: VisibleArea.cursorLayer,
                                  bounds: CGRect(x: 900, y: 400, width: 32, height: 32), ownerName: "Window Server")
        let dock = WindowRecord(id: 3, pid: 70, layer: TakeoverMonitor.dockLayer, bounds: screen, ownerName: "Dock")
        let notifCenter = WindowRecord(id: 4, pid: 71, layer: 25, bounds: screen, ownerName: "Notification Center")
        let menuBar = WindowRecord(id: 5, pid: 72, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1728, height: 24),
                                   ownerName: "Window Server")
        let popover = WindowRecord(id: 6, pid: frontPID, layer: 101,
                                   bounds: CGRect(x: 820, y: 120, width: 180, height: 140), ownerName: "Safari")
        let transparent = WindowRecord(id: 7, pid: 73, layer: 0, bounds: screen, alpha: 0, ownerName: "Hidden")
        let frontWindow = WindowRecord(id: 8, pid: frontPID, layer: 0,
                                       bounds: CGRect(x: 0, y: 24, width: 700, height: 900), ownerName: "Safari")
        let bgWindow = WindowRecord(id: 9, pid: bgPID, layer: 0,
                                    bounds: CGRect(x: 400, y: 0, width: 900, height: 900), ownerName: "Notes")
        let windows = [ownOverlay, cursor, dock, notifCenter, menuBar, popover, transparent, frontWindow, bgWindow]

        // Exposed area of background normal-layer window -> returns bgPID.
        #expect(CGEventHands.clickActivationTargetPID(
            at: CGPoint(x: 950, y: 450), in: windows, frontmostPID: frontPID, ownPID: ownPID, screens: [screen]
        ) == bgPID)
        // Frontmost window -> nil (already frontmost).
        #expect(CGEventHands.clickActivationTargetPID(
            at: CGPoint(x: 500, y: 450), in: windows, frontmostPID: frontPID, ownPID: ownPID, screens: [screen]
        ) == nil)
        // Menu bar (layer >= 24) above bgWindow -> nil (never touch menu bar).
        #expect(CGEventHands.clickActivationTargetPID(
            at: CGPoint(x: 900, y: 12), in: windows, frontmostPID: frontPID, ownPID: ownPID, screens: [screen]
        ) == nil)
        // Popover / open menu (layer > 0) above bgWindow -> nil (never dismiss popover by activating window behind).
        #expect(CGEventHands.clickActivationTargetPID(
            at: CGPoint(x: 900, y: 180), in: windows, frontmostPID: frontPID, ownPID: ownPID, screens: [screen]
        ) == nil)
        // Empty desktop strip -> nil.
        #expect(CGEventHands.clickActivationTargetPID(
            at: CGPoint(x: 1600, y: 500), in: windows, frontmostPID: frontPID, ownPID: ownPID, screens: [screen]
        ) == nil)

        // End-to-end click activation ordering: activates bgPID BEFORE posting any mouse event.
        let server = FakeWindowServer()
        server.screenRects = [screen]
        server.frontmost = frontPID
        server.windows = windows
        let poster = CapturingPoster(start: CGPoint(x: 100, y: 100))
        let activated = Mutex<[(pid: Int32, eventsBefore: Int)]>([])
        let hands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: nil,
            poster: poster,
            pointer: { poster.pointer },
            pause: { _ in },
            secureFocus: { false },
            clickWindowServer: server,
            ownPID: ownPID,
            activatePID: { pid in
                activated.withLock { $0.append((pid, poster.events.count)) }
                server.frontmost = pid
            }
        )
        try await hands.perform(.click(at: CGPoint(x: 950, y: 450), button: .left, count: 1))
        let calls = activated.withLock { $0 }
        #expect(calls.count == 1 && calls[0].pid == bgPID && calls[0].eventsBefore == 0)

        // Clicking the menu bar does not trigger activation.
        server.frontmost = frontPID
        try await hands.perform(.click(at: CGPoint(x: 900, y: 12), button: .left, count: 1))
        #expect(activated.withLock { $0 }.count == 1)
    }

    @Test func typeIntoAlreadyFocusedEditableFieldCapsFocusWaitAt5ms() async throws {
        let fieldFrame = CGRect(x: 100, y: 200, width: 400, height: 30)
        let insideField = CGPoint(x: 250, y: 215)
        let editableField = UIElement(id: 1, snapshot: 1, role: "AXTextField", label: "Message", frame: fieldFrame)
        let groupElement = UIElement(id: 2, snapshot: 1, role: "AXGroup", label: "Panel", frame: fieldFrame)

        func runFocusPoll(before: UIElement) async throws -> [Duration] {
            let poster = CapturingPoster(start: insideField)
            let clock = Mutex<ContinuousClock.Instant>(.now)
            let slept = Mutex<[Duration]>([])
            let hands = CGEventHands(
                accessibility: AXAccessibility(),
                apps: NoApps(),
                actionSpeed: .fast,
                brake: nil,
                poster: poster,
                pointer: { poster.pointer },
                pause: { _ in },
                secureFocus: { false },
                focusedElement: { before },
                now: { clock.withLock { $0 } },
                sleep: { duration in
                    clock.withLock { $0 += duration }
                    slept.withLock { $0.append(duration) }
                }
            )
            try await hands.perform(.type("hi", into: insideField))
            return slept.withLock { $0 }
        }

        let editableSleeps = try await runFocusPoll(before: editableField)
        #expect(editableSleeps.reduce(.zero, +) == CGEventHands.sameEditableFieldFocusPollTimeout)
        #expect(editableSleeps == [.milliseconds(3), .milliseconds(2)],
                "3 ms + 2 ms = 5 ms cap when clicking inside already-focused editable field")

        let nonEditableSleeps = try await runFocusPoll(before: groupElement)
        #expect(nonEditableSleeps.reduce(.zero, +) == CGEventHands.focusPollTimeout)
        #expect(nonEditableSleeps.count == 14, "non-editable role keeps full 40 ms cap (13 × 3 ms + 1 ms)")
    }

    @Test func scrollTopAndBottomPollsEvery10msAndExitsEarlyOnceAtEnd() async throws {
        let list = CGPoint(x: 500, y: 400)
        let endCode = Int64(KeyCodes.code(for: "end")!)
        let downCode = Int64(KeyCodes.code(for: "down")!)
        let homeCode = Int64(KeyCodes.code(for: "home")!)

        // Scroll to bottom: pane reaches 1.0 after 1 poll (10 ms) -> exits early without pressing cmd+down.
        let fastPoster = CapturingPoster(start: list)
        let fastClock = Mutex<ContinuousClock.Instant>(.now)
        let fastSlept = Mutex<[Duration]>([])
        let fastReads = Mutex(0)
        let fastHands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: nil,
            poster: fastPoster,
            pointer: { fastPoster.pointer },
            pause: { _ in },
            secureFocus: { false },
            scrollPane: { _ in
                let call = fastReads.withLock { count -> Int in count += 1; return count }
                // Call 1: pre-End check (0.5). Call 2: first post-End poll (still 0.5). Call 3: after 10 ms (1.0).
                return ScrollPane(position: call <= 2 ? 0.5 : 1.0, holdsFocus: true)
            },
            now: { fastClock.withLock { $0 } },
            sleep: { duration in
                fastClock.withLock { $0 += duration }
                fastSlept.withLock { $0.append(duration) }
            }
        )
        try await fastHands.perform(.scroll(.bottom, at: list))
        #expect(fastSlept.withLock { $0 } == [.milliseconds(10)])
        let fastKeys = fastPoster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.keyCode)
        #expect(fastKeys == [endCode], "reached bottom early so cmd+down is not needed")

        // Scroll to bottom when End doesn't move it: polls up to 60 ms, then falls back to cmd+down.
        let fallbackPoster = CapturingPoster(start: list)
        let fallbackClock = Mutex<ContinuousClock.Instant>(.now)
        let fallbackSlept = Mutex<[Duration]>([])
        let fallbackHands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: nil,
            poster: fallbackPoster,
            pointer: { fallbackPoster.pointer },
            pause: { _ in },
            secureFocus: { false },
            scrollPane: { _ in ScrollPane(position: 0.5, holdsFocus: true) },
            now: { fallbackClock.withLock { $0 } },
            sleep: { duration in
                fallbackClock.withLock { $0 += duration }
                fallbackSlept.withLock { $0.append(duration) }
            }
        )
        try await fallbackHands.perform(.scroll(.bottom, at: list))
        #expect(fallbackSlept.withLock { $0 } == Array(repeating: .milliseconds(10), count: 6))
        let fallbackKeys = fallbackPoster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.keyCode)
        #expect(fallbackKeys.contains(endCode) && fallbackKeys.contains(downCode))

        // Scroll to top exits immediately at <= 0.01 without sleeping.
        let topPoster = CapturingPoster(start: list)
        let topSlept = Mutex<[Duration]>([])
        let topHands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: nil,
            poster: topPoster,
            pointer: { topPoster.pointer },
            pause: { _ in },
            secureFocus: { false },
            scrollPane: { _ in ScrollPane(position: 0.005, holdsFocus: true) },
            now: { .now },
            sleep: { duration in topSlept.withLock { $0.append(duration) } }
        )
        try await topHands.perform(.scroll(.top, at: list))
        #expect(topSlept.withLock { $0 }.isEmpty)
        #expect(topPoster.events.filter { $0.type == CGEventType.keyDown.rawValue }.map(\.keyCode) == [homeCode])
    }

    @Test func matchAppURLUsesRunningBundleNamesAndCacheBeforeScanningFolders() {
        let t3URL = URL(fileURLWithPath: "/Applications/T3 Code (Nightly).app")
        let safariURL = URL(fileURLWithPath: "/Applications/Safari.app")
        let newAppURL = URL(fileURLWithPath: "/Applications/FreshApp.app")
        let running = [
            CGEventHands.RunningAppRecord(localizedName: "T3 Code", bundleName: "T3 Code (Nightly)", bundleURL: t3URL),
        ]

        // Running app hit via localizedName AND via bundle filename avoids folder scan completely.
        var scanCalls = 0
        for query in ["T3 Code", "T3 Code Nightly", "T3 Code (Nightly)"] {
            let found = CGEventHands.matchAppURL(
                query: query,
                running: running,
                catalogNames: ["Safari"],
                cachedURL: { _ in nil },
                scanFolders: { scanCalls += 1; return [:] }
            )
            #expect(found == t3URL, "\(query)")
        }
        #expect(scanCalls == 0)

        // Cached catalog hit avoids folder scan completely.
        let cachedHit = CGEventHands.matchAppURL(
            query: "safari",
            running: running,
            catalogNames: ["Safari"],
            cachedURL: { $0 == "Safari" ? safariURL : nil },
            scanFolders: { scanCalls += 1; return [:] }
        )
        #expect(cachedHit == safariURL)
        #expect(scanCalls == 0)

        // Cache miss falls back to scanning folders once.
        let missHit = CGEventHands.matchAppURL(
            query: "freshapp",
            running: running,
            catalogNames: ["Safari"],
            cachedURL: { _ in nil },
            scanFolders: { scanCalls += 1; return ["freshapp": newAppURL] }
        )
        #expect(missHit == newAppURL)
        #expect(scanCalls == 1)
    }

    @Test func typingAndKeyChordsHonorActionPacingWithoutAddingExtraSingleCharDelay() async throws {
        for speed in ActionSpeed.allCases {
            let expected = speed.pacing(reduceMotion: false)

            // Multi-character typing uses `typingInterval` between graphemes.
            let (typeHands, typePoster, typeSleeps) = makeHands(actionSpeed: speed)
            try await typeHands.perform(.type("abcd", into: nil))
            #expect(typePoster.events.map(\.text) == ["a", "a", "b", "b", "c", "c", "d", "d"])
            #expect(typeSleeps.durations == Array(repeating: expected.typingInterval, count: 3), "\(speed)")

            // Single-character typing (used by Pilot's `slowTypingApps` loop with `TypingPace.slowGap`) adds no extra
            // inter-character sleep inside CGEventHands, so the slow-typing list keeps its exact 20 ms cadence.
            let (singleHands, singlePoster, singleSleeps) = makeHands(actionSpeed: speed)
            try await singleHands.perform(.type("x", into: nil))
            #expect(singlePoster.events.map(\.text) == ["x", "x"])
            #expect(singleSleeps.durations.isEmpty, "\(speed)")

            // Key chords honor `interKeyDelay` between modifiers and `keyTapDuration` on the main key.
            let (chordHands, _, chordSleeps) = makeHands(actionSpeed: speed)
            try await chordHands.perform(.keys(KeyChord(modifiers: [.command, .shift], key: "n")))
            #expect(chordSleeps.durations == [expected.interKeyDelay, expected.interKeyDelay, expected.keyTapDuration],
                    "\(speed)")
        }
    }

    @Test func screenCaptureEyesAndWindowEyesUseSpeedPresetSettleQuietWindow() {
        let target = TargetWindow(app: AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 42), windowID: 7)

        var standard = ServiceSettings()
        standard.speedPreset = .default
        #expect(ScreenCaptureEyes(settings: standard).store.settleQuietDuration == .milliseconds(85))
        #expect(WindowEyes(target: target, settings: standard).settleQuietDuration == .milliseconds(85))

        var fastest = ServiceSettings()
        fastest.speedPreset = .fastest
        #expect(ScreenCaptureEyes(settings: fastest).store.settleQuietDuration == .milliseconds(40))
        #expect(WindowEyes(target: target, settings: fastest).settleQuietDuration == .milliseconds(40))

        var custom = ServiceSettings()
        custom.speedPreset = .custom
        custom.settleQuietDuration = .milliseconds(60)
        #expect(ScreenCaptureEyes(settings: custom).store.settleQuietDuration == .milliseconds(60))
        #expect(WindowEyes(target: target, settings: custom).settleQuietDuration == .milliseconds(60))
    }

    @Test func actionMoveMovesPointerWithoutClickingAndHonorsBrake() async throws {
        let start = CGPoint(x: 10, y: 20)
        let target = CGPoint(x: 610, y: 220)
        let (hands, poster, _) = makeHands(actionSpeed: .balanced, start: start)
        try await hands.perform(.move(to: target))
        #expect(poster.count(of: .mouseMoved) > 1)
        #expect(poster.count(of: .leftMouseDown) == 0 && poster.count(of: .leftMouseUp) == 0)
        #expect(poster.events.last?.location == target)

        // Invalid coordinates are rejected before posting anything.
        await #expect(throws: SuperdiveError.self) {
            try await hands.perform(.move(to: CGPoint(x: CGFloat.nan, y: 10)))
        }

        // Engaged brake stops `.move` with partial: false.
        let brake = ActionBrake()
        brake.engage()
        let brakedPoster = CapturingPoster(start: start)
        let brakedHands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: brake,
            poster: brakedPoster,
            pointer: { brakedPoster.pointer },
            pause: { _ in },
            secureFocus: { false }
        )
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await brakedHands.perform(.move(to: target))
        }
        #expect(brakedPoster.events.isEmpty)
    }

    @Test func typingUses12CharPerGraphemeThresholdAndChunksLongerText() async throws {
        let twelve = "123456789012"
        let (shortHands, shortPoster, _) = makeHands(actionSpeed: .fast)
        try await shortHands.perform(.type(twelve, into: nil))
        #expect(shortPoster.count(of: .keyDown) == 12, "12 chars stays 1 grapheme per keyDown")

        let thirteen = "1234567890123"
        let (chunkHands, chunkPoster, chunkSleeps) = makeHands(actionSpeed: .fast)
        try await chunkHands.perform(.type(thirteen, into: nil))
        #expect(chunkPoster.count(of: .keyDown) == 1, "13 chars switches to 20-unit chunking")
        #expect(chunkPoster.events.first?.text == thirteen)
        #expect(chunkSleeps.durations.isEmpty, "single chunk needs zero inter-chunk sleeps")
    }

    @Test func scrollAndDragHonorActionPacingAndOmitFinalScrollSleep() async throws {
        let origin = CGPoint(x: 200, y: 200)
        var dragCounts: [ActionSpeed: Int] = [:]

        for speed in ActionSpeed.allCases {
            let expected = speed.pacing(reduceMotion: false)

            // Standard scroll uses pacing steps, delta, and interval, omitting sleep after the final tick.
            let (scrollHands, scrollPoster, scrollSleeps) = makeHands(actionSpeed: speed, start: origin)
            try await scrollHands.perform(.scroll(.down, at: origin))
            let wheel = scrollPoster.events.filter { $0.type == CGEventType.scrollWheel.rawValue }
            #expect(wheel.count == expected.scrollSteps + 1, "\(speed): ticks + ended")
            let ticks = wheel.dropLast()
            #expect(ticks.allSatisfy { $0.scrollDelta == -Int64(expected.scrollStepDelta) }, "\(speed)")
            #expect(wheel.last?.scrollPhase == 4 && wheel.last?.scrollDelta == 0)
            #expect(scrollSleeps.durations == Array(repeating: expected.scrollStepInterval, count: expected.scrollSteps - 1),
                    "\(speed): omits sleep after final scroll tick")

            // Drag uses pacing dragHold, dragDwell, dragSpacing, and dragMaxSamples.
            let (dragHands, dragPoster, dragSleeps) = makeHands(actionSpeed: speed, start: origin)
            #expect(dragHands.dragHold == expected.dragHold)
            #expect(dragHands.dragDwell == expected.dragDwell)
            try await dragHands.perform(.drag([origin, CGPoint(x: origin.x + 600, y: origin.y)]))
            let draggedCount = dragPoster.count(of: .leftMouseDragged)
            dragCounts[speed] = draggedCount
            #expect(draggedCount <= expected.dragMaxSamples, "\(speed)")
            #expect(dragSleeps.durations.first == expected.dragHold, "\(speed)")
            #expect(dragSleeps.durations.last == expected.dragDwell, "\(speed)")
        }

        #expect(dragCounts[.deliberate]! > dragCounts[.balanced]!)
        #expect(dragCounts[.balanced]! > dragCounts[.fast]!)
    }

    @Test func typeSkipsRedundantSecureFocusIPCWhenWaitForFocusChangeConfirmsNonSecureElement() async throws {
        let point = CGPoint(x: 250, y: 215)
        let subject = UIElement(id: 1, snapshot: 1, role: "AXTextField", label: "Subject",
                                frame: CGRect(x: 100, y: 150, width: 300, height: 24))
        let body = UIElement(id: 2, snapshot: 2, role: "AXTextArea", label: "Body",
                             frame: CGRect(x: 100, y: 200, width: 300, height: 120), isSecure: false)
        let secureField = UIElement(id: 3, snapshot: 3, role: "AXTextField", subrole: "AXSecureTextField",
                                    label: "Password", frame: CGRect(x: 100, y: 200, width: 300, height: 24), isSecure: true)

        let poster = CapturingPoster(start: point)
        let reads = Mutex(0)
        let secureChecks = Mutex(0)
        let hands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: nil,
            poster: poster,
            pointer: { poster.pointer },
            pause: { _ in },
            secureFocus: {
                secureChecks.withLock { $0 += 1 }
                return false
            },
            secureInputActive: { false },
            focusedElement: {
                let call = reads.withLock { c -> Int in c += 1; return c }
                return call == 1 ? subject : body
            },
            now: { .now },
            sleep: { _ in }
        )
        try await hands.perform(.type("hello", into: point))
        #expect(secureChecks.withLock { $0 } == 0,
                "non-secure element from waitForFocusChange skips redundant isSecureFocus() AX IPC")

        // When focus lands on a secure UIElement, typing is still refused immediately.
        let securePoster = CapturingPoster(start: point)
        let secureReads = Mutex(0)
        let secureHands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: nil,
            poster: securePoster,
            pointer: { securePoster.pointer },
            pause: { _ in },
            secureFocus: { false },
            secureInputActive: { false },
            focusedElement: {
                let call = secureReads.withLock { c -> Int in c += 1; return c }
                return call == 1 ? subject : secureField
            },
            now: { .now },
            sleep: { _ in }
        )
        await #expect(throws: SuperdiveError.refused("Superdive doesn't type into password fields.")) {
            try await secureHands.perform(.type("secret", into: point))
        }
        #expect(securePoster.count(of: .keyDown) == 0)
    }

    @Test func waitUntilFrontmostWakesImmediatelyOnWorkspaceActivationNotification() async throws {
        struct SendableActivation: @unchecked Sendable {
            let center: NotificationCenter
            let app: NSRunningApplication
        }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let sampleApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.processIdentifier > 0 && $0.processIdentifier != frontPID && $0.activationPolicy != .regular
        }) ?? NSWorkspace.shared.runningApplications.first(where: {
            $0.processIdentifier > 0 && $0.processIdentifier != frontPID
        }) else {
            return
        }
        let activation = SendableActivation(center: NotificationCenter(), app: sampleApp)
        let targetPID = activation.app.processIdentifier
        let poster = CapturingPoster(start: .zero)
        let hands = CGEventHands(
            accessibility: AXAccessibility(),
            apps: NoApps(),
            actionSpeed: .fast,
            brake: nil,
            poster: poster,
            pointer: { poster.pointer },
            pause: { _ in },
            secureFocus: { false },
            activationNotificationCenter: activation.center
        )

        let started = ContinuousClock.now
        let notifier = Task {
            try? await Task.sleep(for: .milliseconds(8))
            activation.center.post(
                name: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                userInfo: [NSWorkspace.applicationUserInfoKey: activation.app]
            )
        }
        defer { notifier.cancel() }

        // The timeout is far past anything a busy machine adds, so waking early can only be the notification.
        try await hands.waitUntilFrontmost(pid: targetPID, timeout: .seconds(60))
        let elapsed = started.duration(to: .now)
        #expect(elapsed < .seconds(30), "woke on workspace activation notification instead of timing out (\(elapsed))")
    }
}
