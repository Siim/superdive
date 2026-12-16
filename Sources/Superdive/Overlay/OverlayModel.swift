import Foundation
import Observation
import struct SuperdiveCore.OverlayDrawing
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.OnScreenTextStyle

/// What the overlay draws, in global CG points. Driven by Pilot events.
@MainActor
@Observable
final class OverlayModel {
    struct Target: Equatable {
        var id: Int
        var rect: CGRect
        var label: String?
        /// False while it fades out (120 ms).
        var shown: Bool
    }

    struct Annotation: Equatable {
        var id: Int
        var rect: CGRect
        var label: String
        var shown: Bool
    }

    struct Drawing: Equatable, Identifiable {
        var id: Int
        var drawing: OverlayDrawing
    }

    private(set) var target: Target?
    private(set) var annotation: Annotation?
    /// Ordered collection of persistent overlay drawings (shapes, arrows, paths, callouts, numbered teach circles).
    private(set) var drawings: [Drawing] = []
    /// The drawing currently hovered by the user's pointer (showing its upper-left `X` dismiss button).
    private(set) var hoveredDrawingID: Int?
    /// Current on-screen text style applied to overlay callout labels.
    var textStyle = OnScreenTextStyle()

    var isEmpty: Bool { target == nil && annotation == nil && drawings.isEmpty }

    /// Called when a target, annotation or drawing is shown, so the HUD can move out of its way.
    @ObservationIgnored var onTarget: (CGRect) -> Void = { _ in }

    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var targetTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var annotationTask: Task<Void, Never>?
    @ObservationIgnored private var drawingTimeoutTasks: [Int: Task<Void, Never>] = [:]
    /// Rendered sizes of label/text callout cards reported by SwiftUI, for exact upper-left `X` placement.
    @ObservationIgnored private(set) var measuredTextSizes: [Int: CGSize] = [:]

    static let fade: Duration = .milliseconds(120)

    func apply(_ event: PilotEvent) {
        switch event {
        case .target(let rect, let label):
            showTarget(rect, label: label)
        case .annotation(let rect, let label):
            nextID += 1
            annotationTask?.cancel()
            annotation = Annotation(id: nextID, rect: rect, label: label, shown: true)
            onTarget(rect)
        case .drawing(let drawing):
            _ = addDrawing(drawing)
        case .clearDrawings:
            clearDrawings()
            fadeAnnotation()
        case .stepFinished:
            fadeTarget()
        case .step:
            fadeTarget()
            fadeAnnotation()
        case .state(let state):
            fadeTarget()
            // A point that ends the task stays until the HUD is dismissed or the next task starts.
            if state != .done && state != .idle { fadeAnnotation() }
        case .outcome(.failed), .outcome(.stopped):
            fadeAnnotation()
        case .textStyle(let style):
            textStyle = style
        default:
            break
        }
    }

    /// Adds a persistent drawing, scheduling its optional timeout expiration, and returns its unique ID.
    @discardableResult
    func addDrawing(_ drawing: OverlayDrawing) -> Int {
        nextID += 1
        let id = nextID
        drawings.append(Drawing(id: id, drawing: drawing))
        if let timeout = drawing.timeout, timeout > .zero {
            drawingTimeoutTasks[id] = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.dismissDrawing(id: id)
            }
        }
        onTarget(drawing.bounds)
        return id
    }

    /// Removes only the drawing with `id` (hover `X` click or per-drawing timeout expiration).
    func dismissDrawing(id: Int) {
        drawingTimeoutTasks.removeValue(forKey: id)?.cancel()
        measuredTextSizes.removeValue(forKey: id)
        drawings.removeAll { $0.id == id }
        if hoveredDrawingID == id { hoveredDrawingID = nil }
    }

    /// Removes every persistent drawing (`clear_drawings` command or session end).
    func clearDrawings() {
        for task in drawingTimeoutTasks.values { task.cancel() }
        drawingTimeoutTasks.removeAll()
        measuredTextSizes.removeAll()
        drawings.removeAll()
        hoveredDrawingID = nil
    }

    /// Records the measured SwiftUI card size for a drawing's text/label so hover `X` hugs its upper-left corner.
    func setMeasuredTextSize(_ size: CGSize, for drawingID: Int) {
        guard size.width > 0, size.height > 0, drawings.contains(where: { $0.id == drawingID }) else { return }
        measuredTextSizes[drawingID] = size
    }

    /// Updates which drawing is currently hovered (nil when none). Ignores unknown IDs.
    func setHovered(drawingID: Int?) {
        let valid = drawingID.flatMap { id in drawings.contains(where: { $0.id == id }) ? id : nil }
        if hoveredDrawingID != valid { hoveredDrawingID = valid }
    }

    /// Clears transient task highlights (`target` and `annotation`) on HUD dismissal or a new task.
    /// Persistent `drawings` stay until dismissed, cleared by command, timed out, or the session ends.
    func clear() {
        fadeTarget()
        fadeAnnotation()
    }

    /// Clears everything including all persistent drawings (when the session ends).
    func clearAll() {
        clear()
        clearDrawings()
    }

    private func showTarget(_ rect: CGRect, label: String?) {
        cancelTargetTasks()
        nextID += 1
        target = Target(id: nextID, rect: rect, label: label, shown: true)
        onTarget(rect)
    }

    private func fadeTarget() {
        guard var current = target, current.shown else { return }
        current.shown = false
        target = current
        let id = current.id
        targetTasks.append(Task { [weak self] in
            try? await Task.sleep(for: Self.fade + .milliseconds(40))
            guard !Task.isCancelled, self?.target?.id == id else { return }
            self?.target = nil
        })
    }

    private func cancelTargetTasks() {
        for task in targetTasks { task.cancel() }
        targetTasks.removeAll()
    }

    private func fadeAnnotation() {
        guard var current = annotation, current.shown else { return }
        current.shown = false
        annotation = current
        let id = current.id
        annotationTask = Task { [weak self] in
            try? await Task.sleep(for: Self.fade + .milliseconds(80))
            guard !Task.isCancelled, self?.annotation?.id == id else { return }
            self?.annotation = nil
        }
    }
}
