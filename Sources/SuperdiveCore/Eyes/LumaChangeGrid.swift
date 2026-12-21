import CoreGraphics
import Foundation

/// Compact 64×40 (2,560-cell) bitmask representing which cells changed between consecutive frames.
/// Stored as 40 `UInt64` words (one bit per column, 320 bytes total) for cache-hot bitwise ops.
public struct CellChangeMask: Sendable, Equatable {
    public static let columns = 64
    public static let rows = 40
    public static let cellCount = columns * rows // 2560

    /// Row-major words: bit `col` of `rows[row]` is 1 iff cell `(col, row)` changed.
    public var rowBits: [UInt64]
    public private(set) var changedCount: Int

    public init() {
        self.rowBits = Array(repeating: 0, count: Self.rows)
        self.changedCount = 0
    }

    public init(rowBits: [UInt64]) {
        precondition(rowBits.count == Self.rows, "CellChangeMask requires exactly \(Self.rows) rows")
        self.rowBits = rowBits
        var total = 0
        for word in rowBits {
            total += word.nonzeroBitCount
        }
        self.changedCount = total
    }

    public var isEmpty: Bool { changedCount == 0 }

    /// Fraction of all 2,560 cells that changed (`0.0 ... 1.0`).
    public var changedFraction: Double {
        Double(changedCount) / Double(Self.cellCount)
    }

    @inline(__always)
    public func isChanged(column: Int, row: Int) -> Bool {
        guard column >= 0, column < Self.columns, row >= 0, row < Self.rows else { return false }
        return (rowBits[row] & (UInt64(1) << UInt64(column))) != 0
    }

    public mutating func set(column: Int, row: Int) {
        guard column >= 0, column < Self.columns, row >= 0, row < Self.rows else { return }
        let bit = UInt64(1) << UInt64(column)
        if (rowBits[row] & bit) == 0 {
            rowBits[row] |= bit
            changedCount += 1
        }
    }

    /// Unions all changed cells from `other` into this mask and recalculates `changedCount`.
    public mutating func formUnion(_ other: CellChangeMask) {
        var total = 0
        for row in 0..<Self.rows {
            let combined = rowBits[row] | other.rowBits[row]
            rowBits[row] = combined
            total += combined.nonzeroBitCount
        }
        changedCount = total
    }

    /// Returns the bounding rectangle (in global CoreGraphics points on `displayFrame`) covering all set cells,
    /// expanded on each side by `paddingFraction` of `displayFrame`'s width/height and clamped cleanly to `displayFrame`.
    /// Returns `nil` when `changedCount == 0` or `displayFrame` has non-positive dimensions.
    public func dirtyBoundingRect(in displayFrame: CGRect, paddingFraction: CGFloat = 0.04) -> CGRect? {
        guard changedCount > 0, !displayFrame.isNull, displayFrame.size.width > 0, displayFrame.size.height > 0 else {
            return nil
        }

        var unionCols: UInt64 = 0
        var minRow = Self.rows
        var maxRow = -1
        for row in 0..<Self.rows {
            let word = rowBits[row]
            if word != 0 {
                if minRow == Self.rows {
                    minRow = row
                }
                maxRow = row
                unionCols |= word
            }
        }

        guard unionCols != 0, minRow <= maxRow else { return nil }

        let minCol = unionCols.trailingZeroBitCount
        let maxCol = (Self.columns - 1) - unionCols.leadingZeroBitCount

        let rawMinX = displayFrame.minX + (CGFloat(minCol) * displayFrame.width) / CGFloat(Self.columns)
        let rawMaxX = displayFrame.minX + (CGFloat(maxCol + 1) * displayFrame.width) / CGFloat(Self.columns)
        let rawMinY = displayFrame.minY + (CGFloat(minRow) * displayFrame.height) / CGFloat(Self.rows)
        let rawMaxY = displayFrame.minY + (CGFloat(maxRow + 1) * displayFrame.height) / CGFloat(Self.rows)

        let pad = max(CGFloat(0), paddingFraction)
        let padX = pad * displayFrame.width
        let padY = pad * displayFrame.height

        let minX = max(displayFrame.minX, rawMinX - padX)
        let maxX = min(displayFrame.maxX, rawMaxX + padX)
        let minY = max(displayFrame.minY, rawMinY - padY)
        let maxY = min(displayFrame.maxY, rawMaxY + padY)

        return CGRect(
            x: minX,
            y: minY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        )
    }

