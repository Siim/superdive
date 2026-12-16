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
            var text: String
        }

        let entries = Mutex<[Entry]>([])
        private let start: CGPoint

        init(start: CGPoint = .zero) { self.start = start }

        func post(_ event: CGEvent) {
            var length = 0
            var units = [UniChar](repeating: 0, count: 24)
            event.keyboardGetUnicodeString(maxStringLength: 24, actualStringLength: &length, unicodeString: &units)
            entries.withLock {
                $0.append(Entry(type: event.type.rawValue, location: event.location,
                                keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                                text: String(utf16CodeUnits: units, count: length)))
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
            // After the glide steps (interval 1/120 s), the click sleeps are clickHold, multiClickGap, clickHold.
            let nonGlide = sleeps.durations.dropFirst(max(0, poster.count(of: .mouseMoved) - 1))
            clickSleeps[speed] = Array(nonGlide)
        }

        #expect(moveCounts[.deliberate]! > moveCounts[.balanced]!)
        #expect(moveCounts[.balanced]! > moveCounts[.fast]!)
        #expect(moveCounts[.fast] == 1, "fast jumps straight to the target")

        for speed in ActionSpeed.allCases {
            let expected = speed.pacing(reduceMotion: false)
            #expect(clickSleeps[speed] == [expected.clickHold, expected.multiClickGap, expected.clickHold], "\(speed)")
        }

        // Reduce Motion disables pointer glide animation while keeping deliberate click hold & double-click pacing.
        let (reducedHands, reducedPoster, reducedSleeps) = makeHands(actionSpeed: .deliberate, start: start, reduceMotion: true)
        try await reducedHands.perform(.click(at: target, button: .left, count: 2))
        #expect(reducedPoster.count(of: .mouseMoved) == 1, "Reduce Motion skips pointer glide")
        #expect(reducedSleeps.durations == [ActionPacing.deliberate.clickHold,
                                            ActionPacing.deliberate.multiClickGap,
                                            ActionPacing.deliberate.clickHold])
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
}
