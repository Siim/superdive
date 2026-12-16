import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct EyesChangeGridTests {
    /// Creates a synthetic 8-bit luma plane with explicit row stride padding (`bytesPerRow > width`).
    private func makeLumaBuffer(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        fill: UInt8,
        paintRect: CGRect? = nil,
        paintValue: UInt8 = 0
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xAA, count: height * bytesPerRow) // sentinel in padding bytes
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            for y in 0..<height {
                memset(base.advanced(by: y * bytesPerRow), Int32(fill), width)
            }
            if let rect = paintRect {
                let x0 = max(0, Int(rect.minX))
                let x1 = min(width, Int(rect.maxX))
                let y0 = max(0, Int(rect.minY))
                let y1 = min(height, Int(rect.maxY))
                if x0 < x1, y0 < y1 {
                    let count = x1 - x0
                    for y in y0..<y1 {
                        memset(base.advanced(by: y * bytesPerRow + x0), Int32(paintValue), count)
                    }
                }
            }
        }
        return bytes
    }

    @Test func samplesLumaPlaneWithStridePaddingAndDetectsLocalizedDiff() {
        let w = 1568
        let h = 1018
        let stride = 1600 // 32 bytes padding per row, like IOSurface alignment

        let bufA = makeLumaBuffer(width: w, height: h, bytesPerRow: stride, fill: 40)
        // Mutate a 160x120 block in the bottom-right quadrant (x: 1100..1260, y: 700..820)
        let mutatedPx = CGRect(x: 1100, y: 700, width: 160, height: 120)
        let bufB = makeLumaBuffer(width: w, height: h, bytesPerRow: stride, fill: 40, paintRect: mutatedPx, paintValue: 220)

        let gridA = bufA.withUnsafeBufferPointer {
            LumaGrid.sample(lumaPlane: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
        }
        let gridB = bufB.withUnsafeBufferPointer {
            LumaGrid.sample(lumaPlane: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
        }

        // Uniform buffer must sample exact luma value everywhere (ignoring padding sentinel 0xAA).
        #expect(gridA.cells.allSatisfy { $0 == 40 })
        #expect(gridA.diff(from: gridA).isEmpty)

        // Sub-threshold luma shift (delta = 2 < threshold 4) must report zero changed cells.
        let bufNoise = makeLumaBuffer(width: w, height: h, bytesPerRow: stride, fill: 42)
        let gridNoise = bufNoise.withUnsafeBufferPointer {
            LumaGrid.sample(lumaPlane: $0.baseAddress!, width: w, height: h, bytesPerRow: stride)
        }
        #expect(gridNoise.diff(from: gridA, lumaThreshold: 4).isEmpty)

        // Localized mutation must flip only cells overlapping `mutatedPx`.
        let diff = gridB.diff(from: gridA)
        #expect(diff.changedCount > 0)
        #expect(diff.changedCount < 60) // ~6x5 cells ≈ 30 cells

        let displayFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let mutatedPoints = EyesGeometry.pixelsToRect(mutatedPx, displayFrame: displayFrame, pixelSize: CGSize(width: w, height: h))
        let topLeftPoints = CGRect(x: 20, y: 20, width: 300, height: 200)

        #expect(diff.intersects(region: mutatedPoints, in: displayFrame))
        #expect(!diff.intersects(region: topLeftPoints, in: displayFrame))
    }

    @Test func changeHistoryRetains48FramesSupportsRegionQueriesDirtyRectsAndEviction() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        var history = ChangeHistory(capacity: 48)

        // Frame 1: quiet initial frame
        history.record(FrameChangeRecord(sequence: 1, displayFrame: display, changedCells: CellChangeMask()))
        #expect(!history.hasChanged(in: nil, since: 1))

        // Frame 2: change in cell (2, 2) -> top-left region
        var mask2 = CellChangeMask()
        mask2.set(column: 2, row: 2)
        history.record(FrameChangeRecord(sequence: 2, displayFrame: display, changedCells: mask2))

        let topLeft = CGRect(x: 40, y: 40, width: 60, height: 60)
        let bottomRight = CGRect(x: 1300, y: 800, width: 200, height: 150)

        #expect(history.hasChanged(in: nil, since: 1))
        #expect(history.hasChanged(in: topLeft, since: 1))
        #expect(!history.hasChanged(in: bottomRight, since: 1))
        #expect(!history.hasChanged(in: nil, since: 2))

        // Frame 3: localized dirtyRect with 0 luma delta (e.g., isoluminant color change in bottom-right)
        let localizedDirty = CGRect(x: 1350, y: 840, width: 50, height: 30)
        history.record(
            FrameChangeRecord(sequence: 3, displayFrame: display, changedCells: CellChangeMask(), dirtyRects: [localizedDirty])
        )
        #expect(history.hasChanged(in: bottomRight, since: 2))
        #expect(!history.hasChanged(in: topLeft, since: 2))

        // Frame 4: full-screen redundant repaint with 0 luma delta should NOT falsely trigger region change
        history.record(
            FrameChangeRecord(sequence: 4, displayFrame: display, changedCells: CellChangeMask(), dirtyRects: [display])
        )
        #expect(!history.hasChanged(in: topLeft, since: 3))
        #expect(!history.hasChanged(in: bottomRight, since: 3))

        // Push 60 quiet frames to evict frames 1..4 from the 48-frame ring buffer.
        for seq in UInt64(5)...UInt64(64) {
            history.record(FrameChangeRecord(sequence: seq, displayFrame: display, changedCells: CellChangeMask()))
        }
        #expect(history.count == 48)

        // Per-cell fallback must still remember frame 2 changed top-left since sequence 1,
        // while reporting no change since sequence 4.
        #expect(history.hasChanged(in: topLeft, since: 1))
        #expect(!history.hasChanged(in: topLeft, since: 4))
        #expect(history.hasChanged(in: bottomRight, since: 2))
        #expect(!history.hasChanged(in: bottomRight, since: 4))

        // Display switch at sequence 65 invalidates prior sequences everywhere.
        let otherDisplay = CGRect(x: 1600, y: 0, width: 2560, height: 1440)
        history.recordDisplaySwitch(atSequence: 65, newDisplayFrame: otherDisplay)
        #expect(history.hasChanged(in: topLeft, since: 64))
        #expect(history.hasChanged(in: nil, since: 64))
        #expect(!history.isQuiet(since: 64))

        // Quiet frame after display switch makes `isQuiet(since: 65)` true.
        history.record(FrameChangeRecord(sequence: 66, displayFrame: otherDisplay, changedCells: CellChangeMask()))
        #expect(history.isQuiet(since: 65))
    }

    @Test func filtersCaretSizedAndOversizedDirtyRectsAndIgnoresDirtyOnlyOnWholeScreen() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        var history = ChangeHistory(capacity: 48)
        history.record(FrameChangeRecord(sequence: 1, displayFrame: display, changedCells: CellChangeMask()))

        // Caret-sized dirty rects (`min(w, h) <= 6 && w * h < 250`) must be ignored completely.
        let caret = CGRect(x: 300, y: 200, width: 2, height: 18)
        let thickCaret = CGRect(x: 320, y: 200, width: 6, height: 40) // area 240 < 250
        let caretRegion = CGRect(x: 280, y: 180, width: 80, height: 80)
        history.record(
            FrameChangeRecord(sequence: 2, displayFrame: display, changedCells: CellChangeMask(), dirtyRects: [caret, thickCaret])
        )
        #expect(!history.hasChanged(in: caretRegion, since: 1))
        #expect(!history.hasChanged(in: nil, since: 1))
        #expect(history.lastAnyChangeSequence == 0)

        // Dirty rect >= 15% of display area (320,000 / 1,600,000 = 20%) with zero luma diff is ignored.
        let oversized = CGRect(x: 0, y: 0, width: 800, height: 400)
        history.record(
            FrameChangeRecord(sequence: 3, displayFrame: display, changedCells: CellChangeMask(), dirtyRects: [oversized])
        )
        #expect(!history.hasChanged(in: CGRect(x: 50, y: 50, width: 100, height: 100), since: 1))
        #expect(!history.hasChanged(in: nil, since: 1))

        // Localized non-caret dirty rect (< 15%) with 0 luma delta triggers region query (isoluminant update),
        // but must NOT trigger whole-screen query (`region == nil`) or advance `lastAnyChangeSequence`.
        let isoluminant = CGRect(x: 1350, y: 840, width: 50, height: 30)
        let bottomRight = CGRect(x: 1300, y: 800, width: 200, height: 150)
        history.record(
            FrameChangeRecord(sequence: 4, displayFrame: display, changedCells: CellChangeMask(), dirtyRects: [isoluminant])
        )
        #expect(history.hasChanged(in: bottomRight, since: 1))
        #expect(!history.hasChanged(in: nil, since: 1))
        #expect(history.lastAnyChangeSequence == 0)
    }

    @Test func abaBlinkIsNeutralizedWhileRealPixelDiffIsPreserved() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        var history = ChangeHistory(capacity: 48)

        let gridA = LumaGrid(repeating: 40)
        var gridB = gridA
        gridB.cells[10 * LumaGrid.columns + 10] = 220 // blink cell (10, 10) -> x: 250..275, y: 250..275
        var gridC = gridA
        gridC.cells[30 * LumaGrid.columns + 50] = 220 // real change cell (50, 30) -> x: 1250..1275, y: 750..775

        let blinkRegion = CGRect(x: 245, y: 245, width: 35, height: 35)
        let buttonRegion = CGRect(x: 1245, y: 745, width: 35, height: 35)

        // Frame 1 (baseline A) -> Frame 2 (blink on B) -> Frame 3 (blink off A)
        history.record(FrameChangeRecord(sequence: 1, displayFrame: display, changedCells: CellChangeMask(), grid: gridA))
        history.record(FrameChangeRecord(sequence: 2, displayFrame: display, changedCells: gridB.diff(from: gridA), grid: gridB))
        history.record(FrameChangeRecord(sequence: 3, displayFrame: display, changedCells: gridA.diff(from: gridB), grid: gridA))

        #expect(!history.hasChanged(in: nil, since: 1))
        #expect(!history.hasChanged(in: blinkRegion, since: 1))

        // Frame 4 (real change C) -> Frame 5 (quiet C)
        history.record(FrameChangeRecord(sequence: 4, displayFrame: display, changedCells: gridC.diff(from: gridA), grid: gridC))
        history.record(FrameChangeRecord(sequence: 5, displayFrame: display, changedCells: CellChangeMask(), grid: gridC))

        #expect(history.hasChanged(in: nil, since: 1))
        #expect(history.hasChanged(in: buttonRegion, since: 1))
        #expect(!history.hasChanged(in: blinkRegion, since: 1))
        #expect(!history.hasChanged(in: nil, since: 4))
    }

    @Test func coarseBoundingDirtyRectWithLocalizedLumaChangeDoesNotPoisonUnrelatedRegion() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        var history = ChangeHistory(capacity: 48)
        history.record(FrameChangeRecord(sequence: 1, displayFrame: display, changedCells: CellChangeMask()))

        // Luma changed only in cell (2, 2) (x: 50..75, y: 50..75), while Chromium reports a coarse bounding
        // dirty rect (< 15% of display) spanning across an unrelated button at (320, 240).
        var changedMask = CellChangeMask()
        changedMask.set(column: 2, row: 2)
        let coarseChromiumDirty = CGRect(x: 40, y: 40, width: 400, height: 300) // 120k < 240k (15%)
        history.record(
            FrameChangeRecord(sequence: 2, displayFrame: display, changedCells: changedMask, dirtyRects: [coarseChromiumDirty])
        )

        let changedButton = CGRect(x: 50, y: 50, width: 40, height: 30)
        let unrelatedButton = CGRect(x: 320, y: 240, width: 60, height: 40)
        #expect(history.hasChanged(in: changedButton, since: 1))
        #expect(!history.hasChanged(in: unrelatedButton, since: 1))
    }
}