    /// Returns `true` if any set cell intersects `region` (in global CoreGraphics points on `displayFrame`).
    public func intersects(region: CGRect, in displayFrame: CGRect) -> Bool {
        guard changedCount > 0 else { return false }
        guard let bounds = Self.cellBounds(for: region, in: displayFrame) else { return false }
        let colMask = Self.columnMask(from: bounds.minCol, through: bounds.maxCol)
        for row in bounds.minRow...bounds.maxRow {
            if (rowBits[row] & colMask) != 0 {
                return true
            }
        }
        return false
    }

    /// Maps a global-point `region` onto the inclusive cell range `(minCol...maxCol, minRow...maxRow)`.
    /// Returns `nil` if `region` does not intersect `displayFrame`.
    public static func cellBounds(
        for region: CGRect,
        in displayFrame: CGRect
    ) -> (minCol: Int, maxCol: Int, minRow: Int, maxRow: Int)? {
        guard displayFrame.width > 0, displayFrame.height > 0 else { return nil }
        let overlap = region.standardized.intersection(displayFrame)
        guard !overlap.isNull, overlap.width > 0 || overlap.height > 0 else { return nil }

        let nx0 = (overlap.minX - displayFrame.minX) / displayFrame.width
        let nx1 = (overlap.maxX - displayFrame.minX) / displayFrame.width
        let ny0 = (overlap.minY - displayFrame.minY) / displayFrame.height
        let ny1 = (overlap.maxY - displayFrame.minY) / displayFrame.height

        let minCol = max(0, min(columns - 1, Int(floor(nx0 * Double(columns)))))
        let maxCol: Int
        if overlap.width == 0 {
            maxCol = minCol
        } else {
            maxCol = max(minCol, min(columns - 1, Int(ceil(nx1 * Double(columns))) - 1))
        }

        let minRow = max(0, min(rows - 1, Int(floor(ny0 * Double(rows)))))
        let maxRow: Int
        if overlap.height == 0 {
            maxRow = minRow
        } else {
            maxRow = max(minRow, min(rows - 1, Int(ceil(ny1 * Double(rows))) - 1))
        }

        return (minCol, maxCol, minRow, maxRow)
    }

    /// Builds a 64-bit mask with bits `minCol...maxCol` set to 1.
    @inline(__always)
    public static func columnMask(from minCol: Int, through maxCol: Int) -> UInt64 {
        let count = maxCol - minCol + 1
        if count >= 64 { return UInt64.max }
        return ((UInt64(1) << UInt64(count)) - 1) << UInt64(minCol)
    }
}

/// 64×40 average-luma thumbnail extracted directly from a 420f Y-plane (or 8-bit grayscale buffer).
public struct LumaGrid: Sendable, Equatable {
    public static let columns = CellChangeMask.columns
    public static let rows = CellChangeMask.rows
    public static let cellCount = CellChangeMask.cellCount

    /// Row-major mean 8-bit luma values (`rows * columns == 2560` bytes).
    public var cells: [UInt8]

    public init(cells: [UInt8]) {
        precondition(cells.count == Self.cellCount, "LumaGrid requires \(Self.cellCount) cells")
        self.cells = cells
    }

    public init(repeating value: UInt8) {
        self.cells = Array(repeating: value, count: Self.cellCount)
    }

