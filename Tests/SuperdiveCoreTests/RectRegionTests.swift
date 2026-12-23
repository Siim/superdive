import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct RectRegionTests {
    let window = CGRect(x: 100, y: 100, width: 200, height: 100)
    let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    /// Pieces never overlap each other or any occluder.
    func expectDisjoint(_ pieces: [CGRect], avoiding occluders: [CGRect] = [], sourceLocation: SourceLocation = #_sourceLocation) {
        for (i, a) in pieces.enumerated() {
            #expect(a.width > 0 && a.height > 0, sourceLocation: sourceLocation)
            for b in pieces[(i + 1)...] {
                let overlap = a.intersection(b)
                #expect(overlap.isNull || overlap.width <= 0 || overlap.height <= 0, "\(a) overlaps \(b)",
                        sourceLocation: sourceLocation)
            }
            for hole in occluders {
                let overlap = a.intersection(hole)
                #expect(overlap.isNull || overlap.width <= 0 || overlap.height <= 0, "\(a) is under \(hole)",
                        sourceLocation: sourceLocation)
            }
        }
    }

    @Test func fullyVisibleWhenNothingIsAbove() {
        #expect(RectRegion.visible(window: window, occluders: [], screens: [screen]) == [window])
    }

    @Test func fullyCovered() {
        let cover = CGRect(x: 50, y: 50, width: 400, height: 400)
        #expect(RectRegion.visible(window: window, occluders: [cover], screens: [screen]).isEmpty)
        // Exactly the same rectangle covers it too.
        #expect(RectRegion.visible(window: window, occluders: [window], screens: [screen]).isEmpty)
    }

    @Test func partlyCovered() {
        // The right half is under another window.
        let cover = CGRect(x: 200, y: 0, width: 500, height: 500)
        let visible = RectRegion.visible(window: window, occluders: [cover], screens: [screen])
        #expect(visible == [CGRect(x: 100, y: 100, width: 100, height: 100)])
        // A hole in the middle leaves a frame of four pieces.
        let middle = CGRect(x: 150, y: 125, width: 100, height: 50)
        let ring = RectRegion.visible(window: window, occluders: [middle], screens: [screen])
        #expect(ring.count == 4)
        #expect(RectRegion.area(ring) == CGFloat(200 * 100 - 100 * 50))
        expectDisjoint(ring, avoiding: [middle])
        #expect(!RectRegion.contains(ring, CGPoint(x: 200, y: 150)))
        #expect(RectRegion.contains(ring, CGPoint(x: 110, y: 110)))
        #expect(RectRegion.bounds(ring) == window)
    }

    @Test func disjointOccludersChangeNothing() {
        let elsewhere = [CGRect(x: 600, y: 600, width: 100, height: 100), CGRect(x: 0, y: 0, width: 50, height: 50)]
        #expect(RectRegion.visible(window: window, occluders: elsewhere, screens: [screen]) == [window])
        // Touching edges don't overlap.
        let touching = CGRect(x: 300, y: 100, width: 100, height: 100)
        #expect(RectRegion.visible(window: window, occluders: [touching], screens: [screen]) == [window])
    }

    @Test func offScreenPartsAreNotVisible() {
        // Half below the bottom edge of the only screen.
        let low = CGRect(x: 100, y: 1067, width: 200, height: 100)
        #expect(RectRegion.visible(window: low, occluders: [], screens: [screen]) == [CGRect(x: 100, y: 1067, width: 200, height: 50)])
        // Entirely off screen.
        let gone = CGRect(x: 3000, y: 100, width: 200, height: 100)
        #expect(RectRegion.visible(window: gone, occluders: [], screens: [screen]).isEmpty)
        // Spanning two screens side by side, with the second one's left half covered.
        let second = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        let spanning = CGRect(x: 1628, y: 100, width: 200, height: 100)
        let cover = CGRect(x: 1728, y: 0, width: 50, height: 1080)
        let visible = RectRegion.visible(window: spanning, occluders: [cover], screens: [screen, second])
        #expect(RectRegion.area(visible) == CGFloat(100 * 100 + 50 * 100))
        expectDisjoint(visible, avoiding: [cover])
    }

    @Test func manySmallOccluders() {
        // A 10 × 5 grid of 10 × 10 windows over the 200 × 100 window, none overlapping each other.
        var holes: [CGRect] = []
        for column in 0..<10 {
            for row in 0..<5 {
                holes.append(CGRect(x: 100 + Double(column) * 20 + 5, y: 100 + Double(row) * 20 + 5, width: 10, height: 10))
            }
        }
        let visible = RectRegion.visible(window: window, occluders: holes, screens: [screen])
        #expect(abs(RectRegion.area(visible) - (200 * 100 - 50 * 100)) < 0.001)
        expectDisjoint(visible, avoiding: holes)
        // Overlapping occluders count once.
        let overlapping = [CGRect(x: 100, y: 100, width: 100, height: 100), CGRect(x: 150, y: 100, width: 100, height: 100)]
        let rest = RectRegion.visible(window: window, occluders: overlapping, screens: [screen])
        #expect(rest == [CGRect(x: 250, y: 100, width: 50, height: 100)])
    }

    @Test func subtractingFromNothingIsNothing() {
        #expect(RectRegion.subtract([CGRect(x: 0, y: 0, width: 1, height: 1)], from: [.zero]).isEmpty)
        #expect(RectRegion.subtract([], from: [window]) == [window])
        #expect(RectRegion.bounds([]) == nil)
    }
}
