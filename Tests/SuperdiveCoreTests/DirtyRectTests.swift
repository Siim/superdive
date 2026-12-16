import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct DirtyRectTests {
    private func expectRectApproxEqual(
        _ actual: CGRect?,
        _ expected: CGRect,
        tolerance: CGFloat = 1e-6,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let actual else {
            Issue.record("Expected rect \(expected), got nil", sourceLocation: sourceLocation)
            return
        }
        #expect(abs(actual.minX - expected.minX) <= tolerance, "minX \(actual.minX) != \(expected.minX)", sourceLocation: sourceLocation)
        #expect(abs(actual.minY - expected.minY) <= tolerance, "minY \(actual.minY) != \(expected.minY)", sourceLocation: sourceLocation)
        #expect(abs(actual.width - expected.width) <= tolerance, "width \(actual.width) != \(expected.width)", sourceLocation: sourceLocation)
        #expect(abs(actual.height - expected.height) <= tolerance, "height \(actual.height) != \(expected.height)", sourceLocation: sourceLocation)
    }

    @Test func emptyMaskAndInvalidDisplayFrameReturnNil() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let empty = CellChangeMask()
        #expect(empty.dirtyBoundingRect(in: display) == nil)

        var single = CellChangeMask()
        single.set(column: 10, row: 10)
        #expect(single.dirtyBoundingRect(in: .zero) == nil)
        #expect(single.dirtyBoundingRect(in: .null) == nil)
        #expect(single.dirtyBoundingRect(in: CGRect(x: 0, y: 0, width: 0, height: 1000)) == nil)
        #expect(single.dirtyBoundingRect(in: CGRect(x: 0, y: 0, width: 1600, height: 0)) == nil)
        #expect(single.dirtyBoundingRect(in: CGRect(x: 0, y: 0, width: -100, height: 1000)) == nil)
        #expect(single.dirtyBoundingRect(in: CGRect(x: 0, y: 0, width: 1600, height: -50)) == nil)
    }

    @Test func singleCellMappingPaddingAndEdgeClamping() {
        // 1600 / 64 = 25 pt/col, 1000 / 40 = 25 pt/row; default padding 0.04 => 64 pt X, 40 pt Y.
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)

        // Interior cell (10, 12): raw [250..275, 300..325].
        var interior = CellChangeMask()
        interior.set(column: 10, row: 12)
        expectRectApproxEqual(
            interior.dirtyBoundingRect(in: display, paddingFraction: 0),
            CGRect(x: 250, y: 300, width: 25, height: 25)
        )
        expectRectApproxEqual(
            interior.dirtyBoundingRect(in: display),
            CGRect(x: 250 - 64, y: 300 - 40, width: 25 + 128, height: 25 + 80)
        )

        // Top-left corner cell (0, 0): raw [0..25, 0..25] -> clamped at minX=0, minY=0.
        var topLeft = CellChangeMask()
        topLeft.set(column: 0, row: 0)
        let topLeftRect = topLeft.dirtyBoundingRect(in: display)
        expectRectApproxEqual(topLeftRect, CGRect(x: 0, y: 0, width: 25 + 64, height: 25 + 40))
        #expect(topLeftRect?.minX == display.minX)
        #expect(topLeftRect?.minY == display.minY)

        // Bottom-right corner cell (63, 39): raw [1575..1600, 975..1000] -> clamped at maxX=1600, maxY=1000.
        var bottomRight = CellChangeMask()
        bottomRight.set(column: 63, row: 39)
        let bottomRightRect = bottomRight.dirtyBoundingRect(in: display)
        expectRectApproxEqual(
            bottomRightRect,
            CGRect(x: 1575 - 64, y: 975 - 40, width: 25 + 64, height: 25 + 40)
        )
        #expect(bottomRightRect?.maxX == display.maxX)
        #expect(bottomRightRect?.maxY == display.maxY)

        // Large padding clamps cleanly to exact displayFrame.
        #expect(interior.dirtyBoundingRect(in: display, paddingFraction: 1.0) == display)
    }

    @Test func multiRegionUnionAndFormUnionBoundingBox() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)

        var maskA = CellChangeMask()
        maskA.set(column: 4, row: 6)   // x: 100..125, y: 150..175
        maskA.set(column: 20, row: 15) // overlapping cell

        var maskB = CellChangeMask()
        maskB.set(column: 20, row: 15) // duplicate with maskA
        maskB.set(column: 48, row: 30) // x: 1200..1225, y: 750..775

        var combined = maskA
        combined.formUnion(maskB)

        // 3 unique cells across both masks.
        #expect(combined.changedCount == 3)
        #expect(combined.isChanged(column: 4, row: 6))
        #expect(combined.isChanged(column: 20, row: 15))
        #expect(combined.isChanged(column: 48, row: 30))

        // Spanning col 4...48 (x: 100..1225), row 6...30 (y: 150..775), plus pad (64, 40).
        expectRectApproxEqual(
            combined.dirtyBoundingRect(in: display, paddingFraction: 0),
            CGRect(x: 100, y: 150, width: 1125, height: 625)
        )
        expectRectApproxEqual(
            combined.dirtyBoundingRect(in: display),
            CGRect(x: 100 - 64, y: 150 - 40, width: 1125 + 128, height: 625 + 80)
        )

        // Unioning an empty mask preserves existing bits and count.
        combined.formUnion(CellChangeMask())
        #expect(combined.changedCount == 3)
    }

    @Test func nonZeroDisplayFrameOriginWithNegativeCoordinates() {
        // Secondary display positioned to the left and slightly above the main display.
        // 1920 / 64 = 30 pt/col, 1080 / 40 = 27 pt/row; padding 0.04 => 76.8 pt X, 43.2 pt Y.
        let secondary = CGRect(x: -1920, y: -200, width: 1920, height: 1080)

        // Interior cell (10, 10): raw x = -1920 + 300 = -1620..-1590, y = -200 + 270 = 70..97.
        var interior = CellChangeMask()
        interior.set(column: 10, row: 10)
        expectRectApproxEqual(
            interior.dirtyBoundingRect(in: secondary, paddingFraction: 0),
            CGRect(x: -1620, y: 70, width: 30, height: 27)
        )
        expectRectApproxEqual(
            interior.dirtyBoundingRect(in: secondary),
            CGRect(x: -1620 - 76.8, y: 70 - 43.2, width: 30 + 153.6, height: 27 + 86.4)
        )

        // Top-left cell (0, 0) clamps to (-1920, -200).
        var topLeft = CellChangeMask()
        topLeft.set(column: 0, row: 0)
        let topLeftRect = topLeft.dirtyBoundingRect(in: secondary)
        expectRectApproxEqual(topLeftRect, CGRect(x: -1920, y: -200, width: 30 + 76.8, height: 27 + 43.2))
        #expect(topLeftRect?.minX == secondary.minX)
        #expect(topLeftRect?.minY == secondary.minY)

        // Bottom-right cell (63, 39) clamps to (0, 880).
        var bottomRight = CellChangeMask()
        bottomRight.set(column: 63, row: 39)
        let bottomRightRect = bottomRight.dirtyBoundingRect(in: secondary)
        expectRectApproxEqual(
            bottomRightRect,
            CGRect(x: -30 - 76.8, y: 853 - 43.2, width: 30 + 76.8, height: 27 + 43.2)
        )
        #expect(bottomRightRect?.maxX == secondary.maxX)
        #expect(bottomRightRect?.maxY == secondary.maxY)
    }

    @Test func changeHistoryDirtyRectReturnsNilWhenUnchanged() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        var history = ChangeHistory(capacity: 16)

        // Empty history returns nil.
        #expect(history.dirtyRect(since: 0, in: display) == nil)

        // Quiet frames return nil.
        history.record(FrameChangeRecord(sequence: 1, displayFrame: display, changedCells: CellChangeMask()))
        history.record(FrameChangeRecord(sequence: 2, displayFrame: display, changedCells: CellChangeMask()))
        #expect(history.dirtyRect(since: 0, in: display) == nil)
        #expect(history.dirtyRect(since: 1, in: display) == nil)
        #expect(history.dirtyRect(since: 2, in: display) == nil)

        // After a change at seq 3, querying since 3 (with quiet seq 4) returns nil.
        var mask3 = CellChangeMask()
        mask3.set(column: 12, row: 8)
        history.record(FrameChangeRecord(sequence: 3, displayFrame: display, changedCells: mask3))
        history.record(FrameChangeRecord(sequence: 4, displayFrame: display, changedCells: CellChangeMask()))
        #expect(history.dirtyRect(since: 3, in: display) == nil)
        #expect(history.dirtyRect(since: 4, in: display) == nil)
        #expect(history.dirtyRect(since: 2, in: .zero) == nil)
    }

    @Test func changeHistoryDirtyRectCombinesMultipleFrames() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        var history = ChangeHistory(capacity: 16)

        history.record(FrameChangeRecord(sequence: 1, displayFrame: display, changedCells: CellChangeMask()))

        var mask2 = CellChangeMask()
        mask2.set(column: 4, row: 6) // x: 100..125, y: 150..175
        history.record(FrameChangeRecord(sequence: 2, displayFrame: display, changedCells: mask2))

        history.record(FrameChangeRecord(sequence: 3, displayFrame: display, changedCells: CellChangeMask()))

        var mask4 = CellChangeMask()
        mask4.set(column: 40, row: 28) // x: 1000..1025, y: 700..725
        history.record(FrameChangeRecord(sequence: 4, displayFrame: display, changedCells: mask4))

        // Since seq 1: unions frame 2 and frame 4 (cols 4...40 => x: 100..1025, rows 6...28 => y: 150..725).
        expectRectApproxEqual(
            history.dirtyRect(since: 1, in: display, paddingFraction: 0),
            CGRect(x: 100, y: 150, width: 925, height: 575)
        )
        expectRectApproxEqual(
            history.dirtyRect(since: 1, in: display),
            CGRect(x: 100 - 64, y: 150 - 40, width: 925 + 128, height: 575 + 80)
        )

        // Since seq 0 before wrap: also returns the union of frames 2 and 4 (not full display).
        expectRectApproxEqual(
            history.dirtyRect(since: 0, in: display),
            CGRect(x: 100 - 64, y: 150 - 40, width: 925 + 128, height: 575 + 80)
        )

        // Since seq 2: includes only frame 4 (excludes frame 2).
        expectRectApproxEqual(
            history.dirtyRect(since: 2, in: display),
            CGRect(x: 1000 - 64, y: 700 - 40, width: 25 + 128, height: 25 + 80)
        )

        // Since seq 4: nothing changed afterwards.
        #expect(history.dirtyRect(since: 4, in: display) == nil)
    }

    @Test func changeHistoryDirtyRectReturnsFullDisplayAfterDisplaySwitch() {
        let primary = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let secondary = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        var history = ChangeHistory(capacity: 16)

        var mask1 = CellChangeMask()
        mask1.set(column: 10, row: 10)
        history.record(FrameChangeRecord(sequence: 1, displayFrame: primary, changedCells: mask1))
        history.record(FrameChangeRecord(sequence: 2, displayFrame: primary, changedCells: CellChangeMask()))

        // Explicit display switch at sequence 3.
        history.recordDisplaySwitch(atSequence: 3, newDisplayFrame: secondary)
        #expect(history.dirtyRect(since: 1, in: secondary) == secondary)
        #expect(history.dirtyRect(since: 2, in: secondary) == secondary)

        // Quiet frame after switch at sequence 4 leaves queries since 3 clean.
        history.record(FrameChangeRecord(sequence: 4, displayFrame: secondary, changedCells: CellChangeMask()))
        #expect(history.dirtyRect(since: 3, in: secondary) == nil)
        #expect(history.dirtyRect(since: 2, in: secondary) == secondary)

        // Localized change on the new display at sequence 5 maps cleanly onto `secondary`.
        var mask5 = CellChangeMask()
        mask5.set(column: 20, row: 20) // x: -1920 + 600 = -1320..-1290, y: 540..567
        history.record(FrameChangeRecord(sequence: 5, displayFrame: secondary, changedCells: mask5))
        expectRectApproxEqual(
            history.dirtyRect(since: 3, in: secondary, paddingFraction: 0),
            CGRect(x: -1320, y: 540, width: 30, height: 27)
        )
        #expect(history.dirtyRect(since: 2, in: secondary) == secondary)

        // Implicit display switch detected via differing `entry.displayFrame` at sequence 6.
        history.record(FrameChangeRecord(sequence: 6, displayFrame: primary, changedCells: CellChangeMask()))
        #expect(history.dirtyRect(since: 5, in: primary) == primary)
        #expect(history.dirtyRect(since: 6, in: primary) == nil)
    }

    @Test func changeHistoryDirtyRectReturnsFullDisplayAfterRingBufferWrap() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        var history = ChangeHistory(capacity: 4)

        var mask2 = CellChangeMask()
        mask2.set(column: 8, row: 8)

        history.record(FrameChangeRecord(sequence: 1, displayFrame: display, changedCells: CellChangeMask()))
        history.record(FrameChangeRecord(sequence: 2, displayFrame: display, changedCells: mask2))
        history.record(FrameChangeRecord(sequence: 3, displayFrame: display, changedCells: CellChangeMask()))
        history.record(FrameChangeRecord(sequence: 4, displayFrame: display, changedCells: CellChangeMask()))

        // Ring buffer is full (4/4) but has not wrapped yet: seq 1 still resolves to mask2's rect.
        expectRectApproxEqual(
            history.dirtyRect(since: 1, in: display, paddingFraction: 0),
            CGRect(x: 200, y: 200, width: 25, height: 25)
        )

        // Recording frames 5 and 6 evicts frames 1 and 2; entries now retain [3, 4, 5, 6].
        history.record(FrameChangeRecord(sequence: 5, displayFrame: display, changedCells: CellChangeMask()))
        var mask6 = CellChangeMask()
        mask6.set(column: 32, row: 20) // x: 800..825, y: 500..525
        history.record(FrameChangeRecord(sequence: 6, displayFrame: display, changedCells: mask6))

        // Sequences older than oldest retained entry (3) return full displayFrame.
        #expect(history.dirtyRect(since: 1, in: display) == display)
        #expect(history.dirtyRect(since: 2, in: display) == display)

        // Sequences still within the retained ring buffer return exact localized dirty rect.
        expectRectApproxEqual(
            history.dirtyRect(since: 3, in: display, paddingFraction: 0),
            CGRect(x: 800, y: 500, width: 25, height: 25)
        )
        #expect(history.dirtyRect(since: 6, in: display) == nil)
    }
}