    /// Downsamples an 8-bit luma plane (`width × height`, `bytesPerRow` stride) into a 64×40 cell grid.
    ///
    /// Uses a strided 4×4 sample kernel per cell (16 pixels/cell → 40,960 byte reads total)
    /// so extraction finishes in ~15–30 µs on Apple Silicon with zero heap churn beyond the 2.5 KB grid.
    public static func sample(
        lumaPlane: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> LumaGrid {
        guard width > 0, height > 0, bytesPerRow >= width else {
            return LumaGrid(repeating: 0)
        }

        var cells = [UInt8](repeating: 0, count: cellCount)
        let samplesPerAxis = 4

        // Precompute X sample offsets (64 * 4 = 256 entries) in stack temporary storage (zero heap allocation).
        withUnsafeTemporaryAllocation(of: Int.self, capacity: columns * samplesPerAxis) { xPtr in
            for col in 0..<columns {
                let x0 = (col * width) / columns
                let x1 = max(x0 + 1, ((col + 1) * width) / columns)
                let span = x1 - x0
                let base = col * samplesPerAxis
                for sx in 0..<samplesPerAxis {
                    let offset = x0 + ((sx * 2 + 1) * span) / (samplesPerAxis * 2)
                    xPtr.initializeElement(at: base + sx, to: min(offset, width - 1))
                }
            }

            cells.withUnsafeMutableBufferPointer { dst in
                for row in 0..<rows {
                    let y0 = (row * height) / rows
                    let y1 = max(y0 + 1, ((row + 1) * height) / rows)
                    let spanY = y1 - y0

                    let py0 = min(y0 + (1 * spanY) / (samplesPerAxis * 2), height - 1)
                    let py1 = min(y0 + (3 * spanY) / (samplesPerAxis * 2), height - 1)
                    let py2 = min(y0 + (5 * spanY) / (samplesPerAxis * 2), height - 1)
                    let py3 = min(y0 + (7 * spanY) / (samplesPerAxis * 2), height - 1)

                    let r0 = lumaPlane.advanced(by: py0 * bytesPerRow)
                    let r1 = lumaPlane.advanced(by: py1 * bytesPerRow)
                    let r2 = lumaPlane.advanced(by: py2 * bytesPerRow)
                    let r3 = lumaPlane.advanced(by: py3 * bytesPerRow)

                    let rowIndex = row * columns
                    for col in 0..<columns {
                        let xb = col * samplesPerAxis
                        let x0 = xPtr[xb]
                        let x1 = xPtr[xb + 1]
                        let x2 = xPtr[xb + 2]
                        let x3 = xPtr[xb + 3]

                        let sum =
                            Int(r0[x0]) + Int(r0[x1]) + Int(r0[x2]) + Int(r0[x3])
                            + Int(r1[x0]) + Int(r1[x1]) + Int(r1[x2]) + Int(r1[x3])
                            + Int(r2[x0]) + Int(r2[x1]) + Int(r2[x2]) + Int(r2[x3])
                            + Int(r3[x0]) + Int(r3[x1]) + Int(r3[x2]) + Int(r3[x3])

                        dst[rowIndex + col] = UInt8((sum + 8) >> 4)
                    }
                }
            }
        }

        return LumaGrid(cells: cells)
    }

    /// Computes the per-cell changed bitmask against `previous`.
    /// A cell is marked changed when `|current - previous| >= lumaThreshold` (default 4 / 255).
    public func diff(from previous: LumaGrid, lumaThreshold: Int = 4) -> CellChangeMask {
        var rowBits = [UInt64](repeating: 0, count: Self.rows)
        let threshold = max(1, lumaThreshold)

        cells.withUnsafeBufferPointer { cur in
            previous.cells.withUnsafeBufferPointer { prev in
                for row in 0..<Self.rows {
                    let base = row * Self.columns
                    var word: UInt64 = 0
                    for col in 0..<Self.columns {
                        let delta = abs(Int(cur[base + col]) - Int(prev[base + col]))
                        if delta >= threshold {
                            word |= (UInt64(1) << UInt64(col))
                        }
                    }
                    rowBits[row] = word
                }
            }
        }

        return CellChangeMask(rowBits: rowBits)
    }
}

/// One frame's recorded change metadata in `ChangeHistory`.
public struct FrameChangeRecord: Sendable, Equatable {
    public var sequence: UInt64
    public var displayFrame: CGRect
    public var changedCells: CellChangeMask
    /// Localized dirty rectangles in global CoreGraphics points, as reported by ScreenCaptureKit.
    public var dirtyRects: [CGRect]
    /// 64×40 luma grid snapshot for this frame, when available, enabling baseline-to-latest net diffing.
    public var grid: LumaGrid?

