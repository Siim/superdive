import CoreGraphics
import Testing
@testable import SkycloneMac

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

    @Test func doubleEscapeWithin600ms() {
        var filter = TakeoverFilter()
        #expect(filter.handle(key(escape, at: 10.0)) == .ignore, "the first Escape is not a takeover")
        #expect(filter.handle(key(escape, at: 10.6)) == .doubleEscape)
        // A third Escape starts over.
        #expect(filter.handle(key(escape, at: 10.7)) == .ignore)
    }

    @Test func slowEscapesDontStop() {
        var filter = TakeoverFilter()
        #expect(filter.handle(key(escape, at: 1.0)) == .ignore)
        #expect(filter.handle(key(escape, at: 1.61)) == .ignore)
        #expect(filter.handle(key(escape, at: 2.0)) == .doubleEscape, "the late one re-armed the stop")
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

    @Test func eventMaskCoversTheEvents() {
        for type in [CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown, .flagsChanged] {
            #expect(TakeoverMonitor.eventMask & (CGEventMask(1) << CGEventMask(type.rawValue)) != 0)
        }
        #expect(TakeoverMonitor.eventMask & (CGEventMask(1) << CGEventMask(CGEventType.keyUp.rawValue)) == 0)
    }
}
