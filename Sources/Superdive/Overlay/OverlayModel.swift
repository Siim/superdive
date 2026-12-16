import Foundation
import Observation
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import enum SuperdiveCore.Outcome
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

    private(set) var target: Target?
    private(set) var annotation: Annotation?
    /// Current on-screen text style applied to overlay callout labels.
    var textStyle = OnScreenTextStyle()

    var isEmpty: Bool { target == nil && annotation == nil }

    /// Called when a target or annotation is shown, so the HUD can move out of its way.
    @ObservationIgnored var onTarget: (CGRect) -> Void = { _ in }

    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var targetTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var annotationTask: Task<Void, Never>?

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

    /// Clears everything at once (dismissal, a new task).
    func clear() {
        fadeTarget()
        fadeAnnotation()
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