    public init(
        sequence: UInt64,
        displayFrame: CGRect,
        changedCells: CellChangeMask,
        dirtyRects: [CGRect] = [],
        grid: LumaGrid? = nil
    ) {
        self.sequence = sequence
        self.displayFrame = displayFrame
        self.changedCells = changedCells
        self.dirtyRects = dirtyRects
        self.grid = grid
    }
}

/// Ring buffer holding the last `capacity` (~96) frames of changed-cell bitmasks and `dirtyRects`,
/// plus a lightweight per-cell `lastChangedSequence` map so queries older than `capacity` frames stay accurate.
public struct ChangeHistory: Sendable {
    private static let localizedDirtyAreaFraction: Double = 0.15

    public let capacity: Int
    private var entries: [FrameChangeRecord] = []
    /// Circular buffer head index pointing at the oldest retained entry (0 until buffer wraps).
    private var head: Int = 0
    public private(set) var lastAnyChangeSequence: UInt64 = 0
    private var lastDisplaySwitchSequence: UInt64 = 0
    private var hasWrapped: Bool = false
    private var currentDisplayFrame: CGRect = .zero
    private var cellLastChangedSequence: [UInt64]

    public init(capacity: Int = EyesLimits.defaultHistoryCapacity) {
        self.capacity = max(1, capacity)
        self.entries.reserveCapacity(self.capacity)
        self.cellLastChangedSequence = Array(repeating: 0, count: CellChangeMask.cellCount)
    }

    public var count: Int { entries.count }

    private var oldestEntry: FrameChangeRecord? {
        entries.isEmpty ? nil : entries[head]
    }

    private var latestEntry: FrameChangeRecord? {
        let n = entries.count
        guard n > 0 else { return nil }
        let idx = head == 0 ? n - 1 : head - 1
        return entries[idx]
    }

    /// Visits retained entries from newest to oldest; return `false` from `body` to stop early.
    private func forEachEntryReversed(_ body: (FrameChangeRecord) -> Bool) {
        let n = entries.count
        guard n > 0 else { return }
        var idx = head == 0 ? n - 1 : head - 1
        for _ in 0..<n {
            if !body(entries[idx]) { return }
            idx = idx == 0 ? n - 1 : idx - 1
        }
    }

    /// Records a display change so queries spanning across a display switch report changed.
    public mutating func recordDisplaySwitch(atSequence sequence: UInt64, newDisplayFrame: CGRect) {
        lastDisplaySwitchSequence = sequence
        lastAnyChangeSequence = max(lastAnyChangeSequence, sequence)
        currentDisplayFrame = newDisplayFrame
        for i in cellLastChangedSequence.indices {
            cellLastChangedSequence[i] = sequence
        }
    }

    public mutating func record(_ entry: FrameChangeRecord) {
        if currentDisplayFrame != .zero && currentDisplayFrame != entry.displayFrame {
            recordDisplaySwitch(atSequence: entry.sequence, newDisplayFrame: entry.displayFrame)
        } else {
            currentDisplayFrame = entry.displayFrame
        }

        if entries.count < capacity {
            entries.append(entry)
        } else {
            entries[head] = entry
            head += 1
            if head == capacity {
                head = 0
            }
            hasWrapped = true
        }

        if !entry.changedCells.isEmpty {
            lastAnyChangeSequence = max(lastAnyChangeSequence, entry.sequence)
            for row in 0..<CellChangeMask.rows {
                var word = entry.changedCells.rowBits[row]
                if word == 0 { continue }
                let rowBase = row * CellChangeMask.columns
                while word != 0 {
                    let col = word.trailingZeroBitCount
                    cellLastChangedSequence[rowBase + col] = entry.sequence
                    word &= word - 1
                }
            }
        } else {
            // Track localized non-caret dirty rects for per-region eviction fallback (e.g. isoluminant hue change),
            // without updating `lastAnyChangeSequence` so excluded-HUD WindowServer damage never fakes whole-screen motion.
            let localizedDirty = Self.localizedDirtyRects(for: entry)
            for dirty in localizedDirty {
                if let bounds = CellChangeMask.cellBounds(for: dirty, in: entry.displayFrame) {
                    for row in bounds.minRow...bounds.maxRow {
                        let rowBase = row * CellChangeMask.columns
                        for col in bounds.minCol...bounds.maxCol {
                            cellLastChangedSequence[rowBase + col] = entry.sequence
                        }
                    }
                }
            }
        }
    }

    public mutating func reset() {
        entries.removeAll(keepingCapacity: true)
        head = 0
        lastAnyChangeSequence = 0
        lastDisplaySwitchSequence = 0
        hasWrapped = false
        currentDisplayFrame = .zero
        for i in cellLastChangedSequence.indices {
            cellLastChangedSequence[i] = 0
        }
    }

    /// Returns the padded bounding rectangle (in global CoreGraphics points on `displayFrame`) covering all
    /// changed cells across entries with `entry.sequence > sequence`, or `nil` when no cells changed.
    ///
    /// Returns the full `displayFrame` when a display switch happened after `sequence` or the ring buffer
    /// wrapped before `sequence`.
    public func dirtyRect(
        since sequence: UInt64,
        in displayFrame: CGRect,
        paddingFraction: CGFloat = 0.04
    ) -> CGRect? {
        guard !displayFrame.isNull, displayFrame.width > 0, displayFrame.height > 0 else { return nil }

        if lastDisplaySwitchSequence > sequence {
            return displayFrame
        }

        if hasWrapped, let oldest = oldestEntry, sequence < oldest.sequence {
            return displayFrame
        }

        var unionMask = CellChangeMask()
        forEachEntryReversed { entry in
            if entry.sequence <= sequence { return false }
            if !entry.changedCells.isEmpty {
                unionMask.formUnion(entry.changedCells)
            }
            return true
        }

        return unionMask.dirtyBoundingRect(in: displayFrame, paddingFraction: paddingFraction)
    }

    /// Returns `true` when no luma cells changed anywhere on screen since `sequence`.
    public func isQuiet(since sequence: UInt64) -> Bool {
        !hasChanged(in: nil, since: sequence)
    }

    /// Returns `true` if any frame with `entry.sequence > sequence` changed inside `region`
    /// (`region == nil` checks anywhere on screen).
    public func hasChanged(in region: CGRect?, since sequence: UInt64) -> Bool {
        if lastDisplaySwitchSequence > sequence {
            return true
        }

        // When both the baseline frame at `sequence` and the latest frame are retained with luma grids,
        // compare `latestGrid.diff(from: baselineGrid)` so transient `A -> B -> A` blinks cancel out
        // while preserving real pixel diffs (and isoluminant localized dirty rects for region queries).
        if let latest = latestEntry, latest.sequence > sequence,
           let latestGrid = latest.grid {
            var baseline: FrameChangeRecord?
            forEachEntryReversed { entry in
                if entry.sequence == sequence {
                    baseline = entry
                    return false
                }
                return entry.sequence > sequence
            }
            if let baseline,
               let baselineGrid = baseline.grid,
               baseline.displayFrame == latest.displayFrame {
                let netDiff = latestGrid.diff(from: baselineGrid)
                if let region {
                    if netDiff.intersects(region: region, in: latest.displayFrame) {
                        return true
                    }
                    var foundLocalizedDirty = false
                    forEachEntryReversed { entry in
                        if entry.sequence <= sequence { return false }
                        if entry.changedCells.isEmpty && dirtyRectsChanged(entry, in: region) {
                            foundLocalizedDirty = true
                            return false
                        }
                        return true
                    }
                    return foundLocalizedDirty
                } else {
                    return !netDiff.isEmpty
                }
            }
        }

        // Fast check across the retained ring buffer.
        var changedInRing = false
        forEachEntryReversed { entry in
            if entry.sequence <= sequence { return false }
            if entryChanged(entry, in: region) {
                changedInRing = true
                return false
            }
            return true
        }
        if changedInRing {
            return true
        }

        // If `sequence` predates the oldest retained ring-buffer entry, consult per-cell sequence fallback.
        if let oldest = oldestEntry, sequence < oldest.sequence {
            guard let region else {
                return lastAnyChangeSequence > sequence
            }
            guard let bounds = CellChangeMask.cellBounds(for: region, in: currentDisplayFrame) else {
                return false
            }
            for row in bounds.minRow...bounds.maxRow {
                let rowBase = row * CellChangeMask.columns
                for col in bounds.minCol...bounds.maxCol {
                    if cellLastChangedSequence[rowBase + col] > sequence {
                        return true
                    }
                }
            }
        }

        return false
    }

    private static func isCaretSized(_ rect: CGRect) -> Bool {
        let w = Double(rect.width)
        let h = Double(rect.height)
        return min(w, h) <= 6.0 && (w * h) < 250.0
    }

    private static func localizedDirtyRects(for entry: FrameChangeRecord) -> [CGRect] {
        guard !entry.dirtyRects.isEmpty else { return [] }
        let displayArea = max(1.0, Double(entry.displayFrame.width * entry.displayFrame.height))
        let maxLocalizedArea = displayArea * localizedDirtyAreaFraction
        var nonCaret: [CGRect] = []
        var totalArea = 0.0
        for dirty in entry.dirtyRects {
            let std = dirty.standardized
            let area = Double(std.width * std.height)
            guard area > 0 else { continue }
            if isCaretSized(std) { continue }
            totalArea += area
            if totalArea >= maxLocalizedArea {
                return []
            }
            nonCaret.append(std)
        }
        return nonCaret
    }

    private func dirtyRectsChanged(_ entry: FrameChangeRecord, in region: CGRect) -> Bool {
        let localizedDirty = Self.localizedDirtyRects(for: entry)
        guard !localizedDirty.isEmpty else { return false }
        let standardizedRegion = region.standardized
        return localizedDirty.contains { $0.intersects(standardizedRegion) }
    }

    private func entryChanged(_ entry: FrameChangeRecord, in region: CGRect?) -> Bool {
        if let region {
            if entry.changedCells.intersects(region: region, in: entry.displayFrame) {
                return true
            }
            // Only honor localized non-caret dirtyRects when luma diff is empty (isoluminant color updates);
            // when `changedCells` is non-empty, luma diff already pinpointed the changed cells and coarse
            // Chromium bounding dirty rects must not poison unrelated regions.
            if entry.changedCells.isEmpty {
                return dirtyRectsChanged(entry, in: region)
            }
            return false
        } else {
            // Whole-screen queries ignore dirtyRects-only frames so excluded-HUD WindowServer damage
            // never fakes screen motion.
            return !entry.changedCells.isEmpty
        }
    }
}
